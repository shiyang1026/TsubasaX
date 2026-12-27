package link

import (
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type ShareLink struct {
	PeerName  string   `json:"peer_name"`
	NodeName  string   `json:"node_name"`
	URI       string   `json:"uri"`
	Transport string   `json:"transport"`
	SNI       string   `json:"sni,omitempty"`
	TLSMode   string   `json:"tls_mode"`
	TLSPin    string   `json:"tls_pin,omitempty"`
	Look      string   `json:"look,omitempty"`
	Hello     string   `json:"hello,omitempty"`
	IP        string   `json:"ip,omitempty"`
	Via       string   `json:"via,omitempty"`
	Also      []string `json:"also,omitempty"`
	HopRange  string   `json:"hop_range,omitempty"`
}

type BuildOptions struct {
	Transport string
	Via       string
	Also      []string
	PeerIPs   []string
	Logger    *slog.Logger
}

func Build(cfg config.NodeConfig, peer peers.Peer, transportOverride string) (ShareLink, error) {
	return BuildWithOptions(cfg, peer, BuildOptions{Transport: transportOverride})
}

func BuildWithOptions(cfg config.NodeConfig, peer peers.Peer, opts BuildOptions) (ShareLink, error) {
	if err := cfg.Validate(); err != nil {
		return ShareLink{}, fmt.Errorf("validate node config: %w", err)
	}
	if strings.TrimSpace(peer.Password) == "" {
		return ShareLink{}, fmt.Errorf("peer %q has empty password", peer.Name)
	}

	via := opts.Via
	if via != "" && (strings.ContainsAny(via, "\r\n\x00") || via != strings.TrimSpace(via)) {
		return ShareLink{}, fmt.Errorf("invalid via password")
	}

	rawAlso := opts.Also
	if len(rawAlso) == 0 {
		rawAlso = cfg.Also
	}
	also, err := canonicalizeAlso(rawAlso)
	if err != nil {
		return ShareLink{}, err
	}

	transport := strings.ToLower(strings.TrimSpace(opts.Transport))
	if transport == "" {
		switch cfg.EffectiveWireTransport() {
		case config.WireTransportFakeTCP:
			transport = "faketcp"
		case config.WireTransportAuto:
			transport = "faketcp-auto"
		default:
			if via == "" && cfg.TCPPort > 0 && cfg.TCPPort == cfg.UDPPort {
				transport = "auto"
			} else {
				transport = "udp"
			}
		}
	}

	var port uint16
	switch transport {
	case "udp":
		if via == "" && !cfg.WireUsesUDP() {
			return ShareLink{}, fmt.Errorf("cannot build udp link: server wire transport is %s", cfg.EffectiveWireTransport())
		}
		port = cfg.UDPPort
	case "faketcp":
		if via == "" && !cfg.WireUsesFakeTCP() {
			return ShareLink{}, fmt.Errorf("cannot build faketcp link: server wire transport is %s", cfg.EffectiveWireTransport())
		}
		port = cfg.UDPPort
	case "faketcp-auto":
		if via == "" && cfg.EffectiveWireTransport() != config.WireTransportAuto {
			return ShareLink{}, fmt.Errorf("cannot build faketcp-auto link: server wire transport is %s", cfg.EffectiveWireTransport())
		}
		port = cfg.UDPPort
	case "tcp":
		if via != "" {
			return ShareLink{}, fmt.Errorf("via relay chain is incompatible with transport %q", transport)
		}
		if cfg.TCPPort == 0 {
			return ShareLink{}, fmt.Errorf("cannot build tcp link: tcp fallback port is disabled")
		}
		port = cfg.TCPPort
	case "auto":
		if via != "" {
			return ShareLink{}, fmt.Errorf("via relay chain is incompatible with transport %q", transport)
		}
		if cfg.TCPPort == 0 {
			return ShareLink{}, fmt.Errorf("cannot build auto link: tcp fallback port is disabled")
		}
		if cfg.TCPPort != cfg.UDPPort {
			return ShareLink{}, fmt.Errorf("auto link requires matching udp_port (%d) and tcp_port (%d)", cfg.UDPPort, cfg.TCPPort)
		}
		if !cfg.WireUsesUDP() {
			return ShareLink{}, fmt.Errorf("cannot build auto link: server wire transport is %s", cfg.EffectiveWireTransport())
		}
		port = cfg.UDPPort
	default:
		return ShareLink{}, fmt.Errorf("unsupported transport %q (want auto, udp, tcp, faketcp, or faketcp-auto)", transport)
	}

	if len(also) > 0 {
		if via != "" {
			return ShareLink{}, fmt.Errorf("also is incompatible with via relay chain")
		}
		if transport != "udp" && transport != "faketcp-auto" {
			return ShareLink{}, fmt.Errorf("also requires transport udp or faketcp-auto (got %q)", transport)
		}
	}

	look := cfg.Look
	switch look {
	case "":
	case config.LookQUIC:
		if transport != "udp" && transport != "auto" && transport != "faketcp-auto" {
			return ShareLink{}, fmt.Errorf("look=quic is incompatible with transport %q", transport)
		}
	case config.LookTLS:
		if transport != "faketcp" {
			return ShareLink{}, fmt.Errorf("look=tls is incompatible with transport %q", transport)
		}
	default:
		return ShareLink{}, fmt.Errorf("unsupported look %q", look)
	}

	frag := cfg.NodeName
	if peer.Name != "" && peer.Name != config.DefaultPeerName {
		frag = cfg.NodeName + "-" + peer.Name
	}

	q := url.Values{}
	if transport != "udp" {
		q.Set("transport", transport)
	}

	var sni, pin, hello string
	if look != "" {
		sni = cfg.LookServerName()
		if sni == "" {
			return ShareLink{}, fmt.Errorf("look=%s requires sni", look)
		}
		hello = "browser"
		q.Set("look", look)
		q.Set("hello", hello)
		q.Set("sni", sni)
	} else {
		if cfg.Obfs {
			if cfg.ObfsPrefix == "none" {
				q.Set("obfs", "random")
			} else {
				q.Set("obfs", "tls")
			}
		}
		usesTLS := (transport == "auto" || transport == "tcp") && cfg.TCPPort > 0 && cfg.TLSMode != config.TLSModeNone
		if usesTLS {
			sni = cfg.EffectiveSNI()
			if sni != "" {
				q.Set("sni", sni)
			}
			if cfg.TLSMode == config.TLSModeSelfSigned && cfg.TLSPin != "" {
				pin = cfg.TLSPin
				q.Set("pin", pin)
			}
		}
	}

	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}

	rawPeerIPs := opts.PeerIPs
	if len(rawPeerIPs) == 0 {
		rawPeerIPs = peer.IPs
	}
	ipParam := resolvePeerIPParam(cfg, peer.Name, rawPeerIPs, logger)
	if ipParam != "" {
		q.Set("ip", ipParam)
	}

	if via != "" {
		q.Set("via", via)
	}
	if len(also) > 0 {
		q.Set("also", strings.Join(also, ","))
	}

	u := url.URL{
		Scheme:   "tsubasa",
		User:     url.User(peer.Password),
		Host:     net.JoinHostPort(cfg.PublicHost, strconv.Itoa(int(port))),
		RawQuery: q.Encode(),
		Fragment: frag,
	}

	logger.Info("share link built",
		logging.KeyEvent, "share_link_built",
		"node", cfg.NodeName,
		"peer", peer.Name,
		"transport", transport,
		"look", look,
		"hello", hello,
		"ip", ipParam,
		"has_via", via != "",
		"also_count", len(also),
	)

	return ShareLink{
		PeerName:  peer.Name,
		NodeName:  cfg.NodeName,
		URI:       u.String(),
		Transport: transport,
		SNI:       sni,
		TLSMode:   cfg.TLSMode,
		TLSPin:    pin,
		Look:      look,
		Hello:     hello,
		IP:        ipParam,
		Via:       via,
		Also:      also,
		HopRange:  cfg.HopRange.String(),
	}, nil
}

// resolvePeerIPParam formats up to one IPv4 and one IPv6 peer tunnel address
// (matching upstream cmd/tsubasa-tun/link.go) using the server's TUN subnet masks.
func resolvePeerIPParam(cfg config.NodeConfig, peerName string, rawIPs []string, logger *slog.Logger) string {
	if len(rawIPs) == 0 {
		return ""
	}
	srvV4, _ := netip.ParsePrefix(strings.TrimSpace(cfg.TunCIDR))
	var srvV6 netip.Prefix
	if strings.TrimSpace(cfg.TunCIDR6) != "" {
		srvV6, _ = netip.ParsePrefix(strings.TrimSpace(cfg.TunCIDR6))
	}

	var picked [2]string
	for _, raw := range rawIPs {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		var (
			addr          netip.Addr
			networkSubnet bool
		)
		if pfx, err := netip.ParsePrefix(trimmed); err == nil {
			addr = pfx.Addr()
			networkSubnet = !pfx.IsSingleIP() && pfx == pfx.Masked()
		} else if parsedAddr, aerr := netip.ParseAddr(trimmed); aerr == nil {
			addr = parsedAddr
		} else {
			logger.Warn("skipped invalid peer IP while building share link",
				logging.KeyEvent, "peer_ip_skipped",
				"node", cfg.NodeName,
				"peer", peerName,
				"raw_ip", trimmed,
				"reason", "invalid_ip_or_cidr",
			)
			continue
		}
		if addr.Zone() != "" {
			logger.Warn("skipped zoned peer IP while building share link",
				logging.KeyEvent, "peer_ip_skipped",
				"node", cfg.NodeName,
				"peer", peerName,
				"raw_ip", trimmed,
				"reason", "zoned_address",
			)
			continue
		}
		addr = addr.Unmap()

		slot := 0
		srvPfx := srvV4
		if addr.Is6() {
			slot = 1
			srvPfx = srvV6
		}
		if picked[slot] != "" {
			continue
		}
		if !srvPfx.IsValid() {
			logger.Warn("skipped peer IPv6 address because server tun_cidr6 is disabled",
				logging.KeyEvent, "peer_ip_skipped",
				"node", cfg.NodeName,
				"peer", peerName,
				"raw_ip", trimmed,
				"reason", "server_tun_cidr6_disabled",
			)
			continue
		}
		hostAddr := addr
		if networkSubnet {
			hostAddr = hostAddr.Next()
		}
		if !hostAddr.IsValid() {
			logger.Warn("skipped unusable peer IP while building share link",
				logging.KeyEvent, "peer_ip_skipped",
				"node", cfg.NodeName,
				"peer", peerName,
				"raw_ip", trimmed,
				"reason", "unusable_host_address",
			)
			continue
		}
		picked[slot] = netip.PrefixFrom(hostAddr, srvPfx.Bits()).String()
	}

	switch {
	case picked[0] != "" && picked[1] != "":
		return picked[0] + "," + picked[1]
	case picked[0] != "":
		return picked[0]
	default:
		return picked[1]
	}
}

func canonicalizeAlso(entries []string) ([]string, error) {
	if len(entries) == 0 {
		return nil, nil
	}
	seen := make(map[netip.AddrPort]struct{}, len(entries))
	out := make([]string, 0, len(entries))
	for _, raw := range entries {
		if strings.TrimSpace(raw) == "" {
			continue
		}
		way, err := config.ParseAlsoWay(raw)
		if err != nil {
			return nil, err
		}
		if _, dup := seen[way]; dup {
			return nil, fmt.Errorf("duplicate also entry %q", raw)
		}
		seen[way] = struct{}{}
		if way.Port() == 0 {
			out = append(out, way.Addr().String())
		} else {
			out = append(out, way.String())
		}
	}
	return out, nil
}
