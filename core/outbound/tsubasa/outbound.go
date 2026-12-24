package tsubasa

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/streamconn"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/common/memory"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

type syscallRawConn = syscall.RawConn

const (
	idleCheckInterval        = 5 * time.Second
	runtimeFallbackPoll      = time.Second
	runtimeFallbackRetryMax  = 30 * time.Second
	defaultConnectTimeout    = 15 * time.Second
	udpDatagramFlowTimeout   = 2 * time.Minute
	defaultDatagramRecvQueue = 256
	lowMemDatagramRecvQueue  = 64
	lowMemCopyBufferMTU      = 16 << 10
)

var (
	_ adapter.Outbound                = (*Outbound)(nil)
	_ adapter.Lifecycle               = (*Outbound)(nil)
	_ adapter.IdleConnectionKeeper    = (*Outbound)(nil)
	_ adapter.InterfaceUpdateListener = (*Outbound)(nil)
	_ N.ReaderWithMTU                 = (*trackedConn)(nil)
	_ N.WriterWithMTU                 = (*trackedConn)(nil)
)

func Plugin() engine.OutboundPlugin {
	return engine.OutboundPlugin{
		Name:          Type,
		Register:      RegisterOutbound,
		TelemetryPath: TelemetryPath,
		ControlRoutes: func(outbounds adapter.OutboundManager) map[string]http.Handler {
			return map[string]http.Handler{
				TelemetryPath: TelemetryHandler(outbounds),
			}
		},
		OnMemoryPressure: func(level engine.MemoryPressureLevel) {
			if level >= engine.MemoryPressureWarning {
				ClearPSKCache()
			}
		},
	}
}

func RegisterOutbound(r *outbound.Registry) {
	outbound.Register[Options](r, Type, NewOutbound)
}

type activeSession struct {
	ctx            context.Context
	cancel         context.CancelFunc
	originator     *packetOriginator
	transport      relay.Transport
	udpClient      *relay.Client
	streamClient   *relay.StreamClient
	activeMode     string
	activityCh     chan struct{}
	fallbackCancel context.CancelFunc
	archived       bool
}

type Outbound struct {
	outbound.Adapter
	ctx        context.Context
	boxLogger  boxlog.ContextLogger
	slogLogger *slog.Logger
	networkMgr adapter.NetworkManager
	cfg        resolvedConfig

	mu               sync.Mutex
	lifecycleCtx     context.Context
	lifecycleStop    context.CancelFunc
	session          *activeSession
	startingCh       chan struct{}
	startingCancel   context.CancelFunc
	startErr         error
	closed           bool
	idleLoopStop     context.CancelFunc
	bgWG             sync.WaitGroup
	referenced       atomic.Bool
	lastActivityNs   atomic.Int64
	activeActivityCh atomic.Pointer[chan struct{}]
	idleWakeCh       chan struct{}
	activeConns      atomic.Int64
	inFlightDials    atomic.Int64

	statsMu         sync.Mutex
	archivedBytesUp uint64
	archivedBytesDn uint64

	quiesceCount  atomic.Uint64
	fallbackCount atomic.Uint64
	pacer         *uploadPacer
}

func NewOutbound(ctx context.Context, _ adapter.Router, logger boxlog.ContextLogger, tag string, opts Options) (adapter.Outbound, error) {
	rc, warnings, err := resolveOptions(opts)
	if err != nil {
		return nil, fmt.Errorf("tsubasa[%s]: %w", tag, err)
	}

	ob := &Outbound{
		Adapter:    outbound.NewAdapter(Type, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		ctx:        ctx,
		boxLogger:  logger,
		slogLogger: slog.Default().With(logging.KeyComponent, "outbound/tsubasa", "tag", tag),
		networkMgr: service.FromContext[adapter.NetworkManager](ctx),
		cfg:        rc,
		idleWakeCh: make(chan struct{}, 1),
	}
	if rc.lowMemory {
		ob.pacer = newUploadPacer(uploadPacerConfig{
			rttProvider: ob.currentRTT,
			memProvider: memory.Total,
		})
	}
	for _, w := range warnings {
		ob.logWarn("clamped tsubasa option for low-memory mode",
			logging.KeyEvent, "low_memory_option_clamped",
			"field", w.Field,
			"requested", w.Requested,
			"applied", w.Applied,
			"reason", w.Reason,
		)
	}
	ob.referenced.Store(true)
	return ob, nil
}

func (o *Outbound) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateInitialize:
		o.mu.Lock()
		o.lifecycleCtx, o.lifecycleStop = context.WithCancel(scope.Context())
		o.closed = false
		o.mu.Unlock()
		scope.Add(o.Close)
		return nil
	case adapter.StartStateStart:
		if !o.cfg.disableIdleQuiesce && o.cfg.idleTimeout > 0 {
			o.startIdleWatcher()
		}
		if o.cfg.eagerStart {
			_, release, err := o.acquireSession(scope.Context())
			if err != nil {
				return err
			}
			release()
		}
		return nil
	default:
		return nil
	}
}

func (o *Outbound) Close() error {
	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		return nil
	}
	o.closed = true
	if o.idleLoopStop != nil {
		o.idleLoopStop()
		o.idleLoopStop = nil
	}
	if o.startingCancel != nil {
		o.startingCancel()
		o.startingCancel = nil
	}
	if o.lifecycleStop != nil {
		o.lifecycleStop()
	}
	sess := o.session
	o.setSessionLocked(nil)
	o.mu.Unlock()

	o.teardownSession(sess, "closed")
	o.bgWG.Wait()
	return nil
}

func (o *Outbound) setSessionLocked(sess *activeSession) {
	o.session = sess
	if sess != nil && sess.activityCh != nil {
		o.activeActivityCh.Store(&sess.activityCh)
	} else {
		o.activeActivityCh.Store(nil)
	}
}

func (o *Outbound) SetKeepIdleConnections(keep bool) {
	o.referenced.Store(keep)
	if !keep {
		o.quiesceIfIdle(true)
	}
}

func (o *Outbound) CloseIdleConnections() {
	o.quiesceIfIdle(true)
}

func (o *Outbound) InterfaceUpdated(_ context.Context) {
	o.resetSessionOnInterfaceChange()
}

func (o *Outbound) resetSessionOnInterfaceChange() {
	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		return
	}
	cancelStart := o.startingCancel
	o.startingCancel = nil
	sess := o.session
	o.setSessionLocked(nil)
	o.mu.Unlock()

	if cancelStart != nil {
		cancelStart()
	}
	if sess != nil {
		o.teardownSession(sess, "interface_updated")
	}
}

func (o *Outbound) touchActivity() {
	o.lastActivityNs.Store(time.Now().UnixNano())
	if chPtr := o.activeActivityCh.Load(); chPtr != nil {
		select {
		case *chPtr <- struct{}{}:
		default:
		}
	}
	if o.idleWakeCh != nil {
		select {
		case o.idleWakeCh <- struct{}{}:
		default:
		}
	}
}

func (o *Outbound) startIdleWatcher() {
	o.mu.Lock()
	if o.closed || o.lifecycleCtx == nil || o.idleLoopStop != nil {
		o.mu.Unlock()
		return
	}
	watchCtx, cancel := context.WithCancel(o.lifecycleCtx)
	o.idleLoopStop = cancel
	interval := max(min(o.cfg.idleTimeout/4, idleCheckInterval), 20*time.Millisecond)
	idleWakeCh := o.idleWakeCh
	o.bgWG.Add(1)
	o.mu.Unlock()

	go func() {
		defer o.bgWG.Done()
		var timer *time.Timer
		defer func() {
			if timer != nil {
				timer.Stop()
			}
		}()

		for {
			if watchCtx.Err() != nil {
				return
			}
			o.mu.Lock()
			hasSession := o.session != nil
			o.mu.Unlock()
			if !hasSession && idleWakeCh != nil {
				select {
				case <-watchCtx.Done():
					return
				case <-idleWakeCh:
					continue
				}
			}

			if timer == nil {
				timer = time.NewTimer(interval)
			} else {
				timer.Reset(interval)
			}
			select {
			case <-watchCtx.Done():
				return
			case <-timer.C:
				o.quiesceIfIdle(false)
			}
		}
	}()
}

func (o *Outbound) quiesceIfIdle(forceNow bool) {
	o.mu.Lock()
	if o.closed || o.session == nil || o.startingCh != nil {
		o.mu.Unlock()
		return
	}
	if o.activeConns.Load() > 0 || o.inFlightDials.Load() > 0 {
		o.mu.Unlock()
		return
	}
	if !forceNow {
		last := o.lastActivityNs.Load()
		if last == 0 || time.Since(time.Unix(0, last)) < o.cfg.idleTimeout {
			o.mu.Unlock()
			return
		}
	}
	sess := o.session
	o.setSessionLocked(nil)
	o.mu.Unlock()

	o.quiesceCount.Add(1)
	o.teardownSession(sess, "idle_quiesce")
}

func (o *Outbound) teardownSession(sess *activeSession, reason string) {
	if sess == nil {
		return
	}
	if sess.fallbackCancel != nil {
		sess.fallbackCancel()
	}
	sess.cancel()
	if sess.originator != nil {
		sess.originator.WakeRead()
	}
	if sess.udpClient != nil {
		sess.udpClient.Wait()
	}
	if sess.originator != nil {
		_ = sess.originator.Close()
	}
	attrs := []any{
		logging.KeyEvent, "session_stopped",
		"reason", reason,
		"channel_mode", sess.activeMode,
	}
	if sess.transport != nil {
		st := sess.transport.Stats()
		o.statsMu.Lock()
		if !sess.archived {
			o.archivedBytesUp += st.BytesUp
			o.archivedBytesDn += st.BytesDown
			sess.archived = true
		}
		o.statsMu.Unlock()

		lossRate := st.Loss
		var pathAttrs []any
		if sess.udpClient != nil {
			if activePath, ok := primaryActivePath(sess.udpClient.Paths()); ok {
				if lossRate == 0 && activePath.Known {
					lossRate = activePath.Loss
				}
				pathAttrs = append(pathAttrs,
					"path_sent", activePath.Sent,
					"path_recv", activePath.Recv,
					"path_pressed", activePath.Pressed,
				)
				if activePath.Known {
					pathAttrs = append(pathAttrs, "path_loss_out", activePath.Loss)
				}
				if activePath.InKnown {
					pathAttrs = append(pathAttrs, "path_loss_in", activePath.LossIn)
				}
			}
		}
		attrs = append(attrs,
			"bytes_up", st.BytesUp,
			"bytes_down", st.BytesDown,
			"min_rtt_ms", durationMs(st.MinRTT),
			"last_rtt_ms", durationMs(st.LastRTT),
			"btlbw_mbps", st.BtlBw*8/1e6,
			"loss_rate", lossRate,
			"max_wire", st.MaxWire,
			"fec_delivered", st.Delivered,
			"fec_recovered", st.Recovered,
		)
		attrs = append(attrs, pathAttrs...)
	}
	o.logInfo("tsubasa session stopped", attrs...)
}

func (o *Outbound) logInfo(msg string, args ...any) {
	if o.boxLogger != nil {
		o.boxLogger.Info(formatBoxLogMessage(msg, args))
		return
	}
	if o.slogLogger != nil {
		o.slogLogger.Info(msg, args...)
	}
}

func (o *Outbound) logWarn(msg string, args ...any) {
	if o.boxLogger != nil {
		o.boxLogger.Warn(formatBoxLogMessage(msg, args))
		return
	}
	if o.slogLogger != nil {
		o.slogLogger.Warn(msg, args...)
	}
}

func formatBoxLogMessage(msg string, args []any) string {
	redactedMsg := logging.RedactURI(msg)
	if len(args) == 0 {
		return redactedMsg
	}
	var b strings.Builder
	b.WriteString(redactedMsg)
	for i := 0; i+1 < len(args); i += 2 {
		key, ok := args[i].(string)
		if !ok || key == "" {
			continue
		}
		b.WriteByte(' ')
		b.WriteString(key)
		b.WriteByte('=')
		if logging.IsSensitiveKey(key) {
			b.WriteString(logging.RedactedPlaceholder)
			continue
		}
		switch v := args[i+1].(type) {
		case float64:
			b.WriteString(strconv.FormatFloat(v, 'g', 4, 64))
		default:
			b.WriteString(logging.RedactURI(fmt.Sprint(v)))
		}
	}
	return b.String()
}

// acquireSession returns an active session and holds an in-flight dial pin so
// quiesceIfIdle cannot tear the session down before the caller finishes dialing.
func (o *Outbound) acquireSession(ctx context.Context) (*activeSession, func(), error) {
	for {
		o.mu.Lock()
		if o.closed {
			o.mu.Unlock()
			return nil, nil, net.ErrClosed
		}
		if o.session != nil {
			sess := o.session
			o.inFlightDials.Add(1)
			o.touchActivity()
			o.mu.Unlock()
			var once sync.Once
			return sess, func() {
				once.Do(func() {
					o.inFlightDials.Add(-1)
				})
			}, nil
		}
		if o.startingCh != nil {
			waitCh := o.startingCh
			o.mu.Unlock()
			select {
			case <-waitCh:
				o.mu.Lock()
				sess := o.session
				err := o.startErr
				if sess != nil && !o.closed {
					o.inFlightDials.Add(1)
					o.touchActivity()
					o.mu.Unlock()
					var once sync.Once
					return sess, func() {
						once.Do(func() {
							o.inFlightDials.Add(-1)
						})
					}, nil
				}
				o.mu.Unlock()
				if err != nil {
					return nil, nil, err
				}
				continue
			case <-ctx.Done():
				return nil, nil, ctx.Err()
			}
		}

		//nolint:contextcheck // session lifecycle is bound to outbound lifecycleCtx, not the first dialer's ctx
		parentCtx := o.lifecycleCtx
		if parentCtx == nil {
			parentCtx = context.WithoutCancel(ctx)
		}
		waitCh := make(chan struct{})
		connectCtx, connectCancel := context.WithCancel(parentCtx)
		o.startingCh = waitCh
		o.startingCancel = connectCancel
		o.startErr = nil
		o.bgWG.Add(1)
		o.mu.Unlock()

		// Run session establishment independently of any single caller's ctx so a
		// short-lived dialer cannot abort a shared handshake or TCP/TLS fallback,
		// while interface switches can still interrupt a stalled dial immediately.
		go func() {
			defer o.bgWG.Done()
			defer connectCancel()
			sess, err := o.connectSession(parentCtx, connectCtx)

			o.mu.Lock()
			o.startingCancel = nil
			if err == nil && (o.closed || connectCtx.Err() != nil) {
				o.startingCh = nil
				if o.closed {
					o.startErr = net.ErrClosed
				} else {
					o.startErr = connectCtx.Err()
				}
				close(waitCh)
				o.mu.Unlock()
				o.teardownSession(sess, "aborted_during_start")
				return
			}
			if err == nil {
				o.setSessionLocked(sess)
				o.touchActivity()
			} else {
				o.startErr = err
			}
			o.startingCh = nil
			close(waitCh)
			o.mu.Unlock()
		}()

		select {
		case <-waitCh:
			o.mu.Lock()
			sess := o.session
			err := o.startErr
			if sess != nil && !o.closed {
				o.inFlightDials.Add(1)
				o.touchActivity()
				o.mu.Unlock()
				var once sync.Once
				return sess, func() {
					once.Do(func() {
						o.inFlightDials.Add(-1)
					})
				}, nil
			}
			o.mu.Unlock()
			if err != nil {
				return nil, nil, err
			}
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		}
	}
}

func (o *Outbound) socketControl() func(network, address string, c syscallRawConn) error {
	if o.networkMgr == nil {
		return nil
	}
	protectFn := o.networkMgr.ProtectFunc()
	var autoDetectFn func(network, address string, conn syscallRawConn) error
	if o.networkMgr.AutoDetectInterface() {
		autoDetectFn = o.networkMgr.AutoDetectInterfaceFunc()
	}
	if protectFn == nil && autoDetectFn == nil {
		return nil
	}
	return func(network, address string, c syscallRawConn) error {
		if protectFn != nil {
			if err := protectFn(network, address, c); err != nil {
				return err
			}
		}
		if autoDetectFn != nil {
			if err := autoDetectFn(network, address, c); err != nil {
				return err
			}
		}
		return nil
	}
}

func (o *Outbound) resolveUDPServers(ctx context.Context) ([]*net.UDPAddr, error) {
	addrs := make([]*net.UDPAddr, 0, len(o.cfg.servers))
	resolver := net.DefaultResolver
	for _, raw := range o.cfg.servers {
		host, portStr, err := net.SplitHostPort(raw)
		if err != nil {
			return nil, err
		}
		port, err := net.LookupPort("udp", portStr)
		if err != nil {
			return nil, err
		}
		if ip := net.ParseIP(host); ip != nil {
			addrs = append(addrs, &net.UDPAddr{IP: ip, Port: port})
			continue
		}
		ips, err := resolver.LookupIPAddr(ctx, host)
		if err != nil {
			return nil, fmt.Errorf("resolve tsubasa server %q: %w", raw, err)
		}
		if len(ips) == 0 {
			return nil, fmt.Errorf("resolve tsubasa server %q: no address", raw)
		}
		addrs = append(addrs, &net.UDPAddr{
			IP:   ips[0].IP,
			Port: port,
			Zone: ips[0].Zone,
		})
	}
	return addrs, nil
}

func (o *Outbound) connectSession(parentCtx, dialParentCtx context.Context) (*activeSession, error) {
	psk, err := deriveOrUsePSK(o.cfg.rawPSK, o.cfg.password)
	if err != nil {
		return nil, err
	}
	ctrl := o.socketControl()

	sessCtx, sessCancel := context.WithCancel(parentCtx)
	orig, err := newPacketOriginator(sessCtx.Done(), o.cfg.tunMTU, o.cfg.tunAddr, o.cfg.tunAddr6, o.cfg.dnsResolver, o.cfg.lowMemory)
	if err != nil {
		sessCancel()
		return nil, err
	}

	cleanup := func() {
		sessCancel()
		_ = orig.Close()
	}

	switch o.cfg.transport {
	case TransportTCP:
		dialCtx, dialCancel := context.WithTimeout(dialParentCtx, defaultConnectTimeout)
		sc, mode, startErr := o.startStreamClient(sessCtx, dialCtx, orig, psk, ctrl)
		dialCancel()
		if startErr != nil {
			cleanup()
			return nil, startErr
		}
		sess := &activeSession{
			ctx:          sessCtx,
			cancel:       sessCancel,
			originator:   orig,
			transport:    sc,
			streamClient: sc,
			activeMode:   mode,
		}
		o.logSessionStarted(sess)
		return sess, nil

	case TransportAuto:
		udpCli, udpErr := o.startUDPClientWithTimeout(sessCtx, dialParentCtx, orig, psk, ctrl, o.cfg.fallbackTimeout)
		if udpErr == nil {
			sess := &activeSession{
				ctx:        sessCtx,
				cancel:     sessCancel,
				originator: orig,
				transport:  udpCli,
				udpClient:  udpCli,
				activeMode: o.udpChannelMode(udpCli),
				activityCh: make(chan struct{}, 1),
			}
			o.logSessionStarted(sess)
			o.startRuntimeFallbackMonitor(parentCtx, sess)
			return sess, nil
		}
		if dialParentCtx.Err() != nil {
			cleanup()
			return nil, udpErr
		}
		o.logWarn("udp handshake failed under auto transport, falling back to tcp/tls",
			logging.KeyEvent, "fallback_to_tcp",
			logging.KeyErr, udpErr,
			"tcp_server", o.cfg.tcpServer,
		)
		o.fallbackCount.Add(1)
		dialCtx, dialCancel := context.WithTimeout(dialParentCtx, defaultConnectTimeout)
		sc, mode, tcpErr := o.startStreamClient(sessCtx, dialCtx, orig, psk, ctrl)
		dialCancel()
		if tcpErr != nil {
			cleanup()
			return nil, fmt.Errorf("udp failed (%w) and tcp fallback failed (%w)", udpErr, tcpErr)
		}
		sess := &activeSession{
			ctx:          sessCtx,
			cancel:       sessCancel,
			originator:   orig,
			transport:    sc,
			streamClient: sc,
			activeMode:   mode,
		}
		o.logSessionStarted(sess)
		return sess, nil

	default:
		dialCtx, dialCancel := context.WithTimeout(dialParentCtx, defaultConnectTimeout)
		udpCli, udpErr := o.startUDPClient(sessCtx, dialCtx, orig, psk, ctrl)
		dialCancel()
		if udpErr != nil {
			cleanup()
			return nil, udpErr
		}
		sess := &activeSession{
			ctx:        sessCtx,
			cancel:     sessCancel,
			originator: orig,
			transport:  udpCli,
			udpClient:  udpCli,
			activeMode: o.udpChannelMode(udpCli),
		}
		o.logSessionStarted(sess)
		return sess, nil
	}
}

func (o *Outbound) buildUDPClient(ctx context.Context, orig *packetOriginator, psk []byte, ctrl func(network, address string, c syscallRawConn) error) (*relay.Client, error) {
	servers, err := o.resolveUDPServers(ctx)
	if err != nil {
		return nil, err
	}
	relayCfg := o.cfg.buildRelayConfig(psk, o.cfg.relayTransport(), ctrl)
	if o.cfg.hasVia() {
		viaPSK, pskErr := deriveOrUsePSK(o.cfg.rawViaPSK, o.cfg.viaPassword)
		if pskErr != nil {
			return nil, pskErr
		}
		hopCfg := relayCfg
		hopCfg.PSK = viaPSK
		innerCfg := relayCfg
		innerCfg.MaxWire, _ = relay.CarriedSizes(relayCfg.MaxWire)
		return relay.NewCarriedClientVia(orig, servers, hopCfg, innerCfg, o.cfg.keepalive), nil
	}
	return relay.NewPacketClient(orig, servers, relayCfg, o.cfg.keepalive), nil
}

func (o *Outbound) startUDPClient(sessCtx, dialCtx context.Context, orig *packetOriginator, psk []byte, ctrl func(network, address string, c syscallRawConn) error) (*relay.Client, error) {
	cli, err := o.buildUDPClient(dialCtx, orig, psk, ctrl)
	if err != nil {
		return nil, err
	}
	startCtx, cancelStart := context.WithCancel(sessCtx)
	stopWatch := context.AfterFunc(dialCtx, cancelStart)
	err = cli.Start(startCtx)
	if !stopWatch() {
		cancelStart()
		if err == nil {
			if orig != nil {
				orig.WakeRead()
			}
			cli.Wait()
		}
		return nil, dialCtx.Err()
	}
	if err != nil {
		cancelStart()
		return nil, err
	}
	return cli, nil
}

func (o *Outbound) startUDPClientWithTimeout(sessCtx, parentCtx context.Context, orig *packetOriginator, psk []byte, ctrl func(network, address string, c syscallRawConn) error, timeout time.Duration) (*relay.Client, error) {
	attemptCtx, cancelAttempt := context.WithTimeout(parentCtx, timeout)
	defer cancelAttempt()
	return o.startUDPClient(sessCtx, attemptCtx, orig, psk, ctrl)
}

func buildClientTLSConfig(sni string, insecure bool, pin []byte) *tls.Config {
	if len(pin) == 0 {
		return streamconn.ClientTLSConfig(sni, insecure)
	}
	expected := append([]byte(nil), pin...)
	return &tls.Config{
		ServerName:         sni,
		InsecureSkipVerify: true, //nolint:gosec // custom VerifyConnection enforces exact leaf certificate SHA-256 pinning
		MinVersion:         tls.VersionTLS12,
		VerifyConnection: func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) == 0 {
				return errors.New("tsubasa: server presented no TLS certificate")
			}
			leaf := cs.PeerCertificates[0]
			now := time.Now()
			if now.Before(leaf.NotBefore) || now.After(leaf.NotAfter) {
				return errors.New("tsubasa: pinned TLS certificate is not valid at current time")
			}
			sum := sha256.Sum256(leaf.Raw)
			if subtle.ConstantTimeCompare(sum[:], expected) != 1 {
				return errors.New("tsubasa: server TLS certificate SHA-256 pin mismatch")
			}
			return nil
		},
	}
}

func (o *Outbound) startStreamClient(sessCtx, dialCtx context.Context, orig *packetOriginator, psk []byte, ctrl func(network, address string, c syscallRawConn) error) (*relay.StreamClient, string, error) {
	streamCfg := o.cfg.buildStreamRelayConfig(psk, ctrl)
	var tlsConf *tls.Config
	mode := "tcp"
	if o.cfg.look == "tls" {
		mode = "tcp_tls"
	} else if o.cfg.sni != "" || len(o.cfg.tlsPin) > 0 {
		tlsConf = buildClientTLSConfig(o.cfg.sni, o.cfg.tlsInsecure, o.cfg.tlsPin)
		mode = "tcp_tls"
	}

	sc := relay.NewStreamPacketClient(orig, relay.StreamDialerControl(o.cfg.tcpServer, tlsConf, ctrl), streamCfg)

	startCtx, cancelStart := context.WithCancel(sessCtx)
	stopWatch := context.AfterFunc(dialCtx, cancelStart)
	err := sc.Start(startCtx)
	if !stopWatch() {
		cancelStart()
		return nil, "", dialCtx.Err()
	}
	if err != nil {
		cancelStart()
		return nil, "", err
	}
	return sc, mode, nil
}

func (o *Outbound) startRuntimeFallbackMonitor(parentCtx context.Context, sess *activeSession) {
	monCtx, monCancel := context.WithCancel(sess.ctx)
	sess.fallbackCancel = monCancel
	threshold := max(o.cfg.fallbackTimeout, time.Second)
	poll := max(min(threshold/4, runtimeFallbackPoll), 100*time.Millisecond)
	activityCh := sess.activityCh

	o.spawnBackground(func() {
		var timer *time.Timer
		defer func() {
			if timer != nil {
				timer.Stop()
			}
		}()

		var lastUp, lastDown uint64
		var stalledSince time.Time
		retryBackoff := time.Second

		for {
			if monCtx.Err() != nil || sess.udpClient == nil {
				return
			}
			st := sess.udpClient.Stats()
			active := o.activeConns.Load() > 0 || o.inFlightDials.Load() > 0 || sess.udpClient.StreamsOpen() > 0
			if !active {
				stalledSince = time.Time{}
				lastUp, lastDown = st.BytesUp, st.BytesDown
				if activityCh != nil {
					select {
					case <-monCtx.Done():
						return
					case <-activityCh:
						continue
					}
				}
			} else {
				if st.BytesDown > lastDown {
					stalledSince = time.Time{}
					retryBackoff = time.Second
					lastUp, lastDown = st.BytesUp, st.BytesDown
				} else {
					if st.BytesUp > lastUp {
						if stalledSince.IsZero() {
							stalledSince = time.Now()
						}
						lastUp = st.BytesUp
					}
					if !stalledSince.IsZero() && time.Since(stalledSince) >= threshold {
						if o.triggerRuntimeTCPFallback(parentCtx, sess) {
							return
						}
						stalledSince = time.Time{}
						if timer == nil {
							timer = time.NewTimer(retryBackoff)
						} else {
							timer.Reset(retryBackoff)
						}
						select {
						case <-monCtx.Done():
							return
						case <-timer.C:
						}
						retryBackoff = min(retryBackoff*2, runtimeFallbackRetryMax)
						continue
					}
				}
			}

			if timer == nil {
				timer = time.NewTimer(poll)
			} else {
				timer.Reset(poll)
			}
			select {
			case <-monCtx.Done():
				return
			case <-timer.C:
			}
		}
	})
}

func (o *Outbound) triggerRuntimeTCPFallback(parentCtx context.Context, oldSess *activeSession) bool {
	o.mu.Lock()
	if o.closed || o.session != oldSess {
		o.mu.Unlock()
		return true
	}
	o.mu.Unlock()

	if parentCtx == nil || parentCtx.Err() != nil {
		return true
	}

	psk, err := deriveOrUsePSK(o.cfg.rawPSK, o.cfg.password)
	if err != nil {
		return true
	}
	ctrl := o.socketControl()
	sessCtx, sessCancel := context.WithCancel(parentCtx)
	orig, err := newPacketOriginator(sessCtx.Done(), o.cfg.tunMTU, o.cfg.tunAddr, o.cfg.tunAddr6, o.cfg.dnsResolver, o.cfg.lowMemory)
	if err != nil {
		sessCancel()
		return false
	}

	dialCtx, dialCancel := context.WithTimeout(parentCtx, o.cfg.fallbackTimeout)
	sc, mode, err := o.startStreamClient(sessCtx, dialCtx, orig, psk, ctrl)
	dialCancel()
	if err != nil {
		sessCancel()
		_ = orig.Close()
		o.logWarn("runtime tcp fallback dial failed",
			logging.KeyEvent, "runtime_fallback_failed",
			logging.KeyErr, err,
		)
		return false
	}

	newSess := &activeSession{
		ctx:          sessCtx,
		cancel:       sessCancel,
		originator:   orig,
		transport:    sc,
		streamClient: sc,
		activeMode:   mode,
	}

	o.mu.Lock()
	if o.closed || o.session != oldSess {
		o.mu.Unlock()
		o.teardownSession(newSess, "fallback_superseded")
		return true
	}
	o.setSessionLocked(newSess)
	o.touchActivity()
	o.mu.Unlock()

	o.fallbackCount.Add(1)
	o.logWarn("switched active tsubasa session from udp to tcp/tls",
		logging.KeyEvent, "fallback_to_tcp",
		"channel_mode", mode,
		"tcp_server", o.cfg.tcpServer,
	)
	o.teardownSession(oldSess, "runtime_fallback")
	return true
}

func (o *Outbound) udpChannelMode(cli *relay.Client) string {
	if o.cfg.transport == TransportFakeTCP {
		return "faketcp"
	}
	if cli != nil && cli.StreamsAvailable() && o.cfg.streamsTCP {
		return "udp_streams_bbr"
	}
	return "udp_packet"
}

func (o *Outbound) logSessionStarted(sess *activeSession) {
	o.logInfo("tsubasa session established",
		logging.KeyEvent, "session_started",
		"channel_mode", sess.activeMode,
		"server", o.activeServerAddr(sess),
		"fec", o.cfg.fec.Enabled,
		"harq", o.cfg.fec.HARQ,
		"paths", o.cfg.paths,
	)
}

func (o *Outbound) activeServerAddr(sess *activeSession) string {
	if sess == nil {
		return o.cfg.servers[0]
	}
	if sess.streamClient != nil {
		return o.cfg.tcpServer
	}
	if sess.transport != nil {
		idx := sess.transport.ActiveServer()
		if idx >= 0 && idx < len(o.cfg.servers) {
			return o.cfg.servers[idx]
		}
	}
	return o.cfg.servers[0]
}

func (o *Outbound) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	sess, releaseDial, err := o.acquireSession(ctx)
	if err != nil {
		o.logWarn("tsubasa session start failed",
			logging.KeyEvent, "dial_failed",
			"network", network,
			"destination", destination.String(),
			logging.KeyErr, err,
		)
		return nil, err
	}
	defer releaseDial()

	netName := N.NetworkName(network)

	switch netName {
	case N.NetworkTCP:
		copyMTU := 0
		if o.cfg.lowMemory {
			copyMTU = lowMemCopyBufferMTU
		}
		if o.cfg.streamsTCP && sess.udpClient != nil && sess.udpClient.StreamsAvailable() {
			conn, openErr := sess.udpClient.OpenStream(destination.String())
			if openErr == nil {
				return o.wrapConn(conn, sess.done(), o.pacer, copyMTU), nil
			}
			if !errors.Is(openErr, relay.ErrNoStreams) {
				return nil, openErr
			}
		}
		conn, dialErr := sess.originator.DialTCP(ctx, destination)
		if dialErr != nil {
			return nil, dialErr
		}
		return o.wrapConn(conn, sess.done(), o.pacer, copyMTU), nil

	case N.NetworkUDP:
		if o.cfg.udpOverStream && sess.udpClient != nil && sess.udpClient.DatagramsAvailable() {
			flow, openErr := sess.udpClient.OpenUDP(destination.String())
			if openErr == nil {
				return o.wrapConn(newDatagramConn(flow, destination.String()), sess.done(), nil, 0), nil
			}
			if !errors.Is(openErr, relay.ErrNoStreams) {
				return nil, openErr
			}
		}
		conn, dialErr := sess.originator.DialUDP(ctx, destination)
		if dialErr != nil {
			return nil, dialErr
		}
		return o.wrapConn(conn, sess.done(), nil, 0), nil

	default:
		return nil, fmt.Errorf("tsubasa: unsupported network %q", network)
	}
}

func (o *Outbound) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	sess, releaseDial, err := o.acquireSession(ctx)
	if err != nil {
		o.logWarn("tsubasa session start failed for udp",
			logging.KeyEvent, "dial_failed",
			"network", N.NetworkUDP,
			"destination", destination.String(),
			logging.KeyErr, err,
		)
		return nil, err
	}
	defer releaseDial()

	if o.cfg.udpOverStream && sess.udpClient != nil && sess.udpClient.DatagramsAvailable() {
		recvQueue := defaultDatagramRecvQueue
		if o.cfg.lowMemory {
			recvQueue = lowMemDatagramRecvQueue
		}
		return o.wrapPacketConn(newDatagramPacketConn(sess.udpClient, recvQueue)), nil
	}

	pc, err := sess.originator.ListenPacket(destination)
	if err != nil {
		return nil, err
	}
	return o.wrapPacketConn(pc), nil
}

func (o *Outbound) spawnBackground(fn func()) {
	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		return
	}
	o.bgWG.Add(1)
	o.mu.Unlock()
	go func() {
		defer o.bgWG.Done()
		fn()
	}()
}

func (o *Outbound) onConnClosed() {
	remaining := o.activeConns.Add(-1)
	o.touchActivity()
	if remaining == 0 && !o.referenced.Load() {
		o.spawnBackground(func() {
			o.quiesceIfIdle(true)
		})
	}
}

func (o *Outbound) currentRTT() time.Duration {
	o.mu.Lock()
	sess := o.session
	o.mu.Unlock()
	if sess == nil || sess.transport == nil {
		return 0
	}
	st := sess.transport.Stats()
	if st.MinRTT > 0 {
		return st.MinRTT
	}
	return st.LastRTT
}

func (s *activeSession) done() <-chan struct{} {
	if s == nil || s.ctx == nil {
		return nil
	}
	return s.ctx.Done()
}

func (o *Outbound) wrapConn(conn net.Conn, sessDone <-chan struct{}, pacer *uploadPacer, copyBufferMTU int) net.Conn {
	o.activeConns.Add(1)
	o.touchActivity()
	base := &trackedConn{
		outbound:      o,
		pacer:         pacer,
		copyBufferMTU: copyBufferMTU,
		sessDone:      sessDone,
		closedCh:      make(chan struct{}),
		dlNotify:      make(chan struct{}, 1),
		localAddr:     conn.LocalAddr(),
		remoteAddr:    conn.RemoteAddr(),
	}
	base.conn.Store(&conn)
	if _, ok := conn.(interface{ CloseWrite() error }); ok {
		return &trackedWriteCloserConn{trackedConn: base}
	}
	return base
}

func (o *Outbound) wrapPacketConn(pc net.PacketConn) net.PacketConn {
	o.activeConns.Add(1)
	o.touchActivity()
	wrapped := &trackedPacketConn{
		outbound:  o,
		localAddr: pc.LocalAddr(),
	}
	wrapped.pc.Store(&pc)
	return wrapped
}

// trackedConn stores the underlying net.Conn in an atomic pointer and clears it on Close so
// closed handles cannot pin upstream tsubasa stream buffers or closed rstream.Conn state.
type trackedConn struct {
	conn          atomic.Pointer[net.Conn]
	localAddr     net.Addr
	remoteAddr    net.Addr
	outbound      *Outbound
	pacer         *uploadPacer
	copyBufferMTU int
	sessDone      <-chan struct{}
	closedCh      chan struct{}
	dlNotify      chan struct{}
	deadlineMu    sync.Mutex
	writeDeadline time.Time
	once          sync.Once
	closeErr      error
}

func (c *trackedConn) loadConn() net.Conn {
	ptr := c.conn.Load()
	if ptr == nil {
		return nil
	}
	return *ptr
}

func (c *trackedConn) LocalAddr() net.Addr  { return c.localAddr }
func (c *trackedConn) RemoteAddr() net.Addr { return c.remoteAddr }

// ReaderMTU and WriterMTU bound sing's TCP bufio copy buffers at 16 KiB in low-memory mode
// so IncreaseBuffer does not inflate concurrent streams to 64 KiB/72 KiB pooled slabs,
// while UDP connected wrappers keep copyBufferMTU=0 to preserve sing's 8 KiB UDPBufferSize.
func (c *trackedConn) ReaderMTU() int { return c.copyBufferMTU }
func (c *trackedConn) WriterMTU() int { return c.copyBufferMTU }

func (c *trackedConn) Read(p []byte) (int, error) {
	conn := c.loadConn()
	if conn == nil {
		return 0, net.ErrClosed
	}
	n, err := conn.Read(p)
	if n > 0 {
		c.outbound.touchActivity()
	}
	return n, err
}

func (c *trackedConn) Write(p []byte) (int, error) {
	conn := c.loadConn()
	if conn == nil {
		return 0, net.ErrClosed
	}
	if c.pacer == nil || len(p) == 0 {
		n, err := conn.Write(p)
		if n > 0 {
			c.outbound.touchActivity()
		}
		return n, err
	}
	total := 0
	for total < len(p) {
		end := min(total+uploadPacerWriteChunk, len(p))
		chunk := p[total:end]
		if err := c.pacer.acquire(len(chunk), c.loadWriteDeadline, c.dlNotify, c.closedCh, c.sessDone); err != nil {
			return total, err
		}
		conn = c.loadConn()
		if conn == nil {
			return total, net.ErrClosed
		}
		n, err := conn.Write(chunk)
		if n > 0 {
			total += n
			c.outbound.touchActivity()
		}
		if err != nil {
			return total, err
		}
		if n == 0 {
			return total, io.ErrShortWrite
		}
	}
	return total, nil
}

func (c *trackedConn) SetDeadline(t time.Time) error {
	c.storeWriteDeadline(t)
	conn := c.loadConn()
	if conn == nil {
		return net.ErrClosed
	}
	return conn.SetDeadline(t)
}

func (c *trackedConn) SetReadDeadline(t time.Time) error {
	conn := c.loadConn()
	if conn == nil {
		return net.ErrClosed
	}
	return conn.SetReadDeadline(t)
}

func (c *trackedConn) SetWriteDeadline(t time.Time) error {
	c.storeWriteDeadline(t)
	conn := c.loadConn()
	if conn == nil {
		return net.ErrClosed
	}
	return conn.SetWriteDeadline(t)
}

func (c *trackedConn) storeWriteDeadline(t time.Time) {
	c.deadlineMu.Lock()
	c.writeDeadline = t
	c.deadlineMu.Unlock()
	select {
	case c.dlNotify <- struct{}{}:
	default:
	}
}

func (c *trackedConn) loadWriteDeadline() time.Time {
	c.deadlineMu.Lock()
	dl := c.writeDeadline
	c.deadlineMu.Unlock()
	return dl
}

func (c *trackedConn) Close() error {
	c.once.Do(func() {
		defer c.outbound.onConnClosed()
		close(c.closedCh)
		if ptr := c.conn.Swap(nil); ptr != nil {
			conn := *ptr
			c.closeErr = conn.Close()
			// Upstream rstream.Stream.Close() does not stop deadlineTimer until cleared with zero time.
			_ = conn.SetReadDeadline(time.Time{})
		}
	})
	return c.closeErr
}

type trackedWriteCloserConn struct {
	*trackedConn
}

func (c *trackedWriteCloserConn) CloseWrite() error {
	conn := c.loadConn()
	if conn == nil {
		return net.ErrClosed
	}
	cw, ok := conn.(interface{ CloseWrite() error })
	if !ok {
		return nil
	}
	return cw.CloseWrite()
}

type trackedPacketConn struct {
	pc        atomic.Pointer[net.PacketConn]
	localAddr net.Addr
	outbound  *Outbound
	once      sync.Once
	closeErr  error
}

func (c *trackedPacketConn) loadPC() net.PacketConn {
	ptr := c.pc.Load()
	if ptr == nil {
		return nil
	}
	return *ptr
}

func (c *trackedPacketConn) LocalAddr() net.Addr { return c.localAddr }

func (c *trackedPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	pc := c.loadPC()
	if pc == nil {
		return 0, nil, net.ErrClosed
	}
	n, addr, err := pc.ReadFrom(p)
	if n > 0 {
		c.outbound.touchActivity()
	}
	return n, addr, err
}

func (c *trackedPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	pc := c.loadPC()
	if pc == nil {
		return 0, net.ErrClosed
	}
	n, err := pc.WriteTo(p, addr)
	if n > 0 {
		c.outbound.touchActivity()
	}
	return n, err
}

func (c *trackedPacketConn) SetDeadline(t time.Time) error {
	pc := c.loadPC()
	if pc == nil {
		return net.ErrClosed
	}
	return pc.SetDeadline(t)
}

func (c *trackedPacketConn) SetReadDeadline(t time.Time) error {
	pc := c.loadPC()
	if pc == nil {
		return net.ErrClosed
	}
	return pc.SetReadDeadline(t)
}

func (c *trackedPacketConn) SetWriteDeadline(t time.Time) error {
	pc := c.loadPC()
	if pc == nil {
		return net.ErrClosed
	}
	return pc.SetWriteDeadline(t)
}

func (c *trackedPacketConn) Close() error {
	c.once.Do(func() {
		defer c.outbound.onConnClosed()
		if ptr := c.pc.Swap(nil); ptr != nil {
			pc := *ptr
			c.closeErr = pc.Close()
			_ = pc.SetReadDeadline(time.Time{})
		}
	})
	return c.closeErr
}

type datagramConn struct {
	flow     atomic.Pointer[relay.DatagramFlow]
	remote   string
	once     sync.Once
	closeErr error
}

func newDatagramConn(flow relay.DatagramFlow, remote string) *datagramConn {
	dc := &datagramConn{remote: remote}
	if flow != nil {
		dc.flow.Store(&flow)
	}
	return dc
}

func (c *datagramConn) loadFlow() relay.DatagramFlow {
	ptr := c.flow.Load()
	if ptr == nil {
		return nil
	}
	return *ptr
}

func (c *datagramConn) Read(p []byte) (int, error) {
	flow := c.loadFlow()
	if flow == nil {
		return 0, net.ErrClosed
	}
	data, err := flow.ReadDatagram()
	if err != nil {
		return 0, err
	}
	return copy(p, data), nil
}

func (c *datagramConn) Write(p []byte) (int, error) {
	flow := c.loadFlow()
	if flow == nil {
		return 0, net.ErrClosed
	}
	if err := flow.SendDatagram(p); err != nil && !errors.Is(err, relay.ErrDatagramTooLarge) {
		return 0, err
	}
	return len(p), nil
}

func (c *datagramConn) Close() error {
	c.once.Do(func() {
		if ptr := c.flow.Swap(nil); ptr != nil {
			flow := *ptr
			c.closeErr = flow.Close()
			// Upstream rstream.Stream.Close() leaves deadlineTimer active until cleared with zero time.
			_ = flow.SetReadDeadline(time.Time{})
		}
	})
	return c.closeErr
}

func (c *datagramConn) LocalAddr() net.Addr  { return &net.UDPAddr{IP: net.IPv4zero, Port: 0} }
func (c *datagramConn) RemoteAddr() net.Addr { return datagramAddr(c.remote) }

func (c *datagramConn) SetDeadline(t time.Time) error {
	flow := c.loadFlow()
	if flow == nil {
		return net.ErrClosed
	}
	return flow.SetReadDeadline(t)
}

func (c *datagramConn) SetReadDeadline(t time.Time) error {
	flow := c.loadFlow()
	if flow == nil {
		return net.ErrClosed
	}
	return flow.SetReadDeadline(t)
}

func (c *datagramConn) SetWriteDeadline(time.Time) error { return nil }

type datagramAddr string

func (a datagramAddr) Network() string { return N.NetworkUDP }
func (a datagramAddr) String() string  { return string(a) }

type datagramPacket struct {
	data []byte
	from net.Addr
}

type datagramPacketConn struct {
	client *relay.Client

	mu        sync.Mutex
	flows     map[string]relay.DatagramFlow
	deadline  time.Time
	dlNotify  chan struct{}
	closed    bool
	closedCh  chan struct{}
	recvCh    chan datagramPacket
	pumpWG    sync.WaitGroup
	closeOnce sync.Once
}

func newDatagramPacketConn(client *relay.Client, recvQueue int) *datagramPacketConn {
	if recvQueue <= 0 {
		recvQueue = defaultDatagramRecvQueue
	}
	return &datagramPacketConn{
		client:   client,
		flows:    make(map[string]relay.DatagramFlow),
		dlNotify: make(chan struct{}, 1),
		closedCh: make(chan struct{}),
		recvCh:   make(chan datagramPacket, recvQueue),
	}
}

func cloneRemoteAddr(addr net.Addr, dest M.Socksaddr) net.Addr {
	if ua, ok := addr.(*net.UDPAddr); ok && ua != nil {
		cp := *ua
		cp.IP = append(net.IP(nil), ua.IP...)
		return &cp
	}
	if dest.IsIP() {
		return &net.UDPAddr{
			IP:   append(net.IP(nil), dest.Addr.Unmap().AsSlice()...),
			Port: int(dest.Port),
		}
	}
	return datagramAddr(dest.String())
}

func (c *datagramPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	dest := M.SocksaddrFromNet(addr)
	key := dest.String()

	c.mu.Lock()
	if c.closed || c.client == nil {
		c.mu.Unlock()
		return 0, net.ErrClosed
	}
	flow, ok := c.flows[key]
	client := c.client
	c.mu.Unlock()

	if !ok {
		opened, err := client.OpenUDP(key)
		if err != nil {
			return 0, err
		}
		c.mu.Lock()
		if c.closed {
			c.mu.Unlock()
			_ = opened.Close()
			_ = opened.SetReadDeadline(time.Time{})
			return 0, net.ErrClosed
		}
		if existing, exists := c.flows[key]; exists {
			c.mu.Unlock()
			_ = opened.Close()
			_ = opened.SetReadDeadline(time.Time{})
			flow = existing
		} else {
			c.flows[key] = opened
			flow = opened
			c.pumpWG.Add(1)
			c.mu.Unlock()
			go c.pumpFlow(key, cloneRemoteAddr(addr, dest), opened)
		}
	}

	if err := flow.SendDatagram(p); err != nil && !errors.Is(err, relay.ErrDatagramTooLarge) {
		return 0, err
	}
	return len(p), nil
}

func (c *datagramPacketConn) pumpFlow(key string, remote net.Addr, flow relay.DatagramFlow) {
	defer func() {
		_ = flow.Close()
		// Clear the 2-minute deadlineTimer so closed streams cannot pin closed rstream.Conn in Go's timer heap.
		_ = flow.SetReadDeadline(time.Time{})
		c.mu.Lock()
		if c.flows[key] == flow {
			delete(c.flows, key)
		}
		c.mu.Unlock()
		c.pumpWG.Done()
	}()

	for {
		select {
		case <-c.closedCh:
			return
		default:
		}
		_ = flow.SetReadDeadline(time.Now().Add(udpDatagramFlowTimeout))
		data, err := flow.ReadDatagram()
		if err != nil {
			return
		}
		select {
		case <-c.closedCh:
			return
		default:
		}
		select {
		case c.recvCh <- datagramPacket{data: data, from: remote}:
		case <-c.closedCh:
			return
		}
	}
}

func (c *datagramPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	for {
		select {
		case pkt := <-c.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-c.closedCh:
			return 0, nil, net.ErrClosed
		default:
		}

		c.mu.Lock()
		deadline := c.deadline
		c.mu.Unlock()

		var timeoutCh <-chan time.Time
		if !deadline.IsZero() {
			wait := time.Until(deadline)
			if wait <= 0 {
				return 0, nil, os.ErrDeadlineExceeded
			}
			if timer == nil {
				timer = time.NewTimer(wait)
			} else {
				timer.Reset(wait)
			}
			timeoutCh = timer.C
		} else if timer != nil {
			timer.Stop()
		}

		select {
		case pkt := <-c.recvCh:
			return copy(p, pkt.data), pkt.from, nil
		case <-c.closedCh:
			return 0, nil, net.ErrClosed
		case <-timeoutCh:
			return 0, nil, os.ErrDeadlineExceeded
		case <-c.dlNotify:
			if timer != nil {
				timer.Stop()
			}
		}
	}
}

func (c *datagramPacketConn) Close() error {
	c.closeOnce.Do(func() {
		c.mu.Lock()
		c.closed = true
		c.client = nil
		close(c.closedCh)
		flows := make([]relay.DatagramFlow, 0, len(c.flows))
		for k, f := range c.flows {
			flows = append(flows, f)
			delete(c.flows, k)
		}
		c.mu.Unlock()

		for _, f := range flows {
			_ = f.Close()
			_ = f.SetReadDeadline(time.Time{})
		}
		// Wait for all pumpFlow goroutines to exit and clear their deadline timers before draining recvCh.
		c.pumpWG.Wait()
		for {
			select {
			case <-c.recvCh:
			default:
				return
			}
		}
	})
	return nil
}

func (c *datagramPacketConn) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4zero, Port: 0}
}

func (c *datagramPacketConn) SetDeadline(t time.Time) error {
	return c.SetReadDeadline(t)
}

func (c *datagramPacketConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.deadline = t
	c.mu.Unlock()
	select {
	case c.dlNotify <- struct{}{}:
	default:
	}
	return nil
}

func (c *datagramPacketConn) SetWriteDeadline(time.Time) error {
	return nil
}
