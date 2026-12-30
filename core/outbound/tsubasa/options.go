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
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/AFK-in-RL/tsubasa/crypto"
	tsubasamemory "github.com/AFK-in-RL/tsubasa/memory"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing/common/json/badoption"
)

const (
	Type          = "tsubasa"
	TelemetryPath = "/tsubasax/tsubasa/telemetry"

	defaultMTU             = 1452
	defaultTunMTU          = 1380
	defaultTunAddr         = "10.9.0.2"
	defaultDNSResolver     = "1.1.1.1"
	defaultFECMaxGen       = 16
	defaultFECResidual     = 0.001
	defaultKeepalive       = 15 * time.Second
	defaultReportInterval  = 2 * time.Minute
	defaultFallbackTimeout = 8 * time.Second
	// Upstream v313.05 negotiates crypto.CapWaits (24h keptFor) so desktop sessions
	// survive idle periods and OS sleep without cold re-handshakes, while unselected
	// outbounds still quiesce immediately via SetKeepIdleConnections(false).
	defaultIdleTimeout  = 24 * time.Hour
	defaultPaths        = 1
	defaultDesktopPaths = 4
	maxPSKCacheEntries  = 64

	TransportUDP         = "udp"
	TransportTCP         = "tcp"
	TransportAuto        = "auto"
	TransportFakeTCP     = "faketcp"
	TransportFakeTCPAuto = "faketcp-auto"

	// Upstream bounds receive store at recvCap = 2*ConnWindow + 4 MiB plus inbound queue
	// c.in capped at 1*ConnWindow. With iOS using the XNU system TCP stack, 3 MiB ConnWindow
	// (13 MiB total receive cap) and 1.5 MiB StreamWindow keep 230-goroutine bursts 3-5 MiB
	// below sing-box oom-killer (42 MiB) while sustaining ~115-125 Mbps at 180 ms RTT (and
	// 400+ Mbps on regional links); explicit overrides cap at 4 MiB / 2 MiB.
	// Keeping lowMemMaxPaths=1 bounds initial path fan-out.
	lowMemDefaultStreamWindow     uint64        = 1536 << 10
	lowMemMaxStreamWindow         uint64        = 2 << 20
	lowMemDefaultConnWindow       uint64        = 3 << 20
	lowMemMaxConnWindow           uint64        = 4 << 20
	lowMemDefaultStreamSendBuffer int           = 64 << 10
	lowMemMaxStreamSendBuffer     int           = 128 << 10
	lowMemMaxPaths                int           = 1
	lowMemMaxAlso                 int           = 0
	lowMemDefaultFECMaxGen        int           = 8
	lowMemMaxFECMaxGen            int           = 16
	lowMemReorderDepth            int           = 64
	lowMemDefaultIdleTimeout      time.Duration = 15 * time.Second
	lowMemMaxIdleTimeout          time.Duration = 60 * time.Second
	lowMemDefaultKeepalive        time.Duration = 25 * time.Second
	lowMemMinKeepalive            time.Duration = 25 * time.Second
	lowMemMinAutotune             time.Duration = 5 * time.Minute
)

var (
	ErrPlaintextPasswordDisallowed = errors.New("plaintext password/via_password is not allowed in low-memory mode; pre-derive a 32-byte psk/via_psk in the host app")

	// lowMemoryTestOverride supports tri-state test overrides: 0=auto, 1=force on, -1=force off.
	lowMemoryTestOverride atomic.Int32
	derivePSKMu           sync.Mutex
)

func isLowMemoryMode() bool {
	switch lowMemoryTestOverride.Load() {
	case 1:
		return true
	case -1:
		return false
	default:
		return lowMemoryBuild || C.IsIos
	}
}

type clampWarning struct {
	Field     string
	Requested any
	Applied   any
	Reason    string
}

func DerivePSKHex(password string) (string, error) {
	if password == "" {
		return "", errors.New("password must not be empty")
	}
	// Serialize 64 MiB Argon2id derivations so concurrent host-app imports never multiply peak RAM.
	derivePSKMu.Lock()
	psk := crypto.DerivePSK(password)
	derivePSKMu.Unlock()
	return hex.EncodeToString(psk), nil
}

type Options struct {
	Server            string              `json:"server,omitempty"`
	ServerPort        uint16              `json:"server_port,omitempty"`
	Servers           []string            `json:"servers,omitempty"`
	Also              []string            `json:"also,omitempty"`
	Password          string              `json:"password,omitempty"`
	PSK               string              `json:"psk,omitempty"`
	ViaPassword       string              `json:"via_password,omitempty"`
	ViaPSK            string              `json:"via_psk,omitempty"`
	Transport         string              `json:"transport,omitempty"`
	TCPServer         string              `json:"tcp_server,omitempty"`
	SNI               string              `json:"sni,omitempty"`
	TLSInsecure       bool                `json:"tls_insecure,omitempty"`
	TLSPin            string              `json:"tls_pin,omitempty"`
	FallbackTimeout   badoption.Duration  `json:"fallback_timeout,omitempty"`
	Obfs              *bool               `json:"obfs,omitempty"`
	ObfsPrefix        string              `json:"obfs_prefix,omitempty"`
	Autotune          badoption.Duration  `json:"autotune,omitempty"`
	Look              string              `json:"look,omitempty"`
	Hello             string              `json:"hello,omitempty"`
	NoTailRepair      *bool               `json:"no_tail_repair,omitempty"`
	FEC               *bool               `json:"fec,omitempty"`
	FECMaxGen         int                 `json:"fec_max_gen,omitempty"`
	FECMinRedundancy  int                 `json:"fec_min_redundancy,omitempty"`
	FECMaxRedundancy  int                 `json:"fec_max_redundancy,omitempty"`
	FECResidualTarget float64             `json:"fec_residual_target,omitempty"`
	FECFlushInterval  badoption.Duration  `json:"fec_flush_interval,omitempty"`
	FECAdaptInterval  badoption.Duration  `json:"fec_adapt_interval,omitempty"`
	HARQ              *bool               `json:"harq,omitempty"`
	Calibrate         *bool               `json:"calibrate,omitempty"`
	PMTU              *bool               `json:"pmtu,omitempty"`
	Window            string              `json:"window,omitempty"`
	Policy            string              `json:"policy,omitempty"`
	MTU               int                 `json:"mtu,omitempty"`
	Paths             int                 `json:"paths,omitempty"`
	Hop               badoption.Duration  `json:"hop,omitempty"`
	Rests             *bool               `json:"rests,omitempty"`
	Reorder           *bool               `json:"reorder,omitempty"`
	ReorderHold       badoption.Duration  `json:"reorder_hold,omitempty"`
	CC                bool                `json:"cc,omitempty"`
	Measure           *bool               `json:"measure,omitempty"`
	Keepalive         badoption.Duration  `json:"keepalive,omitempty"`
	MaxRate           string              `json:"max_rate,omitempty"`
	StreamsTCP        *bool               `json:"streams_tcp,omitempty"`
	UDPOverStream     *bool               `json:"udp_over_stream,omitempty"`
	HTTP3Downgrade    *bool               `json:"http3_downgrade,omitempty"`
	IP                string              `json:"ip,omitempty"`
	TunAddr           string              `json:"tun_addr,omitempty"`
	TunAddr6          string              `json:"tun_addr6,omitempty"`
	TunMTU            int                 `json:"tun_mtu,omitempty"`
	DNSResolver       string              `json:"dns_resolver,omitempty"`
	IdleTimeout       badoption.Duration  `json:"idle_timeout,omitempty"`
	ReportInterval    *badoption.Duration `json:"report_interval,omitempty"`
	DisableIdleQuiesc bool                `json:"disable_idle_quiesce,omitempty"`
	EagerStart        bool                `json:"eager_start,omitempty"`
	RenewFlows        *bool               `json:"renew_flows,omitempty"`
	StreamWindow      uint64              `json:"stream_window,omitempty"`
	ConnWindow        uint64              `json:"conn_window,omitempty"`
	StreamSendBuffer  int                 `json:"stream_send_buffer,omitempty"`
}

type resolvedConfig struct {
	servers            []string
	also               []netip.AddrPort
	tcpServer          string
	transport          string
	password           string
	rawPSK             []byte
	viaPassword        string
	rawViaPSK          []byte
	sni                string
	tlsInsecure        bool
	tlsPin             []byte
	fallbackTimeout    time.Duration
	obfs               bool
	obfsPrefix         string
	autotune           time.Duration
	look               string
	hello              string
	noTailRepair       bool
	fec                relay.FECConfig
	calibrate          bool
	pmtu               bool
	window             sizing.Window
	policy             sizing.Policy
	mtu                int
	paths              int
	hop                time.Duration
	rests              bool
	reorder            bool
	reorderDepth       int
	reorderHold        time.Duration
	cc                 bool
	measure            bool
	keepalive          time.Duration
	maxRate            int64
	streamsTCP         bool
	udpOverStream      bool
	http3Downgrade     bool
	ip                 string
	tunAddr            netip.Addr
	tunAddr6           netip.Addr
	tunMTU             int
	dnsResolver        netip.Addr
	idleTimeout        time.Duration
	reportInterval     time.Duration
	disableIdleQuiesce bool
	eagerStart         bool
	renewFlows         bool
	lowMemory          bool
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

func parseAlsoEntry(raw string) (netip.AddrPort, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return netip.AddrPort{}, "", errors.New("also entry must not be empty")
	}
	if addr, err := netip.ParseAddr(trimmed); err == nil {
		if addr.Zone() != "" {
			return netip.AddrPort{}, "", fmt.Errorf("invalid also address %q: IPv6 zone is not allowed", raw)
		}
		addr = addr.Unmap()
		return netip.AddrPortFrom(addr, 0), addr.String(), nil
	}
	if ap, err := netip.ParseAddrPort(trimmed); err == nil && ap.Port() != 0 {
		if ap.Addr().Zone() != "" {
			return netip.AddrPort{}, "", fmt.Errorf("invalid also address %q: IPv6 zone is not allowed", raw)
		}
		ap = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
		return ap, ap.String(), nil
	}
	return netip.AddrPort{}, "", fmt.Errorf("invalid also entry %q: want IP or IP:port", raw)
}

func parseAlsoString(raw string) ([]netip.AddrPort, []string, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil, "", nil
	}
	parts := strings.Split(trimmed, ",")
	ways := make([]netip.AddrPort, 0, len(parts))
	canonical := make([]string, 0, len(parts))
	for _, part := range parts {
		ap, text, err := parseAlsoEntry(part)
		if err != nil {
			return nil, nil, "", err
		}
		ways = append(ways, ap)
		canonical = append(canonical, text)
	}
	return ways, canonical, strings.Join(canonical, ","), nil
}

func ParseTLSPin(raw string) ([]byte, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, "", nil
	}
	lower := strings.ToLower(trimmed)
	if after, ok := strings.CutPrefix(lower, "sha256:"); ok {
		lower = after
	} else if after, ok := strings.CutPrefix(lower, "sha-256:"); ok {
		lower = after
	}
	compact := strings.ReplaceAll(lower, ":", "")
	if len(compact) != sha256.Size*2 {
		return nil, "", fmt.Errorf("tls_pin must be a 64-character SHA-256 hex digest")
	}
	digest, err := hex.DecodeString(compact)
	if err != nil || len(digest) != sha256.Size {
		return nil, "", fmt.Errorf("tls_pin must be a valid SHA-256 hex digest")
	}
	return digest, compact, nil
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

func resolveOptions(opts Options) (resolvedConfig, []clampWarning, error) {
	var rc resolvedConfig
	var warnings []clampWarning
	lowMem := isLowMemoryMode()
	rc.lowMemory = lowMem

	if opts.Server != "" {
		addr := strings.TrimSpace(opts.Server)
		if opts.ServerPort > 0 {
			if _, _, splitErr := net.SplitHostPort(addr); splitErr == nil {
				return rc, nil, errors.New("specify either server as host:port or server with server_port, not both")
			}
			addr = net.JoinHostPort(addr, strconv.Itoa(int(opts.ServerPort)))
		}
		normalized, err := parseHostPortStrict(addr)
		if err != nil {
			return rc, nil, err
		}
		rc.servers = append(rc.servers, normalized)
	}
	for _, extra := range opts.Servers {
		normalized, err := parseHostPortStrict(extra)
		if err != nil {
			return rc, nil, err
		}
		rc.servers = append(rc.servers, normalized)
	}
	if len(rc.servers) == 0 {
		return rc, nil, errors.New("at least one server address is required")
	}

	if opts.TCPServer != "" {
		normalized, err := parseHostPortStrict(opts.TCPServer)
		if err != nil {
			return rc, nil, fmt.Errorf("tcp_server: %w", err)
		}
		rc.tcpServer = normalized
	} else {
		rc.tcpServer = rc.servers[0]
	}

	if lowMem && (opts.Password != "" || opts.ViaPassword != "") {
		return rc, nil, ErrPlaintextPasswordDisallowed
	}

	if opts.PSK != "" {
		decoded, err := decodePSKString(opts.PSK)
		if err != nil {
			return rc, nil, err
		}
		rc.rawPSK = decoded
	}
	rc.password = opts.Password
	if len(rc.rawPSK) == 0 && rc.password == "" {
		if lowMem {
			return rc, nil, errors.New("psk is required in low-memory mode")
		}
		return rc, nil, errors.New("password or psk is required")
	}

	if opts.ViaPSK != "" {
		decoded, err := decodePSKString(opts.ViaPSK)
		if err != nil {
			return rc, nil, fmt.Errorf("via_psk: %w", err)
		}
		rc.rawViaPSK = decoded
	}
	rc.viaPassword = opts.ViaPassword

	rc.transport = strings.ToLower(strings.TrimSpace(opts.Transport))
	if rc.transport == "" {
		rc.transport = TransportUDP
	}
	switch rc.transport {
	case TransportUDP, TransportAuto, TransportFakeTCP, TransportFakeTCPAuto:
	case TransportTCP:
		return rc, nil, errors.New("transport \"tcp\" is no longer supported directly by tsubasa v312+; use anytls outbound for TCP/TLS fallback")
	default:
		return rc, nil, fmt.Errorf("invalid transport %q", opts.Transport)
	}
	if (rc.viaPassword != "" || len(rc.rawViaPSK) > 0) && (rc.transport == TransportTCP || rc.transport == TransportAuto) {
		return rc, nil, fmt.Errorf("via relay chain requires datagram transport, not %q", rc.transport)
	}

	if len(opts.Also) > 0 {
		if rc.transport != TransportUDP && rc.transport != TransportFakeTCPAuto {
			return rc, nil, fmt.Errorf("also requires transport udp or faketcp-auto, not %q", rc.transport)
		}
		if rc.hasVia() {
			return rc, nil, errors.New("also cannot be combined with via relay chain")
		}
		rc.also = make([]netip.AddrPort, 0, len(opts.Also))
		seenAlso := make(map[netip.AddrPort]struct{}, len(opts.Also))
		for _, rawEntry := range opts.Also {
			ap, _, parseErr := parseAlsoEntry(rawEntry)
			if parseErr != nil {
				return rc, nil, parseErr
			}
			if _, dup := seenAlso[ap]; dup {
				continue
			}
			seenAlso[ap] = struct{}{}
			rc.also = append(rc.also, ap)
		}
		if lowMem && len(rc.also) > lowMemMaxAlso {
			warnings = append(warnings, clampWarning{
				Field:     "also",
				Requested: len(rc.also),
				Applied:   lowMemMaxAlso,
				Reason:    "disable multi-entry fanout in low-memory mode to avoid 16 MiB multiWire buffer amplification",
			})
			if lowMemMaxAlso == 0 {
				rc.also = nil
			} else {
				rc.also = rc.also[:lowMemMaxAlso]
			}
		}
	}

	maxRate, err := relay.ParseRate(opts.MaxRate)
	if err != nil {
		return rc, nil, fmt.Errorf("max_rate: %w", err)
	}
	rc.maxRate = maxRate

	rc.obfsPrefix = strings.ToLower(strings.TrimSpace(opts.ObfsPrefix))
	switch rc.obfsPrefix {
	case "", "none", "tls":
	default:
		return rc, nil, fmt.Errorf("invalid obfs_prefix %q", opts.ObfsPrefix)
	}
	if opts.Obfs != nil {
		rc.obfs = *opts.Obfs
	} else {
		rc.obfs = rc.obfsPrefix == "tls"
	}
	if !rc.obfs {
		rc.obfsPrefix = ""
	}

	rc.look = strings.ToLower(strings.TrimSpace(opts.Look))
	rc.hello = strings.ToLower(strings.TrimSpace(opts.Hello))
	switch rc.hello {
	case "", "browser":
	default:
		return rc, nil, fmt.Errorf("invalid hello %q", opts.Hello)
	}
	if rc.look == "" {
		rc.hello = ""
	}
	rc.sni = strings.TrimSpace(opts.SNI)
	rc.tlsInsecure = opts.TLSInsecure
	if opts.TLSPin != "" {
		pinBytes, _, pinErr := ParseTLSPin(opts.TLSPin)
		if pinErr != nil {
			return rc, nil, pinErr
		}
		rc.tlsPin = pinBytes
	}
	if len(rc.tlsPin) > 0 && rc.look != "" {
		return rc, nil, fmt.Errorf("tls_pin cannot be combined with look=%s", rc.look)
	}
	if len(rc.tlsPin) > 0 && rc.tlsInsecure {
		return rc, nil, errors.New("tls_pin cannot be combined with tls_insecure")
	}
	switch rc.look {
	case "":
	case "quic":
		if rc.obfs {
			return rc, nil, errors.New("look=quic cannot be combined with obfs")
		}
		if rc.transport != TransportUDP && rc.transport != TransportAuto && rc.transport != TransportFakeTCPAuto {
			return rc, nil, fmt.Errorf("look=quic is incompatible with transport %q", rc.transport)
		}
	case "tls":
		if rc.obfs {
			return rc, nil, errors.New("look=tls cannot be combined with obfs")
		}
		if rc.transport != TransportFakeTCP {
			return rc, nil, fmt.Errorf("look=tls is incompatible with transport %q", rc.transport)
		}
	default:
		return rc, nil, fmt.Errorf("invalid look %q", opts.Look)
	}

	winSpec := strings.TrimSpace(opts.Window)
	if winSpec == "" {
		winSpec = "auto"
	}
	win, err := relay.ParseWindowIPTotal(winSpec)
	if err != nil {
		return rc, nil, fmt.Errorf("window: %w", err)
	}
	rc.window = win

	polSpec := strings.TrimSpace(opts.Policy)
	if polSpec == "" {
		polSpec = "auto"
	}
	pol, err := relay.ParsePolicy(polSpec)
	if err != nil {
		return rc, nil, fmt.Errorf("policy: %w", err)
	}
	rc.policy = pol

	if opts.MTU < 0 {
		return rc, nil, fmt.Errorf("mtu %d must not be negative", opts.MTU)
	}
	rc.mtu = opts.MTU
	if rc.mtu == 0 {
		rc.mtu = defaultMTU
	}

	if opts.Paths < 0 || opts.Paths > crypto.MaxPaths {
		return rc, nil, fmt.Errorf("paths %d out of range 1..%d", opts.Paths, crypto.MaxPaths)
	}
	rc.paths = opts.Paths
	if rc.paths == 0 {
		if lowMem {
			rc.paths = defaultPaths
		} else {
			rc.paths = defaultDesktopPaths
		}
	}
	if lowMem && rc.paths > lowMemMaxPaths {
		warnings = append(warnings, clampWarning{
			Field:     "paths",
			Requested: rc.paths,
			Applied:   lowMemMaxPaths,
			Reason:    "bound concurrent multiWire reader sockets in low-memory mode",
		})
		rc.paths = lowMemMaxPaths
	}

	if opts.Hop < 0 || opts.FallbackTimeout < 0 || opts.Keepalive < 0 ||
		opts.ReorderHold < 0 || opts.IdleTimeout < 0 || opts.FECFlushInterval < 0 || opts.FECAdaptInterval < 0 ||
		opts.Autotune < 0 || (opts.ReportInterval != nil && *opts.ReportInterval < 0) {
		return rc, nil, errors.New("durations must not be negative")
	}
	if opts.ReportInterval != nil {
		rc.reportInterval = time.Duration(*opts.ReportInterval)
	} else if !lowMem {
		rc.reportInterval = defaultReportInterval
	}
	rc.noTailRepair = opts.NoTailRepair != nil && *opts.NoTailRepair
	rc.autotune = time.Duration(opts.Autotune)
	if rc.autotune > 0 {
		if !rc.obfs || rc.look != "" {
			warnings = append(warnings, clampWarning{
				Field:     "autotune",
				Requested: rc.autotune.String(),
				Applied:   "0s",
				Reason:    "autotune only takes effect when obfs is enabled and look is empty",
			})
			rc.autotune = 0
		} else if lowMem && rc.autotune < lowMemMinAutotune {
			warnings = append(warnings, clampWarning{
				Field:     "autotune",
				Requested: rc.autotune.String(),
				Applied:   lowMemMinAutotune.String(),
				Reason:    "avoid frequent obfuscation prefix probing in low-memory mode",
			})
			rc.autotune = lowMemMinAutotune
		}
	}
	rc.hop = time.Duration(opts.Hop)
	rc.fallbackTimeout = durationOrDefault(opts.FallbackTimeout, defaultFallbackTimeout)
	if lowMem {
		rc.keepalive = durationOrDefault(opts.Keepalive, lowMemDefaultKeepalive)
		if rc.keepalive < lowMemMinKeepalive {
			warnings = append(warnings, clampWarning{
				Field:     "keepalive",
				Requested: rc.keepalive.String(),
				Applied:   lowMemMinKeepalive.String(),
				Reason:    "avoid aggressive cellular radio wakeups in low-memory mode",
			})
			rc.keepalive = lowMemMinKeepalive
		}
		if rc.hop > 0 {
			warnings = append(warnings, clampWarning{
				Field:     "hop",
				Requested: rc.hop.String(),
				Applied:   "0s",
				Reason:    "disable port hopping in low-memory mode to avoid multiWire fanout buffer amplification",
			})
			rc.hop = 0
		}
	} else {
		rc.keepalive = durationOrDefault(opts.Keepalive, defaultKeepalive)
	}
	rc.reorder = boolOrTrue(opts.Reorder)
	rc.reorderHold = time.Duration(opts.ReorderHold)
	if lowMem {
		rc.reorderDepth = lowMemReorderDepth
	}

	rc.streamsTCP = boolOrTrue(opts.StreamsTCP)
	if opts.UDPOverStream != nil {
		rc.udpOverStream = *opts.UDPOverStream
	} else {
		rc.udpOverStream = lowMem
	}
	rc.http3Downgrade = boolOrTrue(opts.HTTP3Downgrade)
	if opts.Rests != nil {
		if *opts.Rests {
			if rc.look != "quic" {
				return rc, nil, errors.New("rests requires look=quic")
			}
			if rc.hasVia() {
				return rc, nil, errors.New("rests cannot be combined with via relay chain")
			}
		}
		rc.rests = *opts.Rests
	} else {
		rc.rests = rc.streamsTCP && rc.look == "quic" && !rc.hasVia()
	}

	if opts.FECMaxGen < 0 || opts.FECMinRedundancy < 0 || opts.FECMaxRedundancy < 0 {
		return rc, nil, errors.New("fec parameters must not be negative")
	}
	if math.IsNaN(opts.FECResidualTarget) || opts.FECResidualTarget < 0 || opts.FECResidualTarget >= 1 {
		return rc, nil, fmt.Errorf("fec_residual_target %v out of range [0, 1)", opts.FECResidualTarget)
	}

	var fecEnabled bool
	if opts.FEC != nil {
		fecEnabled = *opts.FEC
	} else {
		// Wire v2 Streams carries TCP and UDP with built-in RLNC; keeping legacy link-layer FEC
		// off by default in low-memory mode eliminates an unused 40 Hz wakeup ticker.
		fecEnabled = !lowMem || !rc.streamsTCP || !rc.udpOverStream
	}
	fecMaxGen := opts.FECMaxGen
	if fecMaxGen == 0 {
		if lowMem {
			fecMaxGen = lowMemDefaultFECMaxGen
		} else {
			fecMaxGen = defaultFECMaxGen
		}
	}
	fecMinRedundancy := opts.FECMinRedundancy
	fecMaxRedundancy := opts.FECMaxRedundancy
	if lowMem && fecMaxGen > lowMemMaxFECMaxGen {
		if fecEnabled {
			warnings = append(warnings, clampWarning{
				Field:     "fec_max_gen",
				Requested: fecMaxGen,
				Applied:   lowMemMaxFECMaxGen,
				Reason:    "bound per-generation FEC symbol buffer in low-memory mode",
			})
		}
		fecMaxGen = lowMemMaxFECMaxGen
	}
	if lowMem && fecMinRedundancy > fecMaxGen {
		if fecEnabled {
			warnings = append(warnings, clampWarning{
				Field:     "fec_min_redundancy",
				Requested: fecMinRedundancy,
				Applied:   fecMaxGen,
				Reason:    "redundancy cannot exceed clamped fec_max_gen",
			})
		}
		fecMinRedundancy = fecMaxGen
	}
	if lowMem && fecMaxRedundancy > fecMaxGen {
		if fecEnabled {
			warnings = append(warnings, clampWarning{
				Field:     "fec_max_redundancy",
				Requested: fecMaxRedundancy,
				Applied:   fecMaxGen,
				Reason:    "redundancy cannot exceed clamped fec_max_gen",
			})
		}
		fecMaxRedundancy = fecMaxGen
	}
	fecResidual := opts.FECResidualTarget
	if fecResidual == 0 {
		fecResidual = defaultFECResidual
	}
	harqEnabled := boolOrTrue(opts.HARQ)
	if lowMem {
		if fecEnabled && opts.HARQ != nil && *opts.HARQ {
			warnings = append(warnings, clampWarning{
				Field:     "harq",
				Requested: true,
				Applied:   false,
				Reason:    "HARQ retains up to 8 MiB and 4096 generations in upstream relay",
			})
		}
		harqEnabled = false
	}
	rc.fec = relay.FECConfig{
		Enabled:        fecEnabled,
		MaxGen:         fecMaxGen,
		MinRedundancy:  fecMinRedundancy,
		MaxRedundancy:  fecMaxRedundancy,
		FlushInterval:  time.Duration(opts.FECFlushInterval),
		AdaptInterval:  time.Duration(opts.FECAdaptInterval),
		ResidualTarget: fecResidual,
		HARQ:           harqEnabled,
	}

	rc.calibrate = boolOrTrue(opts.Calibrate)
	rc.pmtu = boolOrTrue(opts.PMTU)
	rc.cc = opts.CC
	// Match upstream tsubasa-tun: avoid pinning the 100 Hz link ackLoop while idle;
	// buildRelayConfig still enables Measure for CC, while OpenPath handles multipath reports.
	rc.measure = opts.Measure != nil && *opts.Measure

	var ipV4, ipV6 netip.Addr
	if opts.IP != "" {
		canonicalIP, parsedV4, parsedV6, ipErr := parseNodeIP(opts.IP)
		if ipErr != nil {
			return rc, nil, fmt.Errorf("invalid ip %q: %w", opts.IP, ipErr)
		}
		rc.ip = canonicalIP
		ipV4 = parsedV4
		ipV6 = parsedV6
	}

	tunAddrRaw := strings.TrimSpace(opts.TunAddr)
	if tunAddrRaw == "" {
		if ipV4.IsValid() {
			tunAddrRaw = ipV4.String()
		} else {
			tunAddrRaw = defaultTunAddr
		}
	}
	tunAddr, err := parseIPOrPrefixAddr(tunAddrRaw)
	if err != nil || !tunAddr.Is4() || tunAddr.IsUnspecified() || tunAddr.IsMulticast() {
		return rc, nil, fmt.Errorf("invalid tun_addr %q: must be a usable IPv4 address", tunAddrRaw)
	}
	rc.tunAddr = tunAddr

	raw6 := strings.TrimSpace(opts.TunAddr6)
	if raw6 == "" && ipV6.IsValid() {
		raw6 = ipV6.String()
	}
	if raw6 != "" {
		addr6, parseErr := parseIPOrPrefixAddr(raw6)
		if parseErr != nil || !addr6.Is6() || addr6.IsUnspecified() || addr6.IsMulticast() {
			return rc, nil, fmt.Errorf("invalid tun_addr6 %q: must be a usable IPv6 address", raw6)
		}
		rc.tunAddr6 = addr6
	}

	if opts.TunMTU < 0 {
		return rc, nil, fmt.Errorf("tun_mtu %d must not be negative", opts.TunMTU)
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
		return rc, nil, fmt.Errorf("tun_mtu %d out of range 576..65535", rc.tunMTU)
	}

	dnsRaw := strings.TrimSpace(opts.DNSResolver)
	if dnsRaw == "" {
		dnsRaw = defaultDNSResolver
	}
	dnsAddr, err := netip.ParseAddr(dnsRaw)
	if err != nil || !dnsAddr.Is4() {
		return rc, nil, fmt.Errorf("invalid dns_resolver %q: must be an IPv4 address", dnsRaw)
	}
	rc.dnsResolver = dnsAddr

	rc.disableIdleQuiesce = opts.DisableIdleQuiesc
	if lowMem {
		rc.idleTimeout = durationOrDefault(opts.IdleTimeout, lowMemDefaultIdleTimeout)
		if rc.idleTimeout > lowMemMaxIdleTimeout {
			warnings = append(warnings, clampWarning{
				Field:     "idle_timeout",
				Requested: rc.idleTimeout.String(),
				Applied:   lowMemMaxIdleTimeout.String(),
				Reason:    "reclaim idle sessions promptly in low-memory mode",
			})
			rc.idleTimeout = lowMemMaxIdleTimeout
		}
	} else {
		rc.idleTimeout = durationOrDefault(opts.IdleTimeout, defaultIdleTimeout)
	}
	rc.eagerStart = opts.EagerStart
	rc.renewFlows = boolOrTrue(opts.RenewFlows)

	if opts.StreamSendBuffer < 0 {
		return rc, nil, fmt.Errorf("stream_send_buffer %d must not be negative", opts.StreamSendBuffer)
	}
	rc.streamWindow = opts.StreamWindow
	rc.connWindow = opts.ConnWindow
	rc.streamSendBuffer = opts.StreamSendBuffer
	if lowMem {
		if rc.streamWindow == 0 {
			rc.streamWindow = lowMemDefaultStreamWindow
		} else if rc.streamWindow > lowMemMaxStreamWindow {
			warnings = append(warnings, clampWarning{
				Field:     "stream_window",
				Requested: rc.streamWindow,
				Applied:   lowMemMaxStreamWindow,
				Reason:    "bound per-stream receive buffer in low-memory mode",
			})
			rc.streamWindow = lowMemMaxStreamWindow
		}
		if rc.connWindow == 0 {
			rc.connWindow = lowMemDefaultConnWindow
		} else if rc.connWindow > lowMemMaxConnWindow {
			warnings = append(warnings, clampWarning{
				Field:     "conn_window",
				Requested: rc.connWindow,
				Applied:   lowMemMaxConnWindow,
				Reason:    "bound stream receive budget (3*conn_window + 4 MiB) in low-memory mode",
			})
			rc.connWindow = lowMemMaxConnWindow
		}
		if rc.streamWindow > rc.connWindow {
			if opts.StreamWindow > 0 {
				warnings = append(warnings, clampWarning{
					Field:     "stream_window",
					Requested: rc.streamWindow,
					Applied:   rc.connWindow,
					Reason:    "per-stream receive window cannot exceed connection window",
				})
			}
			rc.streamWindow = rc.connWindow
		}
		if rc.streamSendBuffer == 0 {
			rc.streamSendBuffer = lowMemDefaultStreamSendBuffer
		} else if rc.streamSendBuffer > lowMemMaxStreamSendBuffer {
			warnings = append(warnings, clampWarning{
				Field:     "stream_send_buffer",
				Requested: rc.streamSendBuffer,
				Applied:   lowMemMaxStreamSendBuffer,
				Reason:    "bound concurrent stream send buffers in low-memory mode",
			})
			rc.streamSendBuffer = lowMemMaxStreamSendBuffer
		}
	}

	// Validate effective wire sizing/FEC/transport budget against upstream relay.Config without running Argon2id.
	dummyPSK := make([]byte, crypto.PSKSize)
	if err := rc.buildRelayConfig(dummyPSK, rc.relayTransport(), nil).Validate(); err != nil {
		return rc, nil, err
	}
	return rc, warnings, nil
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

func parseNodeIP(raw string) (canonical string, v4 netip.Addr, v6 netip.Addr, err error) {
	if raw == "" {
		return "", netip.Addr{}, netip.Addr{}, nil
	}
	for _, r := range raw {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return "", netip.Addr{}, netip.Addr{}, errors.New("must not contain whitespace or control characters")
		}
	}
	var p4, p6 netip.Prefix
	for part := range strings.SplitSeq(raw, ",") {
		if part == "" {
			return "", netip.Addr{}, netip.Addr{}, errors.New("empty CIDR entry")
		}
		pfx, parseErr := netip.ParsePrefix(part)
		if parseErr != nil {
			return "", netip.Addr{}, netip.Addr{}, fmt.Errorf("invalid CIDR %q", part)
		}
		addr := pfx.Addr()
		if addr.Zone() != "" {
			return "", netip.Addr{}, netip.Addr{}, fmt.Errorf("IPv6 zone is not allowed in %q", part)
		}
		addr = addr.Unmap()
		if addr.IsUnspecified() || addr.IsMulticast() || addr.IsLoopback() {
			return "", netip.Addr{}, netip.Addr{}, fmt.Errorf("address %q is not a usable tunnel host IP", part)
		}
		normalized := netip.PrefixFrom(addr, pfx.Bits())
		if addr.Is4() {
			if p4.IsValid() {
				return "", netip.Addr{}, netip.Addr{}, errors.New("duplicate IPv4 CIDR")
			}
			p4 = normalized
		} else {
			if p6.IsValid() {
				return "", netip.Addr{}, netip.Addr{}, errors.New("duplicate IPv6 CIDR")
			}
			p6 = normalized
		}
	}
	if !p4.IsValid() && !p6.IsValid() {
		return "", netip.Addr{}, netip.Addr{}, errors.New("at least one CIDR is required")
	}
	switch {
	case p4.IsValid() && p6.IsValid():
		return p4.String() + "," + p6.String(), p4.Addr(), p6.Addr(), nil
	case p4.IsValid():
		return p4.String(), p4.Addr(), netip.Addr{}, nil
	default:
		return p6.String(), netip.Addr{}, p6.Addr(), nil
	}
}

func (rc resolvedConfig) hasVia() bool {
	return rc.viaPassword != "" || len(rc.rawViaPSK) > 0
}

func (rc resolvedConfig) effectiveRelayHop() time.Duration {
	if rc.lowMemory {
		// Negative Hop disables both explicit hopping and upstream lookHop so multiWire never fans out.
		return -1
	}
	return rc.hop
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
		PSK:          psk,
		Win:          rc.window,
		MaxWire:      rc.mtu,
		Policy:       rc.policy,
		Calibrate:    rc.calibrate,
		FEC:          rc.fec,
		Measure:      rc.measure || rc.cc || rc.autotune > 0,
		CC:           rc.cc,
		Obfs:         rc.obfs,
		ObfsPrefix:   rc.obfsPrefix,
		Autotune:     rc.autotune,
		Look:         rc.look,
		LookName:     "",
		Sites:        sharedRelaySites,
		TwoKeys:      rc.look != "" && rc.hello == "browser",
		Hellos:       sharedRelayHellos,
		Also:         slices.Clone(rc.also),
		Transport:    transport,
		Control:      control,
		Reorder:      rc.reorder,
		ReorderDepth: rc.reorderDepth,
		ReorderHold:  rc.reorderHold,
		Report:       rc.reportInterval,
		Paths:        rc.paths,
		Hop:          rc.effectiveRelayHop(),
		Rests:        rc.rests,
		MaxRate:      rc.maxRate,
		NoRenew:      !rc.renewFlows,
		NoTailRepair: rc.noTailRepair,
		StreamWindow: rc.streamWindow,
		ConnWindow:   rc.connWindow,
	}
	if rc.lowMemory {
		cfg.StreamRoom = tsubasamemory.Room
	}
	cfg.Calib.DiscoverMTU = rc.pmtu
	if rc.look != "" {
		cfg.LookName = rc.sni
		cfg.Obfs = false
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

func ClearPSKCache() {
	pskCache.mu.Lock()
	clear(pskCache.keys)
	pskCache.mu.Unlock()
}

func deriveOrUsePSK(rawPSK []byte, password string) ([]byte, error) {
	if len(rawPSK) == crypto.PSKSize {
		return bytes.Clone(rawPSK), nil
	}
	if isLowMemoryMode() {
		return nil, ErrPlaintextPasswordDisallowed
	}
	if password == "" {
		return nil, errors.New("password or psk is required")
	}
	digest := sha256.Sum256([]byte(password))
	pskCache.mu.Lock()
	defer pskCache.mu.Unlock()
	if cached, ok := pskCache.keys[digest]; ok {
		return bytes.Clone(cached), nil
	}
	derived := crypto.DerivePSK(password)
	if len(pskCache.keys) >= maxPSKCacheEntries {
		clear(pskCache.keys)
	}
	pskCache.keys[digest] = bytes.Clone(derived)
	return derived, nil
}
