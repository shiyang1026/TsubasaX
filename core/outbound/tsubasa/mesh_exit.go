package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"strings"
	"sync"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxlog "github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

var (
	_ adapter.Outbound  = (*MeshExitOutbound)(nil)
	_ adapter.Lifecycle = (*MeshExitOutbound)(nil)
	_ adapter.Referrer  = (*MeshExitOutbound)(nil)
)

type MeshExitOptions struct {
	Endpoint string `json:"endpoint"`
	ExitNode string `json:"exit_node"`
	ViaNode  string `json:"via_node,omitempty"`
}

func RegisterMeshExitOutbound(r *outbound.Registry) {
	outbound.Register[MeshExitOptions](r, MeshExitType, NewMeshExitOutbound)
}

type MeshExitOutbound struct {
	outbound.Adapter
	endpointTag     string
	exitNode        string
	viaNode         string
	endpointManager adapter.EndpointManager
	endpoint        *MeshEndpoint
	boxLogger       boxlog.ContextLogger
	slogLogger      *slog.Logger
	lowMemory       bool

	mu            sync.Mutex
	lifecycleCtx  context.Context
	lifecycleStop context.CancelFunc
	closed        bool
	exit          *relay.NodeExit
	exitCancel    context.CancelFunc
}

func NewMeshExitOutbound(ctx context.Context, _ adapter.Router, logger boxlog.ContextLogger, tag string, opts MeshExitOptions) (adapter.Outbound, error) {
	epTag := strings.TrimSpace(opts.Endpoint)
	if epTag == "" {
		return nil, fmt.Errorf("tsubasa-mesh-exit[%s]: endpoint tag is required", tag)
	}
	exitNode := strings.TrimSpace(opts.ExitNode)
	if exitNode == "" {
		return nil, fmt.Errorf("tsubasa-mesh-exit[%s]: exit_node is required", tag)
	}
	return &MeshExitOutbound{
		Adapter:         outbound.NewAdapter(MeshExitType, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		endpointTag:     epTag,
		exitNode:        exitNode,
		viaNode:         strings.TrimSpace(opts.ViaNode),
		endpointManager: service.FromContext[adapter.EndpointManager](ctx),
		boxLogger:       logger,
		slogLogger:      slog.Default().With(logging.KeyComponent, "outbound/tsubasa-mesh-exit", "tag", tag),
		lowMemory:       isLowMemoryMode(),
	}, nil
}

func (o *MeshExitOutbound) References() ([]string, []string) {
	return []string{o.endpointTag}, nil
}

func (o *MeshExitOutbound) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	if stage != adapter.StartStateInitialize {
		return nil
	}
	if o.endpointManager == nil {
		return fmt.Errorf("tsubasa-mesh-exit[%s]: endpoint manager unavailable", o.Tag())
	}
	raw, loaded := o.endpointManager.Get(o.endpointTag)
	if !loaded {
		return fmt.Errorf("tsubasa-mesh-exit[%s]: endpoint %q not found", o.Tag(), o.endpointTag)
	}
	ep, ok := raw.(*MeshEndpoint)
	if !ok {
		return fmt.Errorf("tsubasa-mesh-exit[%s]: endpoint %q is not %s", o.Tag(), o.endpointTag, MeshEndpointType)
	}

	o.mu.Lock()
	o.endpoint = ep
	o.lifecycleCtx, o.lifecycleStop = context.WithCancel(scope.Context())
	o.closed = false
	o.mu.Unlock()
	scope.Add(o.Close)
	o.logInfo("mesh exit outbound bound to endpoint",
		logging.KeyEvent, "mesh_exit_started",
		"endpoint", o.endpointTag,
		"exit_node", o.exitNode,
		"via_node", o.viaNode,
	)
	return nil
}

func (o *MeshExitOutbound) Close() error {
	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		return nil
	}
	o.closed = true
	if o.exitCancel != nil {
		o.exitCancel()
		o.exitCancel = nil
	}
	o.exit = nil
	if o.lifecycleStop != nil {
		o.lifecycleStop()
	}
	o.mu.Unlock()
	o.logInfo("mesh exit outbound closed",
		logging.KeyEvent, "mesh_exit_closed",
		"exit_node", o.exitNode,
		"via_node", o.viaNode,
	)
	return nil
}

func (o *MeshExitOutbound) acquireExit(ctx context.Context) (*relay.NodeExit, error) {
	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		return nil, net.ErrClosed
	}
	if o.exit != nil && !o.exit.Gone() {
		exit := o.exit
		o.mu.Unlock()
		return exit, nil
	}
	if o.exitCancel != nil {
		o.exitCancel()
		o.exitCancel = nil
	}
	o.exit = nil
	ep := o.endpoint
	//nolint:contextcheck // exit session lifecycle is bound to outbound lifecycleCtx, not the first dialer's ctx
	parentCtx := o.lifecycleCtx
	if parentCtx == nil {
		parentCtx = context.WithoutCancel(ctx)
	}
	o.mu.Unlock()

	if ep == nil {
		return nil, errors.New("tsubasa-mesh-exit: endpoint not initialized")
	}

	exitCtx, exitCancel := context.WithCancel(parentCtx)
	exit, hasVia, err := ep.OpenExit(o.exitNode, o.viaNode, meshExitNoopPacketIO{ctx: exitCtx})
	if err != nil {
		exitCancel()
		o.logWarn("mesh exit session open failed",
			logging.KeyEvent, "mesh_exit_session_open_failed",
			"exit_node", o.exitNode,
			"via_node", o.viaNode,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		return nil, err
	}

	// Only start a dedicated via-session when via_node is specified; direct exits reuse the
	// mesh's active talk directly via OpenStream/OpenUDP without spinning up an unused netstack.
	if hasVia {
		startCtx, cancelStart := context.WithCancel(exitCtx)
		stopWatch := context.AfterFunc(ctx, cancelStart)
		startErr := exit.Start(startCtx)
		if !stopWatch() {
			cancelStart()
			exitCancel()
			o.logWarn("mesh exit via session start canceled",
				logging.KeyEvent, "mesh_exit_session_open_failed",
				"exit_node", o.exitNode,
				"via_node", o.viaNode,
				logging.KeyErr, ctx.Err(),
			)
			return nil, ctx.Err()
		}
		if startErr != nil {
			cancelStart()
			exitCancel()
			o.logWarn("mesh exit via session start failed",
				logging.KeyEvent, "mesh_exit_session_open_failed",
				"exit_node", o.exitNode,
				"via_node", o.viaNode,
				logging.KeyErr, logging.RedactURI(startErr.Error()),
			)
			return nil, startErr
		}
	}

	o.mu.Lock()
	if o.closed {
		o.mu.Unlock()
		exitCancel()
		return nil, net.ErrClosed
	}
	if o.exit != nil && !o.exit.Gone() {
		existing := o.exit
		o.mu.Unlock()
		exitCancel()
		return existing, nil
	}
	o.exit = exit
	o.exitCancel = exitCancel
	o.mu.Unlock()
	o.logInfo("mesh exit session opened",
		logging.KeyEvent, "mesh_exit_session_opened",
		"exit_node", o.exitNode,
		"via_node", o.viaNode,
		"has_via", hasVia,
	)
	return exit, nil
}

func (o *MeshExitOutbound) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	exit, err := o.acquireExit(ctx)
	if err != nil {
		return nil, err
	}
	switch N.NetworkName(network) {
	case N.NetworkTCP:
		conn, openErr := exit.OpenStream(destination.String())
		if openErr != nil {
			o.logWarn("mesh exit tcp dial failed",
				logging.KeyEvent, "mesh_exit_dial_failed",
				"network", N.NetworkTCP,
				"exit_node", o.exitNode,
				"via_node", o.viaNode,
				logging.KeyErr, logging.RedactURI(openErr.Error()),
			)
			return nil, openErr
		}
		return conn, nil
	case N.NetworkUDP:
		flow, openErr := exit.OpenUDP(destination.String())
		if openErr != nil {
			o.logWarn("mesh exit udp dial failed",
				logging.KeyEvent, "mesh_exit_dial_failed",
				"network", N.NetworkUDP,
				"exit_node", o.exitNode,
				"via_node", o.viaNode,
				logging.KeyErr, logging.RedactURI(openErr.Error()),
			)
			return nil, openErr
		}
		return newDatagramConn(flow, destination.String()), nil
	default:
		return nil, fmt.Errorf("tsubasa-mesh-exit: unsupported network %q", network)
	}
}

func (o *MeshExitOutbound) ListenPacket(ctx context.Context, _ M.Socksaddr) (net.PacketConn, error) {
	exit, err := o.acquireExit(ctx)
	if err != nil {
		return nil, err
	}
	recvQueue, maxFlows, flowTimeout := datagramConnLimits(o.lowMemory)
	return newDatagramPacketConn(exit, recvQueue, maxFlows, flowTimeout), nil
}

func (o *MeshExitOutbound) Telemetry() OutboundTelemetry {
	o.mu.Lock()
	exit := o.exit
	o.mu.Unlock()

	target := o.exitNode
	if o.viaNode != "" {
		target = o.viaNode + ">" + o.exitNode
	}

	snap := OutboundTelemetry{
		Tag:             o.Tag(),
		ChannelMode:     "mesh_exit",
		Transport:       MeshExitType,
		ActiveTransport: MeshExitType,
		ActiveServer:    target,
		Quiesced:        exit == nil || exit.Gone(),
	}
	if exit == nil || exit.Gone() {
		return snap
	}

	snap.StreamsAvailable = exit.StreamsAvailable()
	snap.DatagramsAvailable = exit.DatagramsAvailable()
	snap.OpenStreams = exit.StreamsOpen()
	if points, ok := exit.Score(); ok {
		snap.ScoreAvailable = true
		snap.ScorePoints = points
	}

	rawPaths := exit.Paths()
	if len(rawPaths) > 0 {
		snap.Paths = make([]PathTelemetry, 0, len(rawPaths))
		for _, p := range rawPaths {
			pt := PathTelemetry{
				ID:       p.ID,
				Active:   p.Active,
				Dead:     p.Dead,
				RTTms:    durationMs(p.MinRTT),
				Known:    p.Known,
				InKnown:  p.InKnown,
				Pressed:  p.Pressed,
				Sent:     p.Sent,
				Received: p.Recv,
			}
			if p.Known {
				pt.LossRate = p.Loss
			}
			if p.InKnown {
				pt.LossInRate = p.LossIn
			}
			snap.Paths = append(snap.Paths, pt)
		}
	}

	st := exit.Stats()
	snap.RTTms = durationMs(st.LastRTT)
	snap.MinRTTms = durationMs(st.MinRTT)
	snap.BtlBwMbps = st.BtlBw * 8 / 1e6
	snap.LossRate = st.Loss
	if snap.LossRate == 0 {
		if loss, ok := aggregateActivePathLoss(rawPaths); ok {
			snap.LossRate = loss
		}
	}
	snap.MaxWire = st.MaxWire
	snap.WindowLo = st.Window.Lo
	snap.WindowHi = st.Window.Hi
	snap.BytesUp = st.BytesUp
	snap.BytesDown = st.BytesDown
	snap.Secured = st.Secured
	return snap
}

type meshExitNoopPacketIO struct {
	ctx context.Context
}

func (n meshExitNoopPacketIO) ReadPacket() ([]byte, error) {
	<-n.ctx.Done()
	return nil, relay.ErrNoPacket
}

func (meshExitNoopPacketIO) WritePacket([]byte) error { return nil }
func (meshExitNoopPacketIO) Close() error             { return nil }

func (o *MeshExitOutbound) logInfo(msg string, args ...any) {
	if o.boxLogger != nil {
		o.boxLogger.Info(formatBoxLogMessage(msg, args))
		return
	}
	if o.slogLogger != nil {
		o.slogLogger.Info(msg, args...)
	}
}

func (o *MeshExitOutbound) logWarn(msg string, args ...any) {
	if o.boxLogger != nil {
		o.boxLogger.Warn(formatBoxLogMessage(msg, args))
		return
	}
	if o.slogLogger != nil {
		o.slogLogger.Warn(msg, args...)
	}
}
