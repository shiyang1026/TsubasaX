package config

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	SchemaVersion = 1

	DefaultConfigDir        = "/etc/tsubasax-node"
	DefaultStateDir         = "/var/lib/tsubasax-node"
	DefaultControlSocket    = "/run/tsubasax-node/control.sock"
	MaxControlSocketPathLen = 107
	MaxMeshNodeNameLen      = 63
	DefaultMeshNodeFallback = "machine"
	meshControlSocketName   = "control.sock"
	DefaultTsubasaBin       = "/usr/local/bin/tsubasa-tun"
	DefaultNodeBin          = "/usr/local/bin/tsubasax-node"
	DefaultUDPPort          = 443
	DefaultTCPPort          = 443
	MaxUDPListenPorts       = 64
	DefaultGoGC             = 75
	DefaultHopStart         = 20000
	DefaultHopEnd           = 50000
	DefaultTunName          = "tsub0"
	DefaultTunCIDR          = "10.9.0.1/24"
	DefaultTunMTU           = 1380
	DefaultIdleTimeout      = "2m"
	DefaultObfsPrefix       = ""
	DefaultSelfSignedSNI    = "node.tsubasax.local"
	DefaultPeerName         = "default"
	DefaultNodeName         = "tsubasax-node"

	DeployModeSystemd = "systemd"
	DeployModeDocker  = "docker"

	TLSModeSelfSigned = "self-signed"
	TLSModeACME       = "acme"
	TLSModeNone       = "none"

	ACMEChallengeHTTP01    = "http-01"
	ACMEChallengeTLSALPN01 = "tls-alpn-01"

	FirewallUFW       = "ufw"
	FirewallFirewalld = "firewalld"
	FirewallNone      = "none"

	FirewallRulePort      = "port"
	FirewallRuleRouteIn   = "route-in"
	FirewallRuleRouteOut  = "route-out"
	FirewallRuleInterface = "interface"

	WireTransportUDP     = "udp"
	WireTransportFakeTCP = "faketcp"
	WireTransportAuto    = "auto"

	LookQUIC = "quic"
	LookTLS  = "tls"
)

type ManagedFirewallRule struct {
	Kind string `json:"kind"`
	Spec string `json:"spec"`
}

type Paths struct {
	ConfigDir string
	StateDir  string
}

func DefaultPaths() Paths {
	return Paths{
		ConfigDir: DefaultConfigDir,
		StateDir:  DefaultStateDir,
	}
}

func (p Paths) Normalized() Paths {
	out := p
	if strings.TrimSpace(out.ConfigDir) == "" {
		out.ConfigDir = DefaultConfigDir
	}
	if strings.TrimSpace(out.StateDir) == "" {
		out.StateDir = DefaultStateDir
	}
	return out
}

func (p Paths) NodeJSONPath() string   { return filepath.Join(p.Normalized().ConfigDir, "node.json") }
func (p Paths) ServerTOMLPath() string { return filepath.Join(p.Normalized().ConfigDir, "server.toml") }
func (p Paths) PeersTOMLPath() string  { return filepath.Join(p.Normalized().ConfigDir, "peers.toml") }
func (p Paths) PeersLockPath() string {
	return filepath.Join(p.Normalized().StateDir, "peers.lock")
}
func (p Paths) NFTablesPath() string { return filepath.Join(p.Normalized().ConfigDir, "nftables.nft") }
func (p Paths) TLSDir() string       { return filepath.Join(p.Normalized().ConfigDir, "tls") }
func (p Paths) CertPath() string     { return filepath.Join(p.TLSDir(), "fullchain.pem") }
func (p Paths) KeyPath() string      { return filepath.Join(p.TLSDir(), "privkey.pem") }
func (p Paths) ACMEDir() string      { return filepath.Join(p.Normalized().StateDir, "acme") }
func (p Paths) ACMEAccountKeyPath() string {
	return filepath.Join(p.ACMEDir(), "account.key")
}
func (p Paths) ACMELockPath() string {
	return filepath.Join(p.Normalized().StateDir, "acme.lock")
}
func (p Paths) DefaultMeshDir() string {
	return filepath.Join(p.Normalized().StateDir, "mesh")
}

type HopRange struct {
	Start uint16 `json:"start,omitempty"`
	End   uint16 `json:"end,omitempty"`
}

func (h HopRange) Enabled() bool {
	return h.Start > 0 && h.End > 0
}

func (h HopRange) String() string {
	if !h.Enabled() {
		return "off"
	}
	return fmt.Sprintf("%d-%d", h.Start, h.End)
}

func (h HopRange) Validate() error {
	if h.Start == 0 && h.End == 0 {
		return nil
	}
	if h.Start == 0 || h.End == 0 || h.Start >= h.End {
		return fmt.Errorf("invalid hop range %d-%d: start must be less than end in 1..65535", h.Start, h.End)
	}
	return nil
}

func ParseHopRange(raw string) (HopRange, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" || trimmed == "off" || trimmed == "none" || trimmed == "disabled" {
		return HopRange{}, nil
	}
	startStr, endStr, ok := strings.Cut(trimmed, "-")
	if !ok {
		return HopRange{}, fmt.Errorf("invalid hop range %q: expected START-END or off", raw)
	}
	start, err := strconv.Atoi(strings.TrimSpace(startStr))
	if err != nil || start < 1 || start > 65535 {
		return HopRange{}, fmt.Errorf("invalid hop range start %q", startStr)
	}
	end, err := strconv.Atoi(strings.TrimSpace(endStr))
	if err != nil || end < 1 || end > 65535 {
		return HopRange{}, fmt.Errorf("invalid hop range end %q", endStr)
	}
	hr := HopRange{Start: uint16(start), End: uint16(end)}
	if err := hr.Validate(); err != nil {
		return HopRange{}, err
	}
	return hr, nil
}

type NodeConfig struct {
	Version                int                   `json:"version"`
	NodeName               string                `json:"node_name"`
	DeployMode             string                `json:"deploy_mode"`
	PublicHost             string                `json:"public_host"`
	Domain                 string                `json:"domain,omitempty"`
	SNI                    string                `json:"sni,omitempty"`
	UDPPort                uint16                `json:"udp_port"`
	UDPPortEnd             uint16                `json:"udp_port_end,omitempty"`
	TCPPort                uint16                `json:"tcp_port,omitempty"`
	HopRange               HopRange              `json:"hop_range,omitzero"`
	TunName                string                `json:"tun_name"`
	TunCIDR                string                `json:"tun_cidr"`
	TunCIDR6               string                `json:"tun_cidr6,omitempty"`
	TunMTU                 int                   `json:"tun_mtu"`
	Obfs                   bool                  `json:"obfs"`
	ObfsPrefix             string                `json:"obfs_prefix,omitempty"`
	WireTransport          string                `json:"transport,omitempty"`
	Look                   string                `json:"look,omitempty"`
	LookSite               string                `json:"look_site,omitempty"`
	AllowSharedCDNLookSite bool                  `json:"allow_shared_cdn_look_site,omitempty"`
	CarryListen            string                `json:"carry_listen,omitempty"`
	CarryPassword          string                `json:"carry_password,omitempty"`
	ClientToClient         bool                  `json:"client_to_client,omitempty"`
	NoTailRepair           bool                  `json:"no_tail_repair,omitempty"`
	Also                   []string              `json:"also,omitempty"`
	FEC                    bool                  `json:"fec"`
	HARQ                   bool                  `json:"harq"`
	Streams                bool                  `json:"streams"`
	IdleTimeout            string                `json:"idle_timeout"`
	MaxRate                string                `json:"max_rate,omitempty"`
	ConnWindow             string                `json:"conn_window,omitempty"`
	ControlSocket          string                `json:"control_socket,omitempty"`
	MeshDir                string                `json:"mesh_dir,omitempty"`
	MeshOut                string                `json:"mesh_out,omitempty"`
	UDPFloodGuard          *bool                 `json:"udp_flood_guard,omitempty"`
	FreePortFallback       bool                  `json:"free_port_fallback,omitempty"`
	OpenNAT                bool                  `json:"open_nat,omitempty"`
	TLSMode                string                `json:"tls_mode"`
	TLSPin                 string                `json:"tls_pin,omitempty"`
	ACMEEmail              string                `json:"acme_email,omitempty"`
	ACMEChallenge          string                `json:"acme_challenge,omitempty"`
	ACMEDirectory          string                `json:"acme_directory,omitempty"`
	ExternalInterface      string                `json:"external_interface,omitempty"`
	GoGC                   int                   `json:"go_gc,omitempty"`
	GoMemLimit             string                `json:"go_mem_limit,omitempty"`
	TsubasaBin             string                `json:"tsubasa_bin"`
	FirewallBackend        string                `json:"firewall_backend,omitempty"`
	FirewallRulesTracked   bool                  `json:"firewall_rules_tracked,omitempty"`
	ManagedFirewallRules   []ManagedFirewallRule `json:"managed_firewall_rules,omitempty"`
	CreatedAt              time.Time             `json:"created_at"`
	UpdatedAt              time.Time             `json:"updated_at"`
}

func DefaultNodeConfig() NodeConfig {
	return NodeConfig{
		Version:         SchemaVersion,
		NodeName:        DefaultNodeName,
		DeployMode:      DeployModeSystemd,
		UDPPort:         DefaultUDPPort,
		TCPPort:         DefaultTCPPort,
		TunName:         DefaultTunName,
		TunCIDR:         DefaultTunCIDR,
		TunMTU:          DefaultTunMTU,
		Obfs:            true,
		ObfsPrefix:      DefaultObfsPrefix,
		FEC:             true,
		HARQ:            true,
		Streams:         true,
		IdleTimeout:     DefaultIdleTimeout,
		TLSMode:         TLSModeSelfSigned,
		ACMEChallenge:   ACMEChallengeHTTP01,
		TsubasaBin:      DefaultTsubasaBin,
		FirewallBackend: FirewallNone,
	}
}

func (c NodeConfig) EffectiveUDPPortEnd() uint16 {
	if c.UDPPortEnd > 0 {
		return c.UDPPortEnd
	}
	return c.UDPPort
}

func (c NodeConfig) UDPPortRangeEnabled() bool {
	return c.UDPPortEnd > c.UDPPort
}

func (c NodeConfig) UDPListenSpec() string {
	if c.UDPPortRangeEnabled() {
		return fmt.Sprintf(":%d-%d", c.UDPPort, c.UDPPortEnd)
	}
	return fmt.Sprintf(":%d", c.UDPPort)
}

func (c NodeConfig) UDPPortDisplay() string {
	if c.UDPPortRangeEnabled() {
		return fmt.Sprintf("%d-%d", c.UDPPort, c.UDPPortEnd)
	}
	return strconv.Itoa(int(c.UDPPort))
}

func (c NodeConfig) EffectiveWireTransport() string {
	if c.WireTransport == "" {
		return WireTransportUDP
	}
	return c.WireTransport
}

func (c NodeConfig) WireUsesUDP() bool {
	t := c.EffectiveWireTransport()
	return t == WireTransportUDP || t == WireTransportAuto
}

func (c NodeConfig) WireUsesFakeTCP() bool {
	t := c.EffectiveWireTransport()
	return t == WireTransportFakeTCP || t == WireTransportAuto
}

func (c NodeConfig) udpListenContains(port uint16) bool {
	return port >= c.UDPPort && port <= c.EffectiveUDPPortEnd()
}

// CarryPorts returns the UDP port range of carry_listen; ok is false when relay
// chain ingress is disabled.
func (c NodeConfig) CarryPorts() (first, last uint16, ok bool) {
	if strings.TrimSpace(c.CarryListen) == "" {
		return 0, 0, false
	}
	_, first, last, err := ParseListenSpec(c.CarryListen)
	if err != nil {
		return 0, 0, false
	}
	return first, last, true
}

// LookServerName resolves the SNI advertised by clients under a look: explicit
// SNI (excluding the self-signed placeholder) takes precedence, followed by Domain,
// the DNS host of look_site, and finally a non-IP public_host.
func (c NodeConfig) LookServerName() string {
	if sni := strings.TrimSpace(c.SNI); sni != "" && sni != DefaultSelfSignedSNI {
		return sni
	}
	if d := strings.TrimSpace(c.Domain); d != "" {
		return d
	}
	if site := strings.TrimSpace(c.LookSite); site != "" {
		if host, _, err := net.SplitHostPort(site); err == nil && host != "" && net.ParseIP(host) == nil {
			return host
		}
	}
	if host := strings.TrimSpace(c.PublicHost); host != "" && net.ParseIP(host) == nil {
		return host
	}
	return ""
}

func (c NodeConfig) EffectiveGoGC() int {
	if c.GoGC > 0 {
		return c.GoGC
	}
	return DefaultGoGC
}

func (c NodeConfig) EffectiveUDPFloodGuard() bool {
	if c.UDPFloodGuard == nil {
		return true
	}
	return *c.UDPFloodGuard
}

// DelegatesHostFirewall reports whether tsubasa-tun manages its own isolated
// nftables table (table inet tsubasa_<port>) via firewall=true so upstream
// SparePorts / FreePorts detection works for CapElsewhere spare port failover.
func (c NodeConfig) DelegatesHostFirewall() bool {
	return c.FreePortFallback
}

func (c NodeConfig) Validate() error {
	if c.Version <= 0 {
		return errors.New("config version must be positive")
	}
	if strings.TrimSpace(c.NodeName) == "" {
		return errors.New("node_name must not be empty")
	}
	if strings.ContainsAny(c.NodeName, "\r\n\x00") {
		return errors.New("node_name must not contain control characters")
	}
	switch c.DeployMode {
	case DeployModeSystemd, DeployModeDocker:
	default:
		return fmt.Errorf("unsupported deploy_mode %q", c.DeployMode)
	}
	if strings.TrimSpace(c.PublicHost) == "" {
		return errors.New("public_host must not be empty")
	}
	if strings.ContainsAny(c.PublicHost, " \t\r\n\x00/[]@?#") {
		return fmt.Errorf("invalid public_host %q", c.PublicHost)
	}
	if strings.ContainsAny(c.SNI, " \t\r\n\x00/") {
		return fmt.Errorf("invalid sni %q", c.SNI)
	}
	if c.UDPPort == 0 {
		return errors.New("udp_port must be between 1 and 65535")
	}
	if c.UDPPortEnd != 0 {
		if c.UDPPortEnd < c.UDPPort {
			return fmt.Errorf("udp_port_end %d must be greater than or equal to udp_port %d", c.UDPPortEnd, c.UDPPort)
		}
		if count := int(c.UDPPortEnd) - int(c.UDPPort) + 1; count > MaxUDPListenPorts {
			return fmt.Errorf("udp port range %d-%d spans %d ports (max %d)", c.UDPPort, c.UDPPortEnd, count, MaxUDPListenPorts)
		}
	}
	if err := c.HopRange.Validate(); err != nil {
		return err
	}
	if c.HopRange.Enabled() && c.UDPPort <= c.HopRange.End && c.EffectiveUDPPortEnd() >= c.HopRange.Start {
		return fmt.Errorf("udp listen port(s) %s must not overlap hop_range %s", c.UDPPortDisplay(), c.HopRange)
	}
	if c.GoGC < 0 {
		return fmt.Errorf("invalid go_gc %d: must be non-negative", c.GoGC)
	}
	if err := ValidateInterfaceName(c.TunName); err != nil {
		return err
	}
	if c.ExternalInterface != "" {
		if err := ValidateInterfaceName(c.ExternalInterface); err != nil {
			return fmt.Errorf("external_interface: %w", err)
		}
	}
	if err := validateTunCIDR4(c.TunCIDR); err != nil {
		return err
	}
	if c.TunCIDR6 != "" {
		if err := validateTunCIDR6(c.TunCIDR6); err != nil {
			return err
		}
	}
	if c.TunMTU < 576 || c.TunMTU > 65535 {
		return fmt.Errorf("tun_mtu %d out of range 576..65535", c.TunMTU)
	}
	switch c.ObfsPrefix {
	case "", "none", "tls":
	default:
		return fmt.Errorf("unsupported obfs_prefix %q", c.ObfsPrefix)
	}
	if err := c.validateOrchestration(); err != nil {
		return err
	}
	idleDur, err := time.ParseDuration(strings.TrimSpace(c.IdleTimeout))
	if err != nil || idleDur <= 0 {
		return fmt.Errorf("invalid idle_timeout %q", c.IdleTimeout)
	}
	if strings.TrimSpace(c.MaxRate) != "" {
		if err := ValidateMaxRate(c.MaxRate); err != nil {
			return err
		}
	}
	if strings.TrimSpace(c.ConnWindow) != "" {
		if err := ValidateConnWindow(c.ConnWindow); err != nil {
			return err
		}
	}
	if strings.TrimSpace(c.ControlSocket) != "" {
		sock := strings.TrimSpace(c.ControlSocket)
		if (!strings.HasPrefix(sock, "/") && !filepath.IsAbs(sock)) || strings.ContainsAny(sock, " \t\r\n\x00") {
			return fmt.Errorf("invalid control_socket %q: must be an absolute Unix socket path", c.ControlSocket)
		}
		if len(sock) > MaxControlSocketPathLen {
			return fmt.Errorf("invalid control_socket %q: path length %d exceeds Unix socket limit (%d bytes)", c.ControlSocket, len(sock), MaxControlSocketPathLen)
		}
	}
	if err := c.validateTLS(); err != nil {
		return err
	}
	if strings.TrimSpace(c.TsubasaBin) == "" {
		return errors.New("tsubasa_bin must not be empty")
	}
	return nil
}

// validateOrchestration enforces the tsubasa-tun v313.33 server flag contract
// (cmd/tsubasa-tun/main.go, relay/config.go, relay/stranger.go) plus the port
// ownership rules that follow from fake-TCP holding a listening TCP socket on
// every wire port.
func (c NodeConfig) validateOrchestration() error {
	switch c.WireTransport {
	case "", WireTransportUDP, WireTransportFakeTCP, WireTransportAuto:
	default:
		return fmt.Errorf("unsupported transport %q (want udp, faketcp, or auto)", c.WireTransport)
	}
	if c.WireUsesFakeTCP() {
		if c.TCPPort > 0 && c.udpListenContains(c.TCPPort) {
			return fmt.Errorf("tcp_port %d must not overlap udp listen port(s) %s when transport=%s holds them for fake-TCP", c.TCPPort, c.UDPPortDisplay(), c.EffectiveWireTransport())
		}
		if c.TLSMode == TLSModeACME {
			challengePort := uint16(80)
			if c.ACMEChallenge == ACMEChallengeTLSALPN01 {
				challengePort = 443
			}
			if c.udpListenContains(challengePort) {
				return fmt.Errorf("acme %s challenge port %d must not overlap udp listen port(s) %s when transport=%s", c.ACMEChallenge, challengePort, c.UDPPortDisplay(), c.EffectiveWireTransport())
			}
		}
	}
	if c.HopRange.Enabled() && !c.WireUsesUDP() {
		return fmt.Errorf("hop_range %s redirects UDP and requires transport udp or auto", c.HopRange)
	}

	switch c.Look {
	case "":
	case LookQUIC:
		if c.EffectiveWireTransport() == WireTransportFakeTCP {
			return errors.New("look=quic requires transport udp or auto; over faketcp the look is tls")
		}
	case LookTLS:
		if c.EffectiveWireTransport() != WireTransportFakeTCP {
			return errors.New("look=tls is for transport=faketcp; over udp or auto the look is quic")
		}
	default:
		return fmt.Errorf("unsupported look %q (want quic or tls)", c.Look)
	}
	if c.Look != "" {
		if c.Obfs {
			return fmt.Errorf("look=%s takes the obfuscation's place; disable obfs", c.Look)
		}
	}
	if site := strings.TrimSpace(c.LookSite); site != "" {
		if err := validateHostPort(site); err != nil {
			return fmt.Errorf("invalid look_site %q: %w", c.LookSite, err)
		}
	}

	if strings.TrimSpace(c.CarryListen) == "" {
		if c.CarryPassword != "" {
			return errors.New("carry_password requires carry_listen")
		}
	} else {
		_, first, last, err := ParseListenSpec(c.CarryListen)
		if err != nil {
			return fmt.Errorf("invalid carry_listen: %w", err)
		}
		if first <= c.EffectiveUDPPortEnd() && last >= c.UDPPort {
			return fmt.Errorf("carry_listen %s must not overlap udp listen port(s) %s", c.CarryListen, c.UDPPortDisplay())
		}
		if c.HopRange.Enabled() && first <= c.HopRange.End && last >= c.HopRange.Start {
			return fmt.Errorf("carry_listen %s must not overlap hop_range %s", c.CarryListen, c.HopRange)
		}
		if c.CarryPassword == "" {
			return errors.New("carry_listen requires carry_password")
		}
		if strings.ContainsAny(c.CarryPassword, "\r\n\x00") || c.CarryPassword != strings.TrimSpace(c.CarryPassword) {
			return errors.New("carry_password contains invalid characters")
		}
	}

	seen := make(map[netip.AddrPort]struct{}, len(c.Also))
	for _, raw := range c.Also {
		way, err := ParseAlsoWay(raw)
		if err != nil {
			return err
		}
		if _, dup := seen[way]; dup {
			return fmt.Errorf("duplicate also entry %q", raw)
		}
		seen[way] = struct{}{}
	}

	if c.MeshDir != "" {
		if err := ValidateMeshDir(c.MeshDir); err != nil {
			return err
		}
	}
	if c.MeshOut != "" {
		if strings.TrimSpace(c.MeshDir) == "" {
			return errors.New("mesh_out requires mesh_dir")
		}
		if err := ValidateMeshOut(c.MeshOut); err != nil {
			return err
		}
	}

	if c.FreePortFallback {
		if !c.WireUsesUDP() {
			return fmt.Errorf("free_port_fallback requires UDP-capable transport udp or auto (got %s)", c.EffectiveWireTransport())
		}
		if c.UDPPortRangeEnabled() {
			return fmt.Errorf("free_port_fallback requires a single UDP listen port (got %s)", c.UDPPortDisplay())
		}
		if c.HopRange.Enabled() {
			return fmt.Errorf("free_port_fallback is incompatible with hop_range %s", c.HopRange)
		}
	}
	return nil
}

// ValidateMeshDir validates a tsubasa-tun -mesh state directory path.
// Spaces, root "/", and paths whose control.sock would exceed Unix sun_path
// (107 bytes) are rejected so systemd ReadWritePaths=<MeshDir> stays scoped
// under ProtectSystem=strict and local.Listen can bind <MeshDir>/control.sock.
func ValidateMeshDir(raw string) error {
	if raw == "" || raw != strings.TrimSpace(raw) || strings.ContainsAny(raw, " \t\r\n\x00") {
		return fmt.Errorf("invalid mesh_dir %q: must be an absolute path without whitespace or control characters", raw)
	}
	if !strings.HasPrefix(raw, "/") {
		return fmt.Errorf("invalid mesh_dir %q: must be an absolute path", raw)
	}
	for part := range strings.SplitSeq(raw, "/") {
		if part == ".." {
			return fmt.Errorf("invalid mesh_dir %q: must not contain '..'", raw)
		}
	}
	clean := filepath.Clean(raw)
	if clean == "/" {
		return fmt.Errorf("invalid mesh_dir %q: must not be filesystem root", raw)
	}
	sockPath := filepath.Join(clean, meshControlSocketName)
	if len(sockPath) > MaxControlSocketPathLen {
		return fmt.Errorf("invalid mesh_dir %q: control socket path %q length %d exceeds Unix socket limit (%d bytes)", raw, sockPath, len(sockPath), MaxControlSocketPathLen)
	}
	return nil
}

// NormalizeMeshNodeName normalizes an arbitrary hostname or device label into a
// valid Mesh node name matching upstream mesh.GoodName ([a-z0-9-], 1..63 bytes,
// no leading/trailing '-'). FQDN suffixes after the first '.' are stripped,
// consecutive non-[a-z0-9] runes collapse into a single '-', and empty results
// fall back to fallback (or "machine").
func NormalizeMeshNodeName(raw, fallback string) string {
	if name := normalizeMeshCandidate(raw); name != "" {
		return name
	}
	if name := normalizeMeshCandidate(fallback); name != "" {
		return name
	}
	return DefaultMeshNodeFallback
}

func normalizeMeshCandidate(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if host, _, ok := strings.Cut(trimmed, "."); ok {
		trimmed = host
	}
	if trimmed == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(min(len(trimmed), MaxMeshNodeNameLen))
	prevDash := false
	for _, r := range trimmed {
		switch {
		case r >= 'A' && r <= 'Z':
			b.WriteRune(r + ('a' - 'A'))
			prevDash = false
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			prevDash = false
		default:
			if b.Len() > 0 && !prevDash {
				b.WriteByte('-')
				prevDash = true
			}
		}
	}
	name := strings.Trim(b.String(), "-")
	if len(name) > MaxMeshNodeNameLen {
		name = strings.TrimRight(name[:MaxMeshNodeNameLen], "-")
	}
	return name
}

// ValidateMeshNodeName validates a single Mesh node name against upstream
// mesh.GoodName and returns an error with a normalized suggestion on failure.
func ValidateMeshNodeName(name string) error {
	if isValidMeshNodeName(name) {
		return nil
	}
	suggestion := NormalizeMeshNodeName(name, DefaultMeshNodeFallback)
	return fmt.Errorf("invalid mesh node name %q: must match [a-z0-9-], 1..63 chars, without leading/trailing '-' (suggestion: %q)", name, suggestion)
}

// ValidateMeshOut validates a tsubasa-tun -out route (NAME or BY>NAME) matching
// upstream mesh.GoodName and relay.Mesh.ByName rules.
func ValidateMeshOut(raw string) error {
	if raw == "" || raw != strings.TrimSpace(raw) || strings.ContainsAny(raw, " \t\r\n\x00") {
		return fmt.Errorf("invalid mesh_out %q: expected NAME or BY>NAME", raw)
	}
	if first, last, hasRelay := strings.Cut(raw, ">"); hasRelay {
		if strings.Contains(last, ">") {
			return fmt.Errorf("invalid mesh_out %q: expected NAME or BY>NAME", raw)
		}
		if !isValidMeshNodeName(first) || !isValidMeshNodeName(last) {
			suggFirst := NormalizeMeshNodeName(first, DefaultMeshNodeFallback)
			suggLast := NormalizeMeshNodeName(last, DefaultMeshNodeFallback)
			if suggFirst != suggLast {
				return fmt.Errorf("invalid mesh_out %q: node names must match [a-z0-9-], 1..63 chars, without leading/trailing '-' (suggestion: %q)", raw, suggFirst+">"+suggLast)
			}
			return fmt.Errorf("invalid mesh_out %q: node names must match [a-z0-9-], 1..63 chars, without leading/trailing '-'", raw)
		}
		if first == last {
			return fmt.Errorf("invalid mesh_out %q: relay node and exit node must differ", raw)
		}
		return nil
	}
	if !isValidMeshNodeName(raw) {
		suggestion := NormalizeMeshNodeName(raw, DefaultMeshNodeFallback)
		return fmt.Errorf("invalid mesh_out %q: node name must match [a-z0-9-], 1..63 chars, without leading/trailing '-' (suggestion: %q)", raw, suggestion)
	}
	return nil
}

func isValidMeshNodeName(s string) bool {
	if len(s) == 0 || len(s) > MaxMeshNodeNameLen || s[0] == '-' || s[len(s)-1] == '-' {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isLower := c >= 'a' && c <= 'z'
		isDigit := c >= '0' && c <= '9'
		if !isLower && !isDigit && c != '-' {
			return false
		}
	}
	return true
}

// ParseListenSpec parses a tsubasa listen address: HOST:PORT or HOST:FIRST-LAST
// (HOST may be empty), with at most MaxUDPListenPorts ports as relay.ListenPorts accepts.
func ParseListenSpec(raw string) (host string, first, last uint16, err error) {
	trimmed := strings.TrimSpace(raw)
	if strings.ContainsAny(trimmed, " \t\r\n\x00") {
		return "", 0, 0, fmt.Errorf("listen address %q contains whitespace or control characters", raw)
	}
	h, portPart, splitErr := net.SplitHostPort(trimmed)
	if splitErr != nil {
		return "", 0, 0, fmt.Errorf("listen address %q: %w", raw, splitErr)
	}
	if h != "" && net.ParseIP(h) == nil {
		return "", 0, 0, fmt.Errorf("listen address %q: host must be an IP address or empty", raw)
	}
	startStr, endStr, ranged := strings.Cut(portPart, "-")
	start, perr := parsePort(startStr)
	if perr != nil {
		return "", 0, 0, fmt.Errorf("listen address %q: %w", raw, perr)
	}
	end := start
	if ranged {
		if end, perr = parsePort(endStr); perr != nil {
			return "", 0, 0, fmt.Errorf("listen address %q: %w", raw, perr)
		}
		if end < start {
			return "", 0, 0, fmt.Errorf("listen address %q: last port below first", raw)
		}
		if count := int(end) - int(start) + 1; count > MaxUDPListenPorts {
			return "", 0, 0, fmt.Errorf("listen address %q spans %d ports (max %d)", raw, count, MaxUDPListenPorts)
		}
	}
	return h, start, end, nil
}

// ParseAlsoWay parses one also= entry of a tsubasa:// link: an IP address (the
// server's own ports) or IP:PORT of something that forwards to it.
func ParseAlsoWay(raw string) (netip.AddrPort, error) {
	s := strings.TrimSpace(raw)
	if addr, err := netip.ParseAddr(s); err == nil && addr.Zone() == "" {
		return netip.AddrPortFrom(addr.Unmap(), 0), nil
	}
	if ap, err := netip.ParseAddrPort(s); err == nil && ap.Port() != 0 && ap.Addr().Zone() == "" {
		return netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()), nil
	}
	return netip.AddrPort{}, fmt.Errorf("invalid also entry %q: want an IP address or IP:PORT", raw)
}

func parsePort(raw string) (uint16, error) {
	v, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || v < 1 || v > 65535 {
		return 0, fmt.Errorf("invalid port %q", raw)
	}
	return uint16(v), nil
}

func validateHostPort(raw string) error {
	if strings.ContainsAny(raw, " \t\r\n\x00/@?#") {
		return errors.New("contains invalid characters")
	}
	host, port, err := net.SplitHostPort(raw)
	if err != nil {
		return err
	}
	if host == "" {
		return errors.New("host must not be empty")
	}
	if net.ParseIP(host) == nil {
		if derr := ValidateDomain(host); derr != nil {
			return derr
		}
	}
	_, err = parsePort(port)
	return err
}

func (c NodeConfig) validateTLS() error {
	switch c.TLSMode {
	case TLSModeSelfSigned, TLSModeACME, TLSModeNone:
	default:
		return fmt.Errorf("unsupported tls_mode %q", c.TLSMode)
	}
	if c.TLSMode == TLSModeACME {
		if c.TCPPort == 0 {
			return errors.New("tls_mode=acme requires tcp_port > 0")
		}
		if err := ValidateDomain(c.Domain); err != nil {
			return fmt.Errorf("domain: %w", err)
		}
		switch c.ACMEChallenge {
		case ACMEChallengeHTTP01, ACMEChallengeTLSALPN01:
		default:
			return fmt.Errorf("unsupported acme_challenge %q", c.ACMEChallenge)
		}
	}
	if c.TLSPin != "" {
		if err := ValidateCertPin(c.TLSPin); err != nil {
			return err
		}
	}
	return nil
}

func (c NodeConfig) EffectiveSNI() string {
	if s := strings.TrimSpace(c.SNI); s != "" {
		return s
	}
	if d := strings.TrimSpace(c.Domain); d != "" {
		return d
	}
	if net.ParseIP(c.PublicHost) == nil && strings.TrimSpace(c.PublicHost) != "" {
		return strings.TrimSpace(c.PublicHost)
	}
	return DefaultSelfSignedSNI
}

func isInterfaceRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
		(r >= '0' && r <= '9') || r == '_' || r == '-' || r == '.'
}

func isDomainLabelRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
		(r >= '0' && r <= '9') || r == '-'
}

func ValidateInterfaceName(name string) error {
	if name == "" || len(name) > 15 {
		return fmt.Errorf("invalid interface name %q: length must be 1..15", name)
	}
	for _, r := range name {
		if !isInterfaceRune(r) {
			return fmt.Errorf("invalid interface name %q", name)
		}
	}
	return nil
}

func ValidateDomain(domain string) error {
	d := strings.TrimSpace(domain)
	if d == "" || len(d) > 253 {
		return errors.New("domain must be 1..253 characters")
	}
	if net.ParseIP(d) != nil {
		return fmt.Errorf("domain %q must be a DNS hostname, not an IP address", domain)
	}
	labels := strings.Split(d, ".")
	if len(labels) < 2 {
		return fmt.Errorf("domain %q must contain at least one dot", domain)
	}
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return fmt.Errorf("invalid domain label %q in %q", label, domain)
		}
		for _, r := range label {
			if !isDomainLabelRune(r) {
				return fmt.Errorf("invalid character in domain %q", domain)
			}
		}
	}
	return nil
}

func ValidateMaxRate(raw string) error {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	last := s[len(s)-1]
	numPart := s
	switch last {
	case 'k', 'K', 'm', 'M', 'g', 'G':
		numPart = s[:len(s)-1]
	}
	v, err := strconv.ParseFloat(numPart, 64)
	if err != nil || v <= 0 {
		return fmt.Errorf("invalid max_rate %q (expected positive number with optional k/M/G suffix)", raw)
	}
	return nil
}

func ValidateConnWindow(raw string) error {
	s := strings.TrimSpace(raw)
	if s == "" || s == "0" {
		return nil
	}
	if len(s) < 2 {
		return fmt.Errorf("invalid conn_window %q (expected whole number with K/M/G suffix, e.g. 16M)", raw)
	}
	var shift uint
	switch s[len(s)-1] {
	case 'k', 'K':
		shift = 10
	case 'm', 'M':
		shift = 20
	case 'g', 'G':
		shift = 30
	default:
		return fmt.Errorf("invalid conn_window %q (expected whole number with K/M/G suffix, e.g. 16M)", raw)
	}
	v, err := strconv.ParseUint(s[:len(s)-1], 10, 64)
	if err != nil || v == 0 {
		return fmt.Errorf("invalid conn_window %q (expected positive whole number with K/M/G suffix)", raw)
	}
	if v > 1<<(40-shift) {
		return fmt.Errorf("invalid conn_window %q (exceeds maximum 1T)", raw)
	}
	if v<<shift < 256<<10 {
		return fmt.Errorf("invalid conn_window %q (minimum 256K)", raw)
	}
	return nil
}

func ValidateCertPin(pin string) error {
	trimmed := strings.TrimSpace(pin)
	if len(trimmed) != sha256.Size*2 {
		return fmt.Errorf("tls_pin must be 64 lowercase hex characters")
	}
	if trimmed != strings.ToLower(trimmed) {
		return fmt.Errorf("tls_pin must be lowercase hex")
	}
	if _, err := hex.DecodeString(trimmed); err != nil {
		return fmt.Errorf("invalid tls_pin hex: %w", err)
	}
	return nil
}

func validateTunCIDR4(raw string) error {
	pfx, err := netip.ParsePrefix(strings.TrimSpace(raw))
	if err != nil || !pfx.Addr().Is4() {
		return fmt.Errorf("invalid tun_cidr %q: must be an IPv4 CIDR", raw)
	}
	if pfx.Bits() < 8 || pfx.Bits() > 30 {
		return fmt.Errorf("invalid tun_cidr %q: prefix length must be between /8 and /30", raw)
	}
	if pfx.Addr() == pfx.Masked().Addr() {
		return fmt.Errorf("invalid tun_cidr %q: host address must not be network address", raw)
	}
	return nil
}

func validateTunCIDR6(raw string) error {
	pfx, err := netip.ParsePrefix(strings.TrimSpace(raw))
	if err != nil || !pfx.Addr().Is6() {
		return fmt.Errorf("invalid tun_cidr6 %q: must be an IPv6 CIDR", raw)
	}
	if pfx.Bits() < 48 || pfx.Bits() > 120 {
		return fmt.Errorf("invalid tun_cidr6 %q: prefix length must be between /48 and /120", raw)
	}
	if pfx.Addr() == pfx.Masked().Addr() {
		return fmt.Errorf("invalid tun_cidr6 %q: host address must not be network address", raw)
	}
	return nil
}

func Save(path string, cfg NodeConfig) error {
	if err := cfg.Validate(); err != nil {
		return fmt.Errorf("validate node config: %w", err)
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal node config: %w", err)
	}
	data = append(data, '\n')
	return system.WriteFileAtomic(path, data, 0o600)
}

func Load(path string) (NodeConfig, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return NodeConfig{}, fmt.Errorf("read node config %s: %w", path, err)
	}
	var cfg NodeConfig
	if err := json.Unmarshal(data, &cfg); err != nil {
		return NodeConfig{}, fmt.Errorf("parse node config %s: %w", path, err)
	}
	if err := cfg.Validate(); err != nil {
		return NodeConfig{}, fmt.Errorf("invalid node config %s: %w", path, err)
	}
	return cfg, nil
}
