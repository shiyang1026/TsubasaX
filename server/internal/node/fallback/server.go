package fallback

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	anytls "github.com/anytls/sing-anytls"
	"github.com/anytls/sing-anytls/padding"
	"github.com/sagernet/sing/common/auth"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/common/uot"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

const (
	defaultDialTimeout       = 10 * time.Second
	defaultUDPIdleTimeout    = 2 * time.Minute
	defaultCertCheckInterval = 2 * time.Second
	defaultUoTDNSCacheTTL    = 30 * time.Second
	maxUoTDNSCacheEntries    = 1024
	maxUDPPacketSize         = 65535
)

var awsIPv6IMDSPrefix = netip.MustParsePrefix("fd00:ec2::254/128")

type Config struct {
	ListenAddr           string
	CertPath             string
	KeyPath              string
	PeersPath            string
	BlockedPrefixes      []netip.Prefix
	AllowLoopbackForTest bool
	DialTimeout          time.Duration
	UDPIdleTimeout       time.Duration
	Logger               *slog.Logger
}

func ParseBlockedPrefixes(cidrs ...string) ([]netip.Prefix, error) {
	out := make([]netip.Prefix, 0, len(cidrs))
	for _, raw := range cidrs {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		pfx, err := netip.ParsePrefix(trimmed)
		if err != nil {
			return nil, fmt.Errorf("invalid blocked prefix %q: %w", trimmed, err)
		}
		out = append(out, pfx.Masked())
	}
	return out, nil
}

type certMeta struct {
	certMod time.Time
	certSz  int64
	keyMod  time.Time
	keySz   int64
}

type peerSnapshot struct {
	gen   uint64
	svc   *anytls.Service
	users map[[32]byte]string
}

type activeConn struct {
	conn    net.Conn
	gen     uint64
	hasHash bool
	hash    [32]byte
	user    string
}

type activeConnCtxKey struct{}

type authSniffConn struct {
	net.Conn
	seen   int
	hash   [32]byte
	onHash func([32]byte)
}

func (c *authSniffConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if n > 0 && c.seen < len(c.hash) {
		copied := copy(c.hash[c.seen:], p[:n])
		c.seen += copied
		if c.seen == len(c.hash) && c.onHash != nil {
			c.onHash(c.hash)
		}
	}
	return n, err
}

type dnsCacheEntry struct {
	addrs     []netip.Addr
	expiresAt time.Time
}

type Server struct {
	cfg        Config
	logger     *slog.Logger
	singLogger logger.ContextLogger

	peerMu      sync.RWMutex
	peerSnap    *peerSnapshot
	peerGen     uint64
	activeConns map[*activeConn]struct{}

	dnsCacheMu sync.RWMutex
	dnsCache   map[string]dnsCacheEntry

	certMu        sync.RWMutex
	cert          *tls.Certificate
	certMeta      certMeta
	lastCertCheck time.Time

	lnMu sync.Mutex
	ln   net.Listener
}

func New(cfg Config) (*Server, error) {
	if strings.TrimSpace(cfg.CertPath) == "" || strings.TrimSpace(cfg.KeyPath) == "" {
		return nil, errors.New("fallback server requires cert and key paths")
	}
	if strings.TrimSpace(cfg.PeersPath) == "" {
		return nil, errors.New("fallback server requires peers path")
	}
	if cfg.DialTimeout <= 0 {
		cfg.DialTimeout = defaultDialTimeout
	}
	if cfg.UDPIdleTimeout <= 0 {
		cfg.UDPIdleTimeout = defaultUDPIdleTimeout
	}
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}
	subLog := log.With("subsystem", "fallback/anytls")
	s := &Server{
		cfg:         cfg,
		logger:      subLog,
		singLogger:  slogBridge{logger: subLog},
		activeConns: make(map[*activeConn]struct{}),
		dnsCache:    make(map[string]dnsCacheEntry),
	}
	if err := s.ReloadCert(); err != nil {
		return nil, fmt.Errorf("load initial fallback tls certificate: %w", err)
	}
	if _, err := s.ReloadPeers(); err != nil {
		return nil, fmt.Errorf("load initial fallback peers: %w", err)
	}
	return s, nil
}

// ReloadPeers atomically replaces the AnyTLS service instance with active (non-revoked)
// peers from peers.toml so concurrent handshakes never race on sing-anytls's unsynchronized map,
// and terminates established sessions whose credentials were revoked, removed, or rotated.
func (s *Server) ReloadPeers() (int, error) {
	data, err := os.ReadFile(s.cfg.PeersPath)
	if err != nil {
		return 0, fmt.Errorf("read peers file %s: %w", s.cfg.PeersPath, err)
	}
	list, err := peers.Parse(data)
	if err != nil {
		return 0, fmt.Errorf("parse peers file %s: %w", s.cfg.PeersPath, err)
	}
	users := make([]anytls.User, 0, len(list))
	validHashes := make(map[[32]byte]string, len(list))
	skippedRelay := 0
	for _, p := range list {
		if p.Revoked() {
			continue
		}
		// Never admit zero-trust Mesh relay peers (to = "<node>") into the entry node's
		// local AnyTLS fallback outbound; those passwords only unlock forwarding into Mesh.
		if strings.TrimSpace(p.To) != "" {
			skippedRelay++
			continue
		}
		users = append(users, anytls.User{
			Name:     p.Name,
			Password: p.Password,
		})
		validHashes[sha256.Sum256([]byte(p.Password))] = p.Name
	}
	svc, err := anytls.NewService(anytls.ServiceConfig{
		Users:         users,
		PaddingScheme: padding.DefaultPaddingScheme,
		Handler:       s,
		Logger:        s.singLogger,
	})
	if err != nil {
		return 0, fmt.Errorf("build anytls service: %w", err)
	}

	var toClose []net.Conn
	s.peerMu.Lock()
	s.peerGen++
	newSnap := &peerSnapshot{
		gen:   s.peerGen,
		svc:   svc,
		users: validHashes,
	}
	s.peerSnap = newSnap
	for ac := range s.activeConns {
		if !ac.hasHash {
			continue
		}
		newUser, ok := validHashes[ac.hash]
		if !ok || (ac.user != "" && newUser != ac.user) {
			toClose = append(toClose, ac.conn)
		}
	}
	s.peerMu.Unlock()

	for _, c := range toClose {
		_ = c.Close()
	}

	s.logger.Info("loaded anytls fallback peers",
		logging.KeyEvent, "fallback_peers_reloaded",
		"active_peers", len(users),
		"skipped_relay_peers", skippedRelay,
		"total_peers", len(list),
		"disconnected_sessions", len(toClose),
	)
	return len(users), nil
}

func (s *Server) ReloadCert() error {
	certInfo, err := os.Stat(s.cfg.CertPath)
	if err != nil {
		return fmt.Errorf("stat cert %s: %w", s.cfg.CertPath, err)
	}
	keyInfo, err := os.Stat(s.cfg.KeyPath)
	if err != nil {
		return fmt.Errorf("stat key %s: %w", s.cfg.KeyPath, err)
	}
	pair, err := tls.LoadX509KeyPair(s.cfg.CertPath, s.cfg.KeyPath)
	if err != nil {
		return fmt.Errorf("load tls keypair: %w", err)
	}
	s.certMu.Lock()
	s.cert = &pair
	s.certMeta = certMeta{
		certMod: certInfo.ModTime(),
		certSz:  certInfo.Size(),
		keyMod:  keyInfo.ModTime(),
		keySz:   keyInfo.Size(),
	}
	s.lastCertCheck = time.Now()
	s.certMu.Unlock()
	return nil
}

func (s *Server) getCertificate(_ *tls.ClientHelloInfo) (*tls.Certificate, error) {
	now := time.Now()
	s.certMu.RLock()
	cached := s.cert
	lastCheck := s.lastCertCheck
	s.certMu.RUnlock()

	if cached != nil && now.Sub(lastCheck) < defaultCertCheckInterval {
		return cached, nil
	}

	s.certMu.Lock()
	defer s.certMu.Unlock()
	if s.cert != nil && now.Sub(s.lastCertCheck) < defaultCertCheckInterval {
		return s.cert, nil
	}
	s.lastCertCheck = now

	ci, cerr := os.Stat(s.cfg.CertPath)
	ki, kerr := os.Stat(s.cfg.KeyPath)
	if cerr == nil && kerr == nil {
		curMeta := certMeta{
			certMod: ci.ModTime(),
			certSz:  ci.Size(),
			keyMod:  ki.ModTime(),
			keySz:   ki.Size(),
		}
		if s.cert == nil || curMeta != s.certMeta {
			pair, lerr := tls.LoadX509KeyPair(s.cfg.CertPath, s.cfg.KeyPath)
			if lerr == nil {
				s.cert = &pair
				s.certMeta = curMeta
				s.logger.Info("reloaded fallback tls certificate",
					logging.KeyEvent, "fallback_cert_reloaded",
				)
			} else {
				s.logger.Warn("failed to hot-reload fallback tls certificate; retaining previous cert",
					logging.KeyEvent, "fallback_cert_reload_failed",
					logging.KeyErr, lerr,
				)
			}
		}
	}
	if s.cert == nil {
		return nil, errors.New("no tls certificate loaded")
	}
	return s.cert, nil
}

func (s *Server) ListenAndServe(ctx context.Context) error {
	addr := strings.TrimSpace(s.cfg.ListenAddr)
	if addr == "" {
		return errors.New("fallback listen address must not be empty")
	}
	rawLn, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("listen anytls fallback %s: %w", addr, err)
	}
	return s.Serve(ctx, rawLn)
}

func (s *Server) Serve(ctx context.Context, rawLn net.Listener) error {
	tlsLn := tls.NewListener(rawLn, &tls.Config{
		MinVersion:     tls.VersionTLS12,
		GetCertificate: s.getCertificate,
	})
	s.lnMu.Lock()
	s.ln = tlsLn
	s.lnMu.Unlock()

	s.logger.Info("anytls fallback server listening",
		logging.KeyEvent, "fallback_started",
		"listen", tlsLn.Addr().String(),
	)

	stopCancel := context.AfterFunc(ctx, func() {
		_ = tlsLn.Close()
	})
	defer stopCancel()
	defer func() {
		_ = tlsLn.Close()
		s.lnMu.Lock()
		if s.ln == tlsLn {
			s.ln = nil
		}
		s.lnMu.Unlock()
	}()

	var wg sync.WaitGroup
	defer wg.Wait()

	for {
		conn, err := tlsLn.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				s.logger.Info("anytls fallback server stopped",
					logging.KeyEvent, "fallback_stopped",
				)
				return nil
			}
			s.logger.Warn("accept anytls connection failed",
				logging.KeyEvent, "fallback_accept_error",
				logging.KeyErr, err,
			)
			continue
		}

		wg.Go(func() {
			s.handleConn(ctx, conn)
		})
	}
}

func (s *Server) Addr() net.Addr {
	s.lnMu.Lock()
	defer s.lnMu.Unlock()
	if s.ln == nil {
		return nil
	}
	return s.ln.Addr()
}

func (s *Server) Close() error {
	s.lnMu.Lock()
	ln := s.ln
	s.lnMu.Unlock()
	if ln != nil {
		return ln.Close()
	}
	return nil
}

func (s *Server) handleConn(ctx context.Context, conn net.Conn) {
	defer func() { _ = conn.Close() }()
	stopConn := context.AfterFunc(ctx, func() {
		_ = conn.Close()
	})
	defer stopConn()

	if tlsConn, ok := conn.(*tls.Conn); ok {
		hsCtx, cancel := context.WithTimeout(ctx, s.cfg.DialTimeout)
		err := tlsConn.HandshakeContext(hsCtx)
		cancel()
		if err != nil {
			s.logger.Debug("fallback tls handshake failed",
				logging.KeyEvent, "fallback_tls_handshake_failed",
				"remote", conn.RemoteAddr().String(),
				logging.KeyErr, err,
			)
			return
		}
	}

	s.peerMu.Lock()
	snap := s.peerSnap
	if snap == nil || snap.svc == nil {
		s.peerMu.Unlock()
		return
	}
	ac := &activeConn{
		conn: conn,
		gen:  snap.gen,
	}
	s.activeConns[ac] = struct{}{}
	s.peerMu.Unlock()

	defer func() {
		s.peerMu.Lock()
		delete(s.activeConns, ac)
		s.peerMu.Unlock()
	}()

	sniffConn := &authSniffConn{
		Conn: conn,
		onHash: func(h [32]byte) {
			var shouldClose bool
			s.peerMu.Lock()
			ac.hasHash = true
			ac.hash = h
			if s.peerSnap == nil {
				shouldClose = true
			} else if user, ok := s.peerSnap.users[h]; ok {
				ac.user = user
			} else {
				shouldClose = true
			}
			s.peerMu.Unlock()
			if shouldClose {
				_ = conn.Close()
			}
		},
	}

	connCtx := context.WithValue(ctx, activeConnCtxKey{}, ac)
	source := M.SocksaddrFromNet(conn.RemoteAddr())
	if err := snap.svc.NewConnection(connCtx, sniffConn, source, nil); err != nil && ctx.Err() == nil {
		s.logger.Debug("fallback connection ended with error",
			logging.KeyEvent, "fallback_conn_error",
			"remote", source.String(),
			logging.KeyErr, err,
		)
	}
}

func (s *Server) verifyStreamAuth(ctx context.Context) error {
	ac, hasAC := ctx.Value(activeConnCtxKey{}).(*activeConn)
	userName, hasUser := auth.UserFromContext[string](ctx)

	s.peerMu.RLock()
	defer s.peerMu.RUnlock()

	if s.peerSnap == nil {
		return errors.New("fallback peers not loaded")
	}
	if hasAC && ac != nil {
		if !ac.hasHash {
			return errors.New("unauthenticated fallback session")
		}
		curUser, ok := s.peerSnap.users[ac.hash]
		if !ok || (hasUser && curUser != userName) {
			return errors.New("peer credentials revoked")
		}
		return nil
	}
	if hasUser {
		for _, activeUser := range s.peerSnap.users {
			if activeUser == userName {
				return nil
			}
		}
		return errors.New("peer credentials revoked")
	}
	return nil
}

// NewConnectionEx implements sing/common/network.TCPConnectionHandlerEx for authenticated AnyTLS streams.
func (s *Server) NewConnectionEx(ctx context.Context, conn net.Conn, source M.Socksaddr, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	var closeErr error
	defer func() {
		if onClose != nil {
			onClose(closeErr)
		}
		_ = conn.Close()
	}()

	if err := s.verifyStreamAuth(ctx); err != nil {
		closeErr = err
		_ = N.ReportHandshakeFailure(conn, err)
		return
	}

	dest := destination.Unwrap()
	if dest.Fqdn == uot.MagicAddress || dest.Fqdn == uot.LegacyMagicAddress {
		closeErr = s.handleUoT(ctx, conn, dest.Fqdn == uot.MagicAddress)
		return
	}

	userName, _ := auth.UserFromContext[string](ctx)
	up, err := s.dialTCP(ctx, dest)
	if err != nil {
		closeErr = err
		_ = N.ReportHandshakeFailure(conn, err)
		s.logger.Debug("fallback tcp dial failed",
			logging.KeyEvent, "fallback_dial_failed",
			"user", userName,
			"remote", source.String(),
			"dest", dest.String(),
			logging.KeyErr, err,
		)
		return
	}
	defer func() { _ = up.Close() }()

	if err := N.ReportConnHandshakeSuccess(conn, up); err != nil {
		closeErr = err
		return
	}

	closeErr = bufio.CopyConn(ctx, conn, up)
}

func (s *Server) dialTCP(ctx context.Context, dest M.Socksaddr) (net.Conn, error) {
	dialCtx, cancel := context.WithTimeout(ctx, s.cfg.DialTimeout)
	defer cancel()

	addrs, err := s.resolveAllowedAddrs(dialCtx, dest)
	if err != nil {
		return nil, err
	}
	var (
		d       net.Dialer
		lastErr error
	)
	for _, addr := range addrs {
		target := net.JoinHostPort(addr.String(), strconv.Itoa(int(dest.Port)))
		conn, derr := d.DialContext(dialCtx, "tcp", target)
		if derr == nil {
			return conn, nil
		}
		lastErr = derr
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, errors.New("no dialable address")
}

func (s *Server) resolveAllowedAddrs(ctx context.Context, dest M.Socksaddr) ([]netip.Addr, error) {
	if dest.IsIP() {
		addr := dest.Addr.Unmap()
		if s.isBlockedAddr(addr) {
			return nil, fmt.Errorf("destination %s is blocked", addr)
		}
		return []netip.Addr{addr}, nil
	}
	if dest.Fqdn == "" {
		return nil, errors.New("empty destination")
	}
	resolveCtx, cancel := context.WithTimeout(ctx, s.cfg.DialTimeout)
	defer cancel()

	resolved, err := net.DefaultResolver.LookupNetIP(resolveCtx, "ip", dest.Fqdn)
	if err != nil {
		return nil, fmt.Errorf("resolve %s: %w", dest.Fqdn, err)
	}
	if len(resolved) == 0 {
		return nil, fmt.Errorf("resolve %s: no addresses", dest.Fqdn)
	}
	allowed := make([]netip.Addr, 0, len(resolved))
	for _, raw := range resolved {
		addr := raw.Unmap()
		if s.isBlockedAddr(addr) {
			return nil, fmt.Errorf("destination %s resolved to blocked address %s", dest.Fqdn, addr)
		}
		allowed = append(allowed, addr)
	}
	return allowed, nil
}

func (s *Server) resolveUoTAllowedAddrs(ctx context.Context, dest M.Socksaddr) ([]netip.Addr, error) {
	if dest.IsIP() {
		return s.resolveAllowedAddrs(ctx, dest)
	}
	key := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(dest.Fqdn), "."))
	if key == "" {
		return nil, errors.New("empty destination")
	}

	now := time.Now()
	s.dnsCacheMu.RLock()
	entry, ok := s.dnsCache[key]
	s.dnsCacheMu.RUnlock()
	if ok && now.Before(entry.expiresAt) {
		return entry.addrs, nil
	}

	addrs, err := s.resolveAllowedAddrs(ctx, dest)
	if err != nil {
		return nil, err
	}

	s.dnsCacheMu.Lock()
	if len(s.dnsCache) >= maxUoTDNSCacheEntries {
		for k, v := range s.dnsCache {
			if !now.Before(v.expiresAt) {
				delete(s.dnsCache, k)
			}
		}
		if len(s.dnsCache) >= maxUoTDNSCacheEntries {
			clear(s.dnsCache)
		}
	}
	s.dnsCache[key] = dnsCacheEntry{
		addrs:     addrs,
		expiresAt: now.Add(defaultUoTDNSCacheTTL),
	}
	s.dnsCacheMu.Unlock()
	return addrs, nil
}

func (s *Server) isBlockedAddr(addr netip.Addr) bool {
	if !addr.IsValid() {
		return true
	}
	addr = addr.Unmap()
	if addr.IsLoopback() && !s.cfg.AllowLoopbackForTest {
		return true
	}
	if addr.IsUnspecified() ||
		addr.IsLinkLocalUnicast() ||
		addr.IsLinkLocalMulticast() ||
		addr.IsMulticast() ||
		awsIPv6IMDSPrefix.Contains(addr) {
		return true
	}
	for _, pfx := range s.cfg.BlockedPrefixes {
		if pfx.Contains(addr) {
			return true
		}
	}
	return false
}

func (s *Server) handleUoT(ctx context.Context, conn net.Conn, isV2 bool) error {
	var req uot.Request
	if isV2 {
		parsed, err := uot.ReadRequest(conn)
		if err != nil {
			_ = N.ReportHandshakeFailure(conn, err)
			return fmt.Errorf("read uot v2 request: %w", err)
		}
		req = *parsed
	}

	uotConn := uot.NewConn(conn, req)
	var (
		udpConn *net.UDPConn
		err     error
	)
	if req.IsConnect {
		addrs, rerr := s.resolveUoTAllowedAddrs(ctx, req.Destination.Unwrap())
		if rerr != nil {
			_ = N.ReportHandshakeFailure(conn, rerr)
			return rerr
		}
		for _, addr := range addrs {
			udpConn, err = net.DialUDP("udp", nil, &net.UDPAddr{
				IP:   addr.AsSlice(),
				Port: int(req.Destination.Port),
			})
			if err == nil {
				break
			}
		}
	} else {
		udpConn, err = net.ListenUDP("udp", nil)
	}
	if err != nil {
		_ = N.ReportHandshakeFailure(conn, err)
		return fmt.Errorf("open uot udp socket: %w", err)
	}
	defer func() { _ = udpConn.Close() }()

	if err := N.ReportPacketConnHandshakeSuccess(conn, udpConn); err != nil {
		return err
	}

	stopUDP := context.AfterFunc(ctx, func() {
		_ = udpConn.Close()
		_ = conn.Close()
	})
	defer stopUDP()

	var wg sync.WaitGroup
	wg.Go(func() {
		defer func() {
			_ = conn.Close()
			_ = udpConn.Close()
		}()
		rawBuf := make([]byte, maxUDPPacketSize)
		for {
			_ = udpConn.SetReadDeadline(time.Now().Add(s.cfg.UDPIdleTimeout))
			if req.IsConnect {
				n, rerr := udpConn.Read(rawBuf)
				if rerr != nil {
					return
				}
				if _, werr := uotConn.Write(rawBuf[:n]); werr != nil {
					return
				}
			} else {
				n, from, rerr := udpConn.ReadFromUDP(rawBuf)
				if rerr != nil {
					return
				}
				fromAP := from.AddrPort()
				replyAddr := net.UDPAddrFromAddrPort(netip.AddrPortFrom(fromAP.Addr().Unmap(), fromAP.Port()))
				if _, werr := uotConn.WriteTo(rawBuf[:n], replyAddr); werr != nil {
					return
				}
			}
		}
	})

	if req.IsConnect {
		rawBuf := make([]byte, maxUDPPacketSize)
		for {
			_ = conn.SetReadDeadline(time.Now().Add(s.cfg.UDPIdleTimeout))
			n, rerr := uotConn.Read(rawBuf)
			if rerr != nil {
				_ = udpConn.Close()
				wg.Wait()
				if errors.Is(rerr, io.EOF) {
					return nil
				}
				return rerr
			}
			if _, werr := udpConn.Write(rawBuf[:n]); werr != nil {
				_ = udpConn.Close()
				wg.Wait()
				return werr
			}
		}
	}

	pktBuf := buf.NewSize(maxUDPPacketSize)
	defer pktBuf.Release()
	for {
		_ = conn.SetReadDeadline(time.Now().Add(s.cfg.UDPIdleTimeout))
		pktBuf.Reset()
		dest, rerr := uotConn.ReadPacket(pktBuf)
		if rerr != nil {
			_ = udpConn.Close()
			wg.Wait()
			if errors.Is(rerr, io.EOF) {
				return nil
			}
			return rerr
		}
		dest = dest.Unwrap()
		addrs, aerr := s.resolveUoTAllowedAddrs(ctx, dest)
		if aerr != nil {
			s.logger.Debug("fallback uot packet destination rejected",
				logging.KeyEvent, "fallback_uot_packet_dropped",
				"dest", dest.String(),
				logging.KeyErr, aerr,
			)
			continue
		}
		var writeErr error
		for _, addr := range addrs {
			target := &net.UDPAddr{IP: addr.AsSlice(), Port: int(dest.Port)}
			_, writeErr = udpConn.WriteToUDP(pktBuf.Bytes(), target)
			if writeErr == nil {
				break
			}
			if ctx.Err() != nil || errors.Is(writeErr, net.ErrClosed) {
				_ = udpConn.Close()
				wg.Wait()
				return writeErr
			}
		}
		if writeErr != nil {
			s.logger.Debug("fallback uot packet write failed",
				logging.KeyEvent, "fallback_uot_packet_write_failed",
				"dest", dest.String(),
				logging.KeyErr, writeErr,
			)
			continue
		}
	}
}

type slogBridge struct {
	logger *slog.Logger
}

func (b slogBridge) Trace(args ...any)                        { b.logger.Debug(fmt.Sprint(args...)) }
func (b slogBridge) Debug(args ...any)                        { b.logger.Debug(fmt.Sprint(args...)) }
func (b slogBridge) Info(args ...any)                         { b.logger.Info(fmt.Sprint(args...)) }
func (b slogBridge) Warn(args ...any)                         { b.logger.Warn(fmt.Sprint(args...)) }
func (b slogBridge) Error(args ...any)                        { b.logger.Error(fmt.Sprint(args...)) }
func (b slogBridge) Fatal(args ...any)                        { b.logger.Error(fmt.Sprint(args...)) }
func (b slogBridge) Panic(args ...any)                        { b.logger.Error(fmt.Sprint(args...)) }
func (b slogBridge) TraceContext(_ context.Context, a ...any) { b.Trace(a...) }
func (b slogBridge) DebugContext(_ context.Context, a ...any) { b.Debug(a...) }
func (b slogBridge) InfoContext(_ context.Context, a ...any)  { b.Info(a...) }
func (b slogBridge) WarnContext(_ context.Context, a ...any)  { b.Warn(a...) }
func (b slogBridge) ErrorContext(_ context.Context, a ...any) { b.Error(a...) }
func (b slogBridge) FatalContext(_ context.Context, a ...any) { b.Fatal(a...) }
func (b slogBridge) PanicContext(_ context.Context, a ...any) { b.Panic(a...) }
