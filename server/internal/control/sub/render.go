package sub

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net"
	"net/url"
	"slices"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type RenderOptions struct {
	NodeTags          []string
	TransportOverride string
	Base64            bool
}

type RenderedLink struct {
	NodeID    string `json:"node_id"`
	NodeName  string `json:"node_name"`
	Region    string `json:"region,omitempty"`
	Transport string `json:"transport"`
	URI       string `json:"uri"`
}

type RenderedSubscription struct {
	UserName    string         `json:"user_name"`
	Links       []RenderedLink `json:"links"`
	Body        []byte         `json:"-"`
	ContentType string         `json:"-"`
	ETag        string         `json:"etag"`
}

// BuildNodeURI builds a standard tsubasa:// share URI compatible with core/outbound/tsubasa.ParseURI.
func BuildNodeURI(n model.Node, user model.User, transportOverride string) (RenderedLink, error) {
	if strings.TrimSpace(user.Password) == "" {
		return RenderedLink{}, fmt.Errorf("%w: user %q has empty password", model.ErrInvalidInput, user.Name)
	}
	effectiveTransport := strings.ToLower(strings.TrimSpace(transportOverride))
	if effectiveTransport == "" {
		effectiveTransport = strings.ToLower(strings.TrimSpace(n.Transport))
	}

	// Reuse server/internal/node/link.Build for standard udp/tcp/auto nodes without look/via overrides
	// so tsubasax-node, tsubasax-control, and tsubasax-ctl produce identical URIs.
	if n.Look == "" && n.Via == "" && (effectiveTransport == "" || effectiveTransport == "udp" || effectiveTransport == "tcp" || effectiveTransport == "auto") {
		cfg := toNodeConfig(n)
		sh, err := link.Build(cfg, peers.Peer{Name: nodeconfig.DefaultPeerName, Password: user.Password}, effectiveTransport)
		if err != nil {
			return RenderedLink{}, fmt.Errorf("build link for node %q: %w", n.ID, err)
		}
		return RenderedLink{
			NodeID:    n.ID,
			NodeName:  n.Name,
			Region:    n.Region,
			Transport: sh.Transport,
			URI:       sh.URI,
		}, nil
	}

	return buildExtendedURI(n, user, effectiveTransport)
}

func toNodeConfig(n model.Node) nodeconfig.NodeConfig {
	cfg := nodeconfig.DefaultNodeConfig()
	cfg.NodeName = n.Name
	cfg.PublicHost = n.PublicHost
	cfg.SNI = n.SNI
	cfg.UDPPort = n.UDPPort
	cfg.UDPPortEnd = n.UDPPortEnd
	cfg.TCPPort = n.TCPPort
	if n.HopRange != "" {
		if hr, err := nodeconfig.ParseHopRange(n.HopRange); err == nil {
			cfg.HopRange = hr
		}
	} else {
		cfg.HopRange = nodeconfig.HopRange{}
	}
	cfg.TunCIDR = n.EffectiveTunCIDR()
	cfg.TunCIDR6 = n.TunCIDR6
	cfg.Obfs = n.Obfs
	cfg.ObfsPrefix = n.ObfsPrefix
	cfg.TLSMode = n.TLSMode
	cfg.TLSPin = n.TLSPin
	cfg.DeployMode = n.EffectiveDeployMode()
	if cfg.TLSMode == nodeconfig.TLSModeACME && cfg.Domain == "" {
		if cfg.SNI != "" {
			cfg.Domain = cfg.SNI
		} else {
			cfg.Domain = cfg.PublicHost
		}
	}
	return cfg
}

func buildExtendedURI(n model.Node, user model.User, transport string) (RenderedLink, error) {
	if transport == "" {
		if n.Via == "" && n.TCPPort > 0 && n.TCPPort == n.UDPPort {
			transport = "auto"
		} else {
			transport = "udp"
		}
	}
	if err := model.ValidateTransport(transport, false); err != nil {
		return RenderedLink{}, err
	}
	if n.Via != "" && (transport == "tcp" || transport == "auto") {
		return RenderedLink{}, fmt.Errorf("%w: via relay chain is incompatible with transport %q", model.ErrInvalidInput, transport)
	}
	if err := model.ValidateLookTransport(n.Look, transport); err != nil {
		return RenderedLink{}, err
	}

	var port uint16
	switch transport {
	case "udp", "faketcp":
		port = n.UDPPort
	case "tcp":
		if n.TCPPort == 0 {
			return RenderedLink{}, fmt.Errorf("%w: node %q tcp_port is disabled", model.ErrInvalidInput, n.ID)
		}
		port = n.TCPPort
	case "auto", "faketcp-auto":
		if n.TCPPort == 0 {
			return RenderedLink{}, fmt.Errorf("%w: node %q tcp_port is disabled", model.ErrInvalidInput, n.ID)
		}
		if n.TCPPort != n.UDPPort {
			return RenderedLink{}, fmt.Errorf("%w: node %q transport %q requires matching udp_port and tcp_port", model.ErrInvalidInput, n.ID, transport)
		}
		port = n.UDPPort
	}

	q := url.Values{}
	if transport != "udp" {
		q.Set("transport", transport)
	}
	if n.Obfs {
		if n.ObfsPrefix == "none" {
			q.Set("obfs", "random")
		} else {
			q.Set("obfs", "tls")
		}
	}
	usesTLS := (transport == "auto" || transport == "tcp" || transport == "faketcp-auto") && n.TCPPort > 0 && n.TLSMode != nodeconfig.TLSModeNone
	if usesTLS || n.Look != "" {
		sni := n.SNI
		if sni == "" && net.ParseIP(n.PublicHost) == nil {
			sni = n.PublicHost
		}
		if sni == "" && usesTLS {
			sni = nodeconfig.DefaultSelfSignedSNI
		}
		if sni != "" {
			q.Set("sni", sni)
		}
		if usesTLS && n.TLSMode == nodeconfig.TLSModeSelfSigned && n.TLSPin != "" && n.Look == "" {
			q.Set("pin", n.TLSPin)
		}
	}
	if n.Look != "" {
		q.Set("look", n.Look)
	}
	if n.Via != "" {
		q.Set("via", n.Via)
	}

	u := url.URL{
		Scheme:   "tsubasa",
		User:     url.User(user.Password),
		Host:     net.JoinHostPort(n.PublicHost, strconv.Itoa(int(port))),
		RawQuery: q.Encode(),
		Fragment: n.Name,
	}
	return RenderedLink{
		NodeID:    n.ID,
		NodeName:  n.Name,
		Region:    n.Region,
		Transport: transport,
		URI:       u.String(),
	}, nil
}

func Render(nodes []model.Node, user model.User, opts RenderOptions) (RenderedSubscription, error) {
	if !user.Enabled {
		return RenderedSubscription{}, fmt.Errorf("%w: user %q is disabled", model.ErrForbidden, user.Name)
	}

	sortedNodes := make([]model.Node, 0, len(nodes))
	for _, n := range nodes {
		if !n.Enabled {
			continue
		}
		if !user.MatchesNode(n) {
			continue
		}
		if len(opts.NodeTags) > 0 && !matchesAnyTag(n.Tags, opts.NodeTags) {
			continue
		}
		sortedNodes = append(sortedNodes, n)
	}
	slices.SortFunc(sortedNodes, func(a, b model.Node) int {
		if c := strings.Compare(a.ID, b.ID); c != 0 {
			return c
		}
		return strings.Compare(a.Name, b.Name)
	})

	links := make([]RenderedLink, 0, len(sortedNodes))
	lines := make([]string, 0, len(sortedNodes))
	for _, n := range sortedNodes {
		rl, err := BuildNodeURI(n, user, opts.TransportOverride)
		if err != nil {
			return RenderedSubscription{}, err
		}
		links = append(links, rl)
		lines = append(lines, rl.URI)
	}

	plain := ""
	if len(lines) > 0 {
		plain = strings.Join(lines, "\n") + "\n"
	}

	body := []byte(plain)
	contentType := "text/plain; charset=utf-8"
	if opts.Base64 {
		body = []byte(base64.StdEncoding.EncodeToString(body))
	}

	sum := sha256.Sum256(body)
	etag := `"` + hex.EncodeToString(sum[:16]) + `"`

	return RenderedSubscription{
		UserName:    user.Name,
		Links:       links,
		Body:        body,
		ContentType: contentType,
		ETag:        etag,
	}, nil
}

func matchesAnyTag(nodeTags, filterTags []string) bool {
	for _, f := range filterTags {
		if slices.Contains(nodeTags, f) {
			return true
		}
	}
	return false
}
