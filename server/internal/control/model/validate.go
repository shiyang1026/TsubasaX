package model

import (
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"

	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

const (
	MaxNodeIDLen    = 64
	MaxTagLen       = 48
	MaxNodeTags     = 32
	MaxTokenNameLen = 64
	MaxSafePathLen  = 256
)

func isSlugRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
		(r >= '0' && r <= '9') || r == '-' || r == '_'
}

func ValidateNodeID(id string) error {
	if id == "" || len(id) > MaxNodeIDLen {
		return fmt.Errorf("%w: node id must be 1..%d characters", ErrInvalidInput, MaxNodeIDLen)
	}
	for _, r := range id {
		if !isSlugRune(r) {
			return fmt.Errorf("%w: invalid node id %q", ErrInvalidInput, id)
		}
	}
	return nil
}

func ValidateTag(tag string) error {
	if tag == "" || len(tag) > MaxTagLen {
		return fmt.Errorf("%w: tag must be 1..%d characters", ErrInvalidInput, MaxTagLen)
	}
	for _, r := range tag {
		if !isSlugRune(r) && r != '.' && r != ':' {
			return fmt.Errorf("%w: invalid tag %q", ErrInvalidInput, tag)
		}
	}
	return nil
}

func NormalizeTags(tags []string) ([]string, error) {
	if len(tags) > MaxNodeTags {
		return nil, fmt.Errorf("%w: too many tags (max %d)", ErrInvalidInput, MaxNodeTags)
	}
	out := make([]string, 0, len(tags))
	for _, raw := range tags {
		t := strings.ToLower(strings.TrimSpace(raw))
		if t == "" {
			continue
		}
		if err := ValidateTag(t); err != nil {
			return nil, err
		}
		if !slices.Contains(out, t) {
			out = append(out, t)
		}
	}
	slices.Sort(out)
	return out, nil
}

func ValidateSafeRemotePath(path string) error {
	if path == "" || len(path) > MaxSafePathLen {
		return fmt.Errorf("%w: path length must be 1..%d", ErrInvalidInput, MaxSafePathLen)
	}
	if !strings.HasPrefix(path, "/") {
		return fmt.Errorf("%w: remote path %q must be absolute", ErrInvalidInput, path)
	}
	if strings.Contains(path, "..") {
		return fmt.Errorf("%w: remote path %q must not contain '..'", ErrInvalidInput, path)
	}
	for _, r := range path {
		ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') || r == '/' || r == '_' || r == '-' || r == '.'
		if !ok {
			return fmt.Errorf("%w: unsafe character in remote path %q", ErrInvalidInput, path)
		}
	}
	return nil
}

func ValidateEnvVarName(name string) error {
	if name == "" || len(name) > 128 {
		return fmt.Errorf("%w: env var name must be 1..128 characters", ErrInvalidInput)
	}
	for i, r := range name {
		isLetter := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_'
		isDigit := r >= '0' && r <= '9'
		if (i == 0 && !isLetter) || (i > 0 && !isLetter && !isDigit) {
			return fmt.Errorf("%w: invalid env var name %q", ErrInvalidInput, name)
		}
	}
	return nil
}

func ValidateRole(role Role) error {
	switch role {
	case RoleAdmin, RoleReadOnly:
		return nil
	default:
		return fmt.Errorf("%w: unsupported role %q", ErrInvalidInput, role)
	}
}

func ValidateTokenName(name string) error {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" || len(trimmed) > MaxTokenNameLen {
		return fmt.Errorf("%w: token name must be 1..%d characters", ErrInvalidInput, MaxTokenNameLen)
	}
	if strings.ContainsAny(trimmed, "\r\n\x00") {
		return fmt.Errorf("%w: token name contains control characters", ErrInvalidInput)
	}
	return nil
}

func ValidateTransport(transport string, allowEmpty bool) error {
	t := strings.ToLower(strings.TrimSpace(transport))
	if t == "" {
		if allowEmpty {
			return nil
		}
		return fmt.Errorf("%w: transport must not be empty", ErrInvalidInput)
	}
	switch t {
	case "udp", "tcp", "auto", "faketcp", "faketcp-auto":
		return nil
	default:
		return fmt.Errorf("%w: unsupported transport %q", ErrInvalidInput, transport)
	}
}

func ValidateLocalFilePath(path string) error {
	if path == "" || len(path) > MaxSafePathLen {
		return fmt.Errorf("%w: file path length must be 1..%d", ErrInvalidInput, MaxSafePathLen)
	}
	if strings.ContainsAny(path, "\r\n\x00") {
		return fmt.Errorf("%w: file path contains control characters", ErrInvalidInput)
	}
	// Reject parent-directory traversal segments.
	normalized := strings.ReplaceAll(path, `\`, "/")
	for part := range strings.SplitSeq(normalized, "/") {
		if part == ".." {
			return fmt.Errorf("%w: file path must not contain '..'", ErrInvalidInput)
		}
	}
	return nil
}

func ValidateSSHConfig(cfg SSHConfig) error {
	if !cfg.Configured() {
		return nil
	}
	host := strings.TrimSpace(cfg.Host)
	if strings.ContainsAny(host, " \t\r\n\x00/@?#") {
		return fmt.Errorf("%w: invalid ssh host %q", ErrInvalidInput, cfg.Host)
	}
	user := cfg.EffectiveUser()
	if len(user) > 64 {
		return fmt.Errorf("%w: invalid ssh user %q", ErrInvalidInput, user)
	}
	for _, r := range user {
		if !isSlugRune(r) && r != '.' {
			return fmt.Errorf("%w: invalid ssh user %q", ErrInvalidInput, user)
		}
	}
	if cfg.KeyPath != "" {
		if err := ValidateLocalFilePath(cfg.KeyPath); err != nil {
			return fmt.Errorf("ssh key_path: %w", err)
		}
	}
	if cfg.KnownHostsPath != "" {
		if err := ValidateLocalFilePath(cfg.KnownHostsPath); err != nil {
			return fmt.Errorf("ssh known_hosts_path: %w", err)
		}
	}
	if cfg.PassphraseEnv != "" {
		if err := ValidateEnvVarName(cfg.PassphraseEnv); err != nil {
			return fmt.Errorf("ssh passphrase_env: %w", err)
		}
	}
	if cfg.HostKeySHA256 != "" {
		if !strings.HasPrefix(cfg.HostKeySHA256, "SHA256:") || len(cfg.HostKeySHA256) < 20 || strings.ContainsAny(cfg.HostKeySHA256, " \t\r\n\x00") {
			return fmt.Errorf("%w: invalid ssh host_key_sha256 format (expected SHA256:<base64>)", ErrInvalidInput)
		}
	}
	if cfg.ConfigDir != "" {
		if err := ValidateSafeRemotePath(cfg.ConfigDir); err != nil {
			return fmt.Errorf("ssh config_dir: %w", err)
		}
	}
	if cfg.StateDir != "" {
		if err := ValidateSafeRemotePath(cfg.StateDir); err != nil {
			return fmt.Errorf("ssh state_dir: %w", err)
		}
	}
	if cfg.NodeBin != "" {
		if err := ValidateSafeRemotePath(cfg.NodeBin); err != nil {
			return fmt.Errorf("ssh tsubasax_node_bin: %w", err)
		}
	}
	if cfg.DockerContainer != "" {
		if len(cfg.DockerContainer) > 128 {
			return fmt.Errorf("%w: docker_container too long", ErrInvalidInput)
		}
		first := rune(cfg.DockerContainer[0])
		isAlphaNum := (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || (first >= '0' && first <= '9')
		if !isAlphaNum {
			return fmt.Errorf("%w: docker_container %q must start with an ASCII letter or digit", ErrInvalidInput, cfg.DockerContainer)
		}
		for _, r := range cfg.DockerContainer {
			if !isSlugRune(r) && r != '.' {
				return fmt.Errorf("%w: invalid docker_container %q", ErrInvalidInput, cfg.DockerContainer)
			}
		}
	}
	return nil
}

func (n *Node) NormalizeAndValidate() error {
	n.ID = strings.TrimSpace(n.ID)
	if err := ValidateNodeID(n.ID); err != nil {
		return err
	}
	n.Name = strings.TrimSpace(n.Name)
	if n.Name == "" {
		n.Name = n.ID
	}
	if strings.ContainsAny(n.Name, "\r\n\x00") {
		return fmt.Errorf("%w: node name contains control characters", ErrInvalidInput)
	}
	n.Region = strings.TrimSpace(n.Region)
	if strings.ContainsAny(n.Region, "\r\n\x00") {
		return fmt.Errorf("%w: node region contains control characters", ErrInvalidInput)
	}
	tags, err := NormalizeTags(n.Tags)
	if err != nil {
		return err
	}
	n.Tags = tags

	n.PublicHost = strings.TrimSpace(n.PublicHost)
	if n.PublicHost == "" || strings.ContainsAny(n.PublicHost, " \t\r\n\x00/[]@?#%") {
		return fmt.Errorf("%w: invalid public_host %q", ErrInvalidInput, n.PublicHost)
	}
	if strings.Contains(n.PublicHost, ":") {
		addr, addrErr := netip.ParseAddr(n.PublicHost)
		if addrErr != nil || !addr.Is6() || addr.Zone() != "" {
			return fmt.Errorf("%w: public_host %q contains ':' but is not a valid bare IPv6 address", ErrInvalidInput, n.PublicHost)
		}
	}
	if n.UDPPort == 0 {
		n.UDPPort = nodeconfig.DefaultUDPPort
	}
	if n.UDPPortEnd != 0 {
		if n.UDPPortEnd < n.UDPPort {
			return fmt.Errorf("%w: udp_port_end %d must be >= udp_port %d", ErrInvalidInput, n.UDPPortEnd, n.UDPPort)
		}
		if n.UDPPortEnd == n.UDPPort {
			n.UDPPortEnd = 0
		} else if count := int(n.UDPPortEnd) - int(n.UDPPort) + 1; count > nodeconfig.MaxUDPListenPorts {
			return fmt.Errorf("%w: udp port range %d-%d spans %d ports (max %d)", ErrInvalidInput, n.UDPPort, n.UDPPortEnd, count, nodeconfig.MaxUDPListenPorts)
		}
	}
	if n.HopRange != "" {
		hr, err := nodeconfig.ParseHopRange(n.HopRange)
		if err != nil {
			return fmt.Errorf("%w: %w", ErrInvalidInput, err)
		}
		udpEnd := max(n.UDPPort, n.UDPPortEnd)
		if hr.Enabled() && n.UDPPort <= hr.End && udpEnd >= hr.Start {
			return fmt.Errorf("%w: udp_port %d-%d overlaps hop_range %s", ErrInvalidInput, n.UDPPort, udpEnd, hr)
		}
		n.HopRange = hr.String()
	}

	n.TLSMode = strings.ToLower(strings.TrimSpace(n.TLSMode))
	if n.TLSMode == "" {
		if n.TCPPort == 0 {
			n.TLSMode = nodeconfig.TLSModeNone
		} else {
			n.TLSMode = nodeconfig.TLSModeSelfSigned
		}
	}
	switch n.TLSMode {
	case nodeconfig.TLSModeSelfSigned, nodeconfig.TLSModeACME, nodeconfig.TLSModeNone:
	default:
		return fmt.Errorf("%w: unsupported tls_mode %q", ErrInvalidInput, n.TLSMode)
	}
	n.SNI = strings.TrimSpace(n.SNI)
	if strings.ContainsAny(n.SNI, " \t\r\n\x00/") {
		return fmt.Errorf("%w: invalid sni %q", ErrInvalidInput, n.SNI)
	}
	if n.TLSMode == nodeconfig.TLSModeACME {
		if n.TCPPort == 0 {
			return fmt.Errorf("%w: tls_mode=acme requires tcp_port > 0", ErrInvalidInput)
		}
		domain := n.SNI
		if domain == "" {
			domain = n.PublicHost
		}
		if err := nodeconfig.ValidateDomain(domain); err != nil {
			return fmt.Errorf("%w: tls_mode=acme domain: %w", ErrInvalidInput, err)
		}
	}
	n.TLSPin = strings.ToLower(strings.TrimSpace(n.TLSPin))
	if n.TLSPin != "" {
		if err := nodeconfig.ValidateCertPin(n.TLSPin); err != nil {
			return fmt.Errorf("%w: %w", ErrInvalidInput, err)
		}
	}
	n.ObfsPrefix = strings.ToLower(strings.TrimSpace(n.ObfsPrefix))
	switch n.ObfsPrefix {
	case "", "tls", "none":
	default:
		return fmt.Errorf("%w: unsupported obfs_prefix %q", ErrInvalidInput, n.ObfsPrefix)
	}
	n.Transport = strings.ToLower(strings.TrimSpace(n.Transport))
	if err := ValidateTransport(n.Transport, true); err != nil {
		return err
	}
	if n.Via != "" && (n.Transport == "tcp" || n.Transport == "auto") {
		return fmt.Errorf("%w: via relay chain is incompatible with transport %q", ErrInvalidInput, n.Transport)
	}
	wireTransport := n.EffectiveWireTransport()
	udpEnd := max(n.UDPPort, n.UDPPortEnd)
	if wireTransport == nodeconfig.WireTransportFakeTCP || wireTransport == nodeconfig.WireTransportAuto {
		if n.TCPPort > 0 && n.TCPPort >= n.UDPPort && n.TCPPort <= udpEnd {
			return fmt.Errorf("%w: tcp_port %d overlaps udp listen port(s) %d-%d when transport=%s", ErrInvalidInput, n.TCPPort, n.UDPPort, udpEnd, n.Transport)
		}
	}
	if n.HopRange != "" && n.HopRange != "off" && wireTransport == nodeconfig.WireTransportFakeTCP {
		return fmt.Errorf("%w: hop_range %s requires UDP transport", ErrInvalidInput, n.HopRange)
	}

	n.LookSite = strings.TrimSpace(n.LookSite)
	if n.LookSite != "" {
		if strings.ContainsAny(n.LookSite, " \t\r\n\x00/@?#") {
			return fmt.Errorf("%w: invalid look_site %q", ErrInvalidInput, n.LookSite)
		}
		host, portStr, splitErr := net.SplitHostPort(n.LookSite)
		if splitErr != nil || host == "" || portStr == "" {
			return fmt.Errorf("%w: invalid look_site %q (expected host:port)", ErrInvalidInput, n.LookSite)
		}
		if net.ParseIP(host) == nil {
			if err := nodeconfig.ValidateDomain(host); err != nil {
				return fmt.Errorf("%w: look_site host: %w", ErrInvalidInput, err)
			}
		}
		if _, _, _, perr := nodeconfig.ParseListenSpec(":" + portStr); perr != nil {
			return fmt.Errorf("%w: invalid look_site port %q", ErrInvalidInput, portStr)
		}
	}

	n.Look = strings.ToLower(strings.TrimSpace(n.Look))
	switch n.Look {
	case "", "quic", "tls":
	default:
		return fmt.Errorf("%w: unsupported look %q", ErrInvalidInput, n.Look)
	}
	if n.Look != "" {
		if n.Obfs {
			return fmt.Errorf("%w: look=%s cannot be combined with obfs", ErrInvalidInput, n.Look)
		}
		if n.TLSPin != "" {
			return fmt.Errorf("%w: look=%s cannot be combined with tls_pin", ErrInvalidInput, n.Look)
		}
		effTransport := n.Transport
		if effTransport == "" {
			if n.Via == "" && n.TCPPort > 0 && n.TCPPort == n.UDPPort {
				effTransport = "auto"
			} else {
				effTransport = "udp"
			}
		}
		if err := ValidateLookTransport(n.Look, effTransport); err != nil {
			return err
		}
	}

	n.CarryListen = strings.TrimSpace(n.CarryListen)
	if n.CarryListen == "" {
		if n.CarryPassword != "" {
			return fmt.Errorf("%w: carry_password requires carry_listen", ErrInvalidInput)
		}
	} else {
		_, first, last, cerr := nodeconfig.ParseListenSpec(n.CarryListen)
		if cerr != nil {
			return fmt.Errorf("%w: carry_listen: %w", ErrInvalidInput, cerr)
		}
		if first <= udpEnd && last >= n.UDPPort {
			return fmt.Errorf("%w: carry_listen %s overlaps udp listen port(s) %d-%d", ErrInvalidInput, n.CarryListen, n.UDPPort, udpEnd)
		}
		if n.HopRange != "" && n.HopRange != "off" {
			if hr, herr := nodeconfig.ParseHopRange(n.HopRange); herr == nil && hr.Enabled() && first <= hr.End && last >= hr.Start {
				return fmt.Errorf("%w: carry_listen %s overlaps hop_range %s", ErrInvalidInput, n.CarryListen, hr)
			}
		}
		if n.CarryPassword == "" {
			return fmt.Errorf("%w: carry_listen requires carry_password", ErrInvalidInput)
		}
		if strings.ContainsAny(n.CarryPassword, "\r\n\x00") || n.CarryPassword != strings.TrimSpace(n.CarryPassword) {
			return fmt.Errorf("%w: carry_password contains invalid characters", ErrInvalidInput)
		}
	}

	if len(n.Also) > 0 {
		if n.Via != "" {
			return fmt.Errorf("%w: also is incompatible with via relay chain", ErrInvalidInput)
		}
		effTransport := n.Transport
		if effTransport == "" {
			if n.TCPPort > 0 && n.TCPPort == n.UDPPort {
				effTransport = "auto"
			} else {
				effTransport = "udp"
			}
		}
		if effTransport != "udp" && effTransport != "faketcp-auto" {
			return fmt.Errorf("%w: also is incompatible with transport %q", ErrInvalidInput, effTransport)
		}
		seen := make(map[netip.AddrPort]struct{}, len(n.Also))
		normalized := make([]string, 0, len(n.Also))
		for _, raw := range n.Also {
			if strings.TrimSpace(raw) == "" {
				continue
			}
			way, aerr := nodeconfig.ParseAlsoWay(raw)
			if aerr != nil {
				return fmt.Errorf("%w: %w", ErrInvalidInput, aerr)
			}
			if _, dup := seen[way]; dup {
				return fmt.Errorf("%w: duplicate also entry %q", ErrInvalidInput, raw)
			}
			seen[way] = struct{}{}
			if way.Port() == 0 {
				normalized = append(normalized, way.Addr().String())
			} else {
				normalized = append(normalized, way.String())
			}
		}
		n.Also = normalized
	}

	n.TunCIDR = strings.TrimSpace(n.TunCIDR)
	if n.TunCIDR == "" {
		n.TunCIDR = nodeconfig.DefaultTunCIDR
	}
	if pfx, err := netip.ParsePrefix(n.TunCIDR); err != nil || !pfx.Addr().Is4() || pfx.Bits() < 8 || pfx.Bits() > 30 || pfx.Addr() == pfx.Masked().Addr() {
		return fmt.Errorf("%w: invalid tun_cidr %q", ErrInvalidInput, n.TunCIDR)
	}
	n.TunCIDR6 = strings.TrimSpace(n.TunCIDR6)
	if n.TunCIDR6 != "" {
		if pfx, err := netip.ParsePrefix(n.TunCIDR6); err != nil || !pfx.Addr().Is6() || pfx.Bits() < 48 || pfx.Bits() > 120 || pfx.Addr() == pfx.Masked().Addr() {
			return fmt.Errorf("%w: invalid tun_cidr6 %q", ErrInvalidInput, n.TunCIDR6)
		}
	}

	n.DeployMode = strings.ToLower(strings.TrimSpace(n.DeployMode))
	if n.DeployMode == "" {
		n.DeployMode = nodeconfig.DeployModeSystemd
	}
	switch n.DeployMode {
	case nodeconfig.DeployModeSystemd, nodeconfig.DeployModeDocker:
	default:
		return fmt.Errorf("%w: unsupported deploy_mode %q", ErrInvalidInput, n.DeployMode)
	}

	return ValidateSSHConfig(n.SSH)
}

func ValidateLookTransport(look, transport string) error {
	switch look {
	case "":
		return nil
	case "quic":
		if transport == "udp" || transport == "auto" || transport == "faketcp-auto" {
			return nil
		}
		return fmt.Errorf("%w: look=quic is incompatible with transport %q", ErrInvalidInput, transport)
	case "tls":
		if transport == "faketcp" {
			return nil
		}
		return fmt.Errorf("%w: look=tls is incompatible with transport %q", ErrInvalidInput, transport)
	default:
		return fmt.Errorf("%w: unsupported look %q", ErrInvalidInput, look)
	}
}

func (u *User) NormalizeAndValidate() error {
	u.Name = strings.TrimSpace(u.Name)
	if err := peers.ValidateName(u.Name); err != nil {
		return fmt.Errorf("%w: %w", ErrInvalidInput, err)
	}
	if strings.TrimSpace(u.Password) == "" {
		return fmt.Errorf("%w: user %q password must not be empty", ErrInvalidInput, u.Name)
	}
	if u.Password != strings.TrimSpace(u.Password) || strings.ContainsAny(u.Password, "\r\n\x00") {
		return fmt.Errorf("%w: user %q password contains invalid characters", ErrInvalidInput, u.Name)
	}
	if strings.ContainsAny(u.RefuseReason, "\r\n\x00") {
		return fmt.Errorf("%w: user %q refuse_reason contains control characters", ErrInvalidInput, u.Name)
	}
	tags, err := NormalizeTags(u.NodeTags)
	if err != nil {
		return err
	}
	u.NodeTags = tags

	u.To = strings.TrimSpace(u.To)
	if u.To != "" {
		if err := nodeconfig.ValidateMeshNodeName(u.To); err != nil {
			return fmt.Errorf("%w: user %q to: %w", ErrInvalidInput, u.Name, err)
		}
		if len(u.IPs) > 0 || u.StreamsOnly {
			return fmt.Errorf("%w: user %q cannot set ips or streams_only when to=%q is configured", ErrInvalidInput, u.Name, u.To)
		}
		return nil
	}

	if len(u.IPs) == 1 && strings.EqualFold(strings.TrimSpace(u.IPs[0]), "none") {
		u.StreamsOnly = true
		u.IPs = nil
	}

	if u.StreamsOnly {
		if len(u.IPs) > 0 {
			return fmt.Errorf("%w: user %q cannot set ips when streams_only is true", ErrInvalidInput, u.Name)
		}
		return nil
	}

	if len(u.IPs) > 0 {
		normalized := make([]string, 0, len(u.IPs))
		for _, raw := range u.IPs {
			_, norm, err := peers.ParseIPOrPrefix(raw)
			if err != nil {
				return fmt.Errorf("%w: user %q ip: %w", ErrInvalidInput, u.Name, err)
			}
			normalized = append(normalized, norm)
		}
		u.IPs = normalized
	}
	return nil
}

func (s *State) Validate() error {
	if s.Version <= 0 {
		return fmt.Errorf("%w: state version must be positive", ErrInvalidInput)
	}

	seenNodes := make(map[string]struct{}, len(s.Nodes))
	for i := range s.Nodes {
		if err := s.Nodes[i].NormalizeAndValidate(); err != nil {
			return fmt.Errorf("node[%d]: %w", i, err)
		}
		if _, dup := seenNodes[s.Nodes[i].ID]; dup {
			return fmt.Errorf("%w: duplicate node id %q", ErrAlreadyExists, s.Nodes[i].ID)
		}
		seenNodes[s.Nodes[i].ID] = struct{}{}
	}

	seenUsers := make(map[string]struct{}, len(s.Users))
	seenPasswords := make(map[string]string, len(s.Users))
	for i := range s.Users {
		if err := s.Users[i].NormalizeAndValidate(); err != nil {
			return fmt.Errorf("user[%d]: %w", i, err)
		}
		if _, dup := seenUsers[s.Users[i].Name]; dup {
			return fmt.Errorf("%w: duplicate user %q", ErrAlreadyExists, s.Users[i].Name)
		}
		seenUsers[s.Users[i].Name] = struct{}{}
		if other, dup := seenPasswords[s.Users[i].Password]; dup {
			return fmt.Errorf("%w: user %q shares password with %q", ErrConflict, s.Users[i].Name, other)
		}
		seenPasswords[s.Users[i].Password] = s.Users[i].Name
	}

	// Enforce tsubasa-tun 64-peer limit per managed node.
	for _, n := range s.Nodes {
		matched := 0
		for _, u := range s.Users {
			if u.MatchesNode(n) {
				matched++
			}
		}
		if matched > peers.MaxPeers {
			return fmt.Errorf("%w: node %q matches %d users (max %d)", ErrPeerLimit, n.ID, matched, peers.MaxPeers)
		}
	}

	seenAPITokens := make(map[string]struct{}, len(s.APITokens))
	for _, t := range s.APITokens {
		if err := ValidateTokenName(t.Name); err != nil {
			return err
		}
		if err := ValidateRole(t.Role); err != nil {
			return err
		}
		if t.ID == "" || t.SecretHash == "" {
			return fmt.Errorf("%w: api token missing id or secret_hash", ErrInvalidInput)
		}
		if _, dup := seenAPITokens[t.ID]; dup {
			return fmt.Errorf("%w: duplicate api token id %q", ErrAlreadyExists, t.ID)
		}
		seenAPITokens[t.ID] = struct{}{}
	}

	seenSubTokens := make(map[string]struct{}, len(s.SubTokens))
	for i := range s.SubTokens {
		t := &s.SubTokens[i]
		if err := ValidateTokenName(t.Name); err != nil {
			return err
		}
		if t.ID == "" || t.SecretHash == "" {
			return fmt.Errorf("%w: sub token missing id or secret_hash", ErrInvalidInput)
		}
		if _, dup := seenSubTokens[t.ID]; dup {
			return fmt.Errorf("%w: duplicate sub token id %q", ErrAlreadyExists, t.ID)
		}
		seenSubTokens[t.ID] = struct{}{}
		if _, ok := seenUsers[t.UserName]; !ok {
			return fmt.Errorf("%w: sub token %q references unknown user %q", ErrNotFound, t.ID, t.UserName)
		}
		tags, err := NormalizeTags(t.NodeTags)
		if err != nil {
			return err
		}
		t.NodeTags = tags
		if err := ValidateTransport(t.TransportOverride, true); err != nil {
			return err
		}
	}
	return nil
}
