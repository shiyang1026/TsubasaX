package tsubasa

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/AFK-in-RL/tsubasa/crypto"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	"github.com/sagernet/sing/common/json/badoption"
)

const (
	Type          = "tsubasa"
	TelemetryPath = "/oro/tsubasa/telemetry"

	defaultMTU             = 1452
	defaultTunMTU          = 1380
	defaultTunAddr         = "10.9.0.2"
	defaultDNSResolver     = "1.1.1.1"
	defaultFECMaxGen       = 16
	defaultFECResidual     = 0.001
	defaultKeepalive       = 15 * time.Second
	defaultFailover        = 5 * time.Second
	defaultFallbackTimeout = 8 * time.Second
	defaultIdleTimeout     = 2 * time.Minute
	defaultPaths           = 1
	maxPSKCacheEntries     = 64

	TransportUDP         = "udp"
	TransportTCP         = "tcp"
	TransportAuto        = "auto"
	TransportFakeTCP     = "faketcp"
	TransportFakeTCPAuto = "faketcp-auto"
)

type Options struct {
	Server            string             `json:"server,omitempty"`
	ServerPort        uint16             `json:"server_port,omitempty"`
	Servers           []string           `json:"servers,omitempty"`
	Password          string             `json:"password,omitempty"`
	PSK               string             `json:"psk,omitempty"`
	ViaPassword       string             `json:"via_password,omitempty"`
	ViaPSK            string             `json:"via_psk,omitempty"`
	Transport         string             `json:"transport,omitempty"`
	TCPServer         string             `json:"tcp_server,omitempty"`
	SNI               string             `json:"sni,omitempty"`
	TLSInsecure       bool               `json:"tls_insecure,omitempty"`
	FallbackTimeout   badoption.Duration `json:"fallback_timeout,omitempty"`
	Obfs              *bool              `json:"obfs,omitempty"`
	ObfsPrefix        string             `json:"obfs_prefix,omitempty"`
	Look              string             `json:"look,omitempty"`
	FEC               *bool              `json:"fec,omitempty"`
	FECMaxGen         int                `json:"fec_max_gen,omitempty"`
	FECMinRedundancy  int                `json:"fec_min_redundancy,omitempty"`
	FECMaxRedundancy  int                `json:"fec_max_redundancy,omitempty"`
	FECResidualTarget float64            `json:"fec_residual_target,omitempty"`
	FECFlushInterval  badoption.Duration `json:"fec_flush_interval,omitempty"`
	FECAdaptInterval  badoption.Duration `json:"fec_adapt_interval,omitempty"`
	HARQ              *bool              `json:"harq,omitempty"`
	Calibrate         *bool              `json:"calibrate,omitempty"`
	PMTU              *bool              `json:"pmtu,omitempty"`
	Window            string             `json:"window,omitempty"`
	Policy            string             `json:"policy,omitempty"`
	MTU               int                `json:"mtu,omitempty"`
	Paths             int                `json:"paths,omitempty"`
	Hop               badoption.Duration `json:"hop,omitempty"`
	Reorder           *bool              `json:"reorder,omitempty"`
	ReorderHold       badoption.Duration `json:"reorder_hold,omitempty"`
	CC                bool               `json:"cc,omitempty"`
	CCCompete         bool               `json:"cc_compete,omitempty"`
	Measure           *bool              `json:"measure,omitempty"`
	Keepalive         badoption.Duration `json:"keepalive,omitempty"`
	Failover          badoption.Duration `json:"failover,omitempty"`
	StreamsTCP        *bool              `json:"streams_tcp,omitempty"`
	UDPOverStream     bool               `json:"udp_over_stream,omitempty"`
	TunAddr           string             `json:"tun_addr,omitempty"`
	TunAddr6          string             `json:"tun_addr6,omitempty"`
	TunMTU            int                `json:"tun_mtu,omitempty"`
	DNSResolver       string             `json:"dns_resolver,omitempty"`
	IdleTimeout       badoption.Duration `json:"idle_timeout,omitempty"`
	DisableIdleQuiesc bool               `json:"disable_idle_quiesce,omitempty"`
	EagerStart        bool               `json:"eager_start,omitempty"`
	StreamWindow      uint64             `json:"stream_window,omitempty"`
	ConnWindow        uint64             `json:"conn_window,omitempty"`
	StreamSendBuffer  int                `json:"stream_send_buffer,omitempty"`
}

type resolvedConfig struct {
	servers            []string
	tcpServer          string
	transport          string
	password           string
	rawPSK             []byte
	viaPassword        string
	rawViaPSK          []byte
	sni                string
	tlsInsecure        bool
	fallbackTimeout    time.Duration
	obfs               bool
	obfsPrefix         string
	look               string
	fec                relay.FECConfig
	calibrate          bool
	pmtu               bool
	window             sizing.Window
	policy             sizing.Policy
	mtu                int
	paths              int
	hop                time.Duration
	reorder            bool
	reorderHold        time.Duration
	cc                 bool
	ccCompete          bool
	measure            bool
	keepalive          time.Duration
	failover           time.Duration
	streamsTCP         bool
	udpOverStream      bool
	tunAddr            netip.Addr
	tunAddr6           netip.Addr
	tunMTU             int
	dnsResolver        netip.Addr
	idleTimeout        time.Duration
	disableIdleQuiesce bool
	eagerStart         bool
	streamWindow       uint64
	connWindow         uint64
	streamSendBuffer   int
}

func boolOrTrue(v *bool) bool {
	if v == nil {
		return true
	}
	return *v
}

func durationOrDefault(v badoption.Duration, def time.Duration) time.Duration {
	if v == 0 {
		return def
	}
	return time.Duration(v)
}

func parseHostPortStrict(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("server address must not be empty")
	}
	host, portStr, err := net.SplitHostPort(trimmed)
	if err != nil || strings.TrimSpace(host) == "" {
		return "", fmt.Errorf("invalid server address %q: must be host:port", raw)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port <= 0 || port > 0xFFFF {
		return "", fmt.Errorf("invalid server port %q in %q", portStr, raw)
	}
	return net.JoinHostPort(host, strconv.Itoa(port)), nil
}

func decodePSKString(raw string) ([]byte, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}
	if len(trimmed) == crypto.PSKSize*2 {
		if b, err := hex.DecodeString(trimmed); err == nil && len(b) == crypto.PSKSize {
			return b, nil
		}
	}
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		if b, err := enc.DecodeString(trimmed); err == nil && len(b) == crypto.PSKSize {
			return b, nil
		}
	}
	return nil, fmt.Errorf("psk must decode to %d bytes (hex or base64)", crypto.PSKSize)
}

func resolveOptions(opts Options) (resolvedConfig, error) {
	var rc resolvedConfig

	if opts.Server != "" {
		addr := strings.TrimSpace(opts.Server)
		if opts.ServerPort > 0 {
			if _, _, splitErr := net.SplitHostPort(addr); splitErr == nil {
				return rc, errors.New("specify either server as host:port or server with server_port, not both")
			}
			addr = net.JoinHostPort(addr, strconv.Itoa(int(opts.ServerPort)))
		}
		normalized, err := parseHostPortStrict(addr)
		if err != nil {
			return rc, err
		}
		rc.servers = append(rc.servers, normalized)
	}
	for _, extra := range opts.Servers {
		normalized, err := parseHostPortStrict(extra)
		if err != nil {
			return rc, err
		}
		rc.servers = append(rc.servers, normalized)
	}
	if len(rc.servers) == 0 {
		return rc, errors.New("at least one server address is required")
	}

	if opts.TCPServer != "" {
		normalized, err := parseHostPortStrict(opts.TCPServer)
		if err != nil {
			return rc, fmt.Errorf("tcp_server: %w", err)
		}
		rc.tcpServer = normalized
	} else {
		rc.tcpServer = rc.servers[0]
	}

	if opts.PSK != "" {
		decoded, err := decodePSKString(opts.PSK)
		if err != nil {
			return rc, err
		}
		rc.rawPSK = decoded
	}
	rc.password = opts.Password
	if len(rc.rawPSK) == 0 && rc.password == "" {
		return rc, errors.New("password or psk is required")
	}

	if opts.ViaPSK != "" {
		decoded, err := decodePSKString(opts.ViaPSK)
		if err != nil {
			return rc, fmt.Errorf("via_psk: %w", err)
		}
		rc.rawViaPSK = decoded
	}
	rc.viaPassword = opts.ViaPassword

	rc.transport = strings.ToLower(strings.TrimSpace(opts.Transport))
	if rc.transport == "" {
		rc.transport = TransportUDP
	}
	switch rc.transport {
	case TransportUDP, TransportTCP, TransportAuto, TransportFakeTCP, TransportFakeTCPAuto:
	default:
		return rc, fmt.Errorf("invalid transport %q", opts.Transport)
	}
	if (rc.viaPassword != "" || len(rc.rawViaPSK) > 0) && (rc.transport == TransportTCP || rc.transport == TransportAuto) {
		return rc, fmt.Errorf("via relay chain requires datagram transport, not %q", rc.transport)
	}

	rc.obfsPrefix = strings.ToLower(strings.TrimSpace(opts.ObfsPrefix))
	switch rc.obfsPrefix {
	case "", "none", "tls":
	default:
		return rc, fmt.Errorf("invalid obfs_prefix %q", opts.ObfsPrefix)
	}
	if opts.Obfs != nil {
		rc.obfs = *opts.Obfs
	} else {
		rc.obfs = rc.obfsPrefix == "tls"
	}

	rc.look = strings.ToLower(strings.TrimSpace(opts.Look))
	rc.sni = strings.TrimSpace(opts.SNI)
	rc.tlsInsecure = opts.TLSInsecure
	switch rc.look {
	case "":
	case "quic":
		if rc.sni == "" {
			return rc, errors.New("look=quic requires sni")
		}
		if rc.obfs {
			return rc, errors.New("look=quic cannot be combined with obfs")
		}
		if rc.transport != TransportUDP && rc.transport != TransportAuto && rc.transport != TransportFakeTCPAuto {
			return rc, fmt.Errorf("look=quic is incompatible with transport %q", rc.transport)
		}
	case "tls":
		if rc.sni == "" {
			return rc, errors.New("look=tls requires sni")
		}
		if rc.obfs {
			return rc, errors.New("look=tls cannot be combined with obfs")
		}
		if rc.transport != TransportTCP && rc.transport != TransportFakeTCP {
			return rc, fmt.Errorf("look=tls is incompatible with transport %q", rc.transport)
		}
	default:
		return rc, fmt.Errorf("invalid look %q", opts.Look)
	}

	winSpec := strings.TrimSpace(opts.Window)
	if winSpec == "" {
		winSpec = "auto"
	}
	win, err := relay.ParseWindowIPTotal(winSpec)
	if err != nil {
		return rc, fmt.Errorf("window: %w", err)
	}
	rc.window = win

	polSpec := strings.TrimSpace(opts.Policy)
	if polSpec == "" {
		polSpec = "auto"
	}
	pol, err := relay.ParsePolicy(polSpec)
	if err != nil {
		return rc, fmt.Errorf("policy: %w", err)
	}
	rc.policy = pol

	if opts.MTU < 0 {
		return rc, fmt.Errorf("mtu %d must not be negative", opts.MTU)
	}
	rc.mtu = opts.MTU
	if rc.mtu == 0 {
		rc.mtu = defaultMTU
	}

	if opts.Paths < 0 || opts.Paths > crypto.MaxPaths {
		return rc, fmt.Errorf("paths %d out of range 1..%d", opts.Paths, crypto.MaxPaths)
	}
	rc.paths = opts.Paths
	if rc.paths == 0 {
		rc.paths = defaultPaths
	}

	if opts.Hop < 0 || opts.FallbackTimeout < 0 || opts.Keepalive < 0 || opts.Failover < 0 ||
		opts.ReorderHold < 0 || opts.IdleTimeout < 0 || opts.FECFlushInterval < 0 || opts.FECAdaptInterval < 0 {
		return rc, errors.New("durations must not be negative")
	}
	rc.hop = time.Duration(opts.Hop)
	rc.fallbackTimeout = durationOrDefault(opts.FallbackTimeout, defaultFallbackTimeout)
	rc.keepalive = durationOrDefault(opts.Keepalive, defaultKeepalive)
	rc.failover = durationOrDefault(opts.Failover, defaultFailover)
	rc.reorder = boolOrTrue(opts.Reorder)
	rc.reorderHold = time.Duration(opts.ReorderHold)

	if opts.FECMaxGen < 0 || opts.FECMinRedundancy < 0 || opts.FECMaxRedundancy < 0 {
		return rc, errors.New("fec parameters must not be negative")
	}
	if math.IsNaN(opts.FECResidualTarget) || opts.FECResidualTarget < 0 || opts.FECResidualTarget >= 1 {
		return rc, fmt.Errorf("fec_residual_target %v out of range [0, 1)", opts.FECResidualTarget)
	}

	fecEnabled := boolOrTrue(opts.FEC)
	fecMaxGen := opts.FECMaxGen
	if fecMaxGen == 0 {
		fecMaxGen = defaultFECMaxGen
	}
	fecResidual := opts.FECResidualTarget
	if fecResidual == 0 {
		fecResidual = defaultFECResidual
	}
	rc.fec = relay.FECConfig{
		Enabled:        fecEnabled,
		MaxGen:         fecMaxGen,
		MinRedundancy:  opts.FECMinRedundancy,
		MaxRedundancy:  opts.FECMaxRedundancy,
		FlushInterval:  time.Duration(opts.FECFlushInterval),
		AdaptInterval:  time.Duration(opts.FECAdaptInterval),
		ResidualTarget: fecResidual,
		HARQ:           boolOrTrue(opts.HARQ),
	}

	rc.calibrate = boolOrTrue(opts.Calibrate)
	rc.pmtu = boolOrTrue(opts.PMTU)
	rc.cc = opts.CC
	rc.ccCompete = opts.CCCompete
	rc.measure = boolOrTrue(opts.Measure)
	rc.streamsTCP = boolOrTrue(opts.StreamsTCP)
	rc.udpOverStream = opts.UDPOverStream

	tunAddrRaw := strings.TrimSpace(opts.TunAddr)
	if tunAddrRaw == "" {
		tunAddrRaw = defaultTunAddr
	}
	tunAddr, err := parseIPOrPrefixAddr(tunAddrRaw)
	if err != nil || !tunAddr.Is4() || tunAddr.IsUnspecified() || tunAddr.IsMulticast() {
		return rc, fmt.Errorf("invalid tun_addr %q: must be a usable IPv4 address", tunAddrRaw)
	}
	rc.tunAddr = tunAddr

	if raw6 := strings.TrimSpace(opts.TunAddr6); raw6 != "" {
		addr6, parseErr := parseIPOrPrefixAddr(raw6)
		if parseErr != nil || !addr6.Is6() || addr6.IsUnspecified() || addr6.IsMulticast() {
			return rc, fmt.Errorf("invalid tun_addr6 %q: must be a usable IPv6 address", raw6)
		}
		rc.tunAddr6 = addr6
	}

	if opts.TunMTU < 0 {
		return rc, fmt.Errorf("tun_mtu %d must not be negative", opts.TunMTU)
	}
	rc.tunMTU = opts.TunMTU
	if rc.tunMTU == 0 {
		if rc.hasVia() {
			_, rc.tunMTU = relay.CarriedSizes(rc.mtu)
		} else {
			rc.tunMTU = defaultTunMTU
		}
	}
	if rc.tunMTU < 576 || rc.tunMTU > 65535 {
		return rc, fmt.Errorf("tun_mtu %d out of range 576..65535", rc.tunMTU)
	}

	dnsRaw := strings.TrimSpace(opts.DNSResolver)
	if dnsRaw == "" {
		dnsRaw = defaultDNSResolver
	}
	dnsAddr, err := netip.ParseAddr(dnsRaw)
	if err != nil || !dnsAddr.Is4() {
		return rc, fmt.Errorf("invalid dns_resolver %q: must be an IPv4 address", dnsRaw)
	}
	rc.dnsResolver = dnsAddr

	rc.disableIdleQuiesce = opts.DisableIdleQuiesc
	rc.idleTimeout = durationOrDefault(opts.IdleTimeout, defaultIdleTimeout)
	rc.eagerStart = opts.EagerStart

	if opts.StreamSendBuffer < 0 {
		return rc, fmt.Errorf("stream_send_buffer %d must not be negative", opts.StreamSendBuffer)
	}
	rc.streamWindow = opts.StreamWindow
	if rc.streamWindow == 0 {
		rc.streamWindow = defaultStreamWindow
	}
	rc.connWindow = opts.ConnWindow
	if rc.connWindow == 0 {
		rc.connWindow = defaultConnWindow
	}
	rc.streamSendBuffer = opts.StreamSendBuffer
	if rc.streamSendBuffer == 0 {
		rc.streamSendBuffer = defaultStreamSendBuffer
	}

	// Validate effective wire sizing/FEC/transport budget against upstream relay.Config without running Argon2id.
	dummyPSK := make([]byte, crypto.PSKSize)
	switch rc.transport {
	case TransportTCP:
		if err := rc.buildStreamRelayConfig(dummyPSK, nil).Validate(); err != nil {
			return rc, err
		}
	case TransportAuto:
		if err := rc.buildRelayConfig(dummyPSK, rc.relayTransport(), nil).Validate(); err != nil {
			return rc, err
		}
		if err := rc.buildStreamRelayConfig(dummyPSK, nil).Validate(); err != nil {
			return rc, err
		}
	default:
		if err := rc.buildRelayConfig(dummyPSK, rc.relayTransport(), nil).Validate(); err != nil {
			return rc, err
		}
	}
	return rc, nil
}

func parseIPOrPrefixAddr(raw string) (netip.Addr, error) {
	if prefix, err := netip.ParsePrefix(raw); err == nil {
		return prefix.Addr().Unmap(), nil
	}
	addr, err := netip.ParseAddr(raw)
	if err != nil {
		return netip.Addr{}, err
	}
	return addr.Unmap(), nil
}

func (rc resolvedConfig) hasVia() bool {
	return rc.viaPassword != "" || len(rc.rawViaPSK) > 0
}

func (rc resolvedConfig) relayTransport() string {
	switch rc.transport {
	case TransportFakeTCP:
		return "faketcp"
	case TransportFakeTCPAuto:
		return "auto"
	default:
		return "udp"
	}
}

func (rc resolvedConfig) buildRelayConfig(psk []byte, transport string, control func(network, address string, c syscallRawConn) error) relay.Config {
	cfg := relay.Config{
		PSK:              psk,
		Win:              rc.window,
		MaxWire:          rc.mtu,
		Policy:           rc.policy,
		Calibrate:        rc.calibrate,
		FEC:              rc.fec,
		Measure:          rc.measure || rc.cc || rc.paths > 1,
		CC:               rc.cc,
		CCCompete:        rc.ccCompete,
		Failover:         rc.failover,
		Obfs:             rc.obfs,
		ObfsPrefix:       rc.obfsPrefix,
		Look:             rc.look,
		LookName:         "",
		Transport:        transport,
		Control:          control,
		Reorder:          rc.reorder,
		ReorderHold:      rc.reorderHold,
		Paths:            rc.paths,
		Hop:              rc.hop,
		StreamWindow:     rc.streamWindow,
		ConnWindow:       rc.connWindow,
		StreamSendBuffer: rc.streamSendBuffer,
	}
	cfg.Calib.DiscoverMTU = rc.pmtu
	if rc.look != "" {
		cfg.LookName = rc.sni
		cfg.Obfs = false
	}
	return cfg
}

func (rc resolvedConfig) buildStreamRelayConfig(psk []byte, control func(network, address string, c syscallRawConn) error) relay.Config {
	cfg := relay.Config{
		PSK:              psk,
		MaxWire:          rc.mtu,
		Policy:           rc.policy,
		Obfs:             false,
		Transport:        "udp",
		Control:          control,
		Look:             "",
		LookName:         "",
		Failover:         rc.failover,
		StreamWindow:     rc.streamWindow,
		ConnWindow:       rc.connWindow,
		StreamSendBuffer: rc.streamSendBuffer,
	}
	if rc.look == "tls" {
		cfg.Look = "tls"
		cfg.LookName = rc.sni
	}
	return cfg
}

// pskCache serializes Argon2id key derivation (64 MiB working set) so concurrent
// outbounds never spike heap memory simultaneously on constrained platforms.
// Keys are indexed by SHA-256 digest rather than plaintext passwords and bounded.
var pskCache = struct {
	mu   sync.Mutex
	keys map[[sha256.Size]byte][]byte
}{
	keys: make(map[[sha256.Size]byte][]byte),
}

func deriveOrUsePSK(rawPSK []byte, password string) []byte {
	if len(rawPSK) == crypto.PSKSize {
		return bytes.Clone(rawPSK)
	}
	digest := sha256.Sum256([]byte(password))
	pskCache.mu.Lock()
	defer pskCache.mu.Unlock()
	if cached, ok := pskCache.keys[digest]; ok {
		return bytes.Clone(cached)
	}
	derived := crypto.DerivePSK(password)
	if len(pskCache.keys) >= maxPSKCacheEntries {
		clear(pskCache.keys)
	}
	pskCache.keys[digest] = bytes.Clone(derived)
	return derived
}
