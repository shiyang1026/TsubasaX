package link

import (
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type ShareLink struct {
	PeerName  string `json:"peer_name"`
	NodeName  string `json:"node_name"`
	URI       string `json:"uri"`
	Transport string `json:"transport"`
	SNI       string `json:"sni,omitempty"`
	TLSMode   string `json:"tls_mode"`
	TLSPin    string `json:"tls_pin,omitempty"`
	HopRange  string `json:"hop_range,omitempty"`
}

func Build(cfg config.NodeConfig, peer peers.Peer, transportOverride string) (ShareLink, error) {
	if err := cfg.Validate(); err != nil {
		return ShareLink{}, fmt.Errorf("validate node config: %w", err)
	}
	if strings.TrimSpace(peer.Password) == "" {
		return ShareLink{}, fmt.Errorf("peer %q has empty password", peer.Name)
	}

	transport := strings.ToLower(strings.TrimSpace(transportOverride))
	if transport == "" {
		if cfg.TCPPort > 0 && cfg.TCPPort == cfg.UDPPort {
			transport = "auto"
		} else {
			transport = "udp"
		}
	}

	var port uint16
	switch transport {
	case "udp":
		port = cfg.UDPPort
	case "tcp":
		if cfg.TCPPort == 0 {
			return ShareLink{}, fmt.Errorf("cannot build tcp link: tcp fallback port is disabled")
		}
		port = cfg.TCPPort
	case "auto":
		if cfg.TCPPort == 0 {
			return ShareLink{}, fmt.Errorf("cannot build auto link: tcp fallback port is disabled")
		}
		if cfg.TCPPort != cfg.UDPPort {
			return ShareLink{}, fmt.Errorf("auto link requires matching udp_port (%d) and tcp_port (%d)", cfg.UDPPort, cfg.TCPPort)
		}
		port = cfg.UDPPort
	default:
		return ShareLink{}, fmt.Errorf("unsupported transport %q (want auto, udp, or tcp)", transport)
	}

	frag := cfg.NodeName
	if peer.Name != "" && peer.Name != config.DefaultPeerName {
		frag = cfg.NodeName + "-" + peer.Name
	}

	q := url.Values{}
	if transport != "udp" {
		q.Set("transport", transport)
	}
	if cfg.Obfs {
		if cfg.ObfsPrefix == "none" {
			q.Set("obfs", "random")
		} else {
			q.Set("obfs", "tls")
		}
	}

	var sni, pin string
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
		HopRange:  cfg.HopRange.String(),
	}, nil
}
