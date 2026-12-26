package link

import (
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"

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
	Via       string   `json:"via,omitempty"`
	Also      []string `json:"also,omitempty"`
	HopRange  string   `json:"hop_range,omitempty"`
}

type BuildOptions struct {
	Transport string
	Via       string
	Also      []string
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

	var sni, pin string
	if look != "" {
		sni = cfg.LookServerName()
		if sni == "" {
			return ShareLink{}, fmt.Errorf("look=%s requires sni", look)
		}
		q.Set("look", look)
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

	return ShareLink{
		PeerName:  peer.Name,
		NodeName:  cfg.NodeName,
		URI:       u.String(),
		Transport: transport,
		SNI:       sni,
		TLSMode:   cfg.TLSMode,
		TLSPin:    pin,
		Look:      look,
		Via:       via,
		Also:      also,
		HopRange:  cfg.HopRange.String(),
	}, nil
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
