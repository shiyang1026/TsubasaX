package sub

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"log/slog"
	"slices"
	"strings"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type RenderOptions struct {
	NodeTags          []string
	TransportOverride string
	Base64            bool
	DisableUserInfo   bool
	Logger            *slog.Logger
}

type RenderedLink struct {
	NodeID    string `json:"node_id"`
	NodeName  string `json:"node_name"`
	Region    string `json:"region,omitempty"`
	Transport string `json:"transport"`
	IP        string `json:"ip,omitempty"`
	URI       string `json:"uri"`
}

type RenderedSubscription struct {
	UserName       string         `json:"user_name"`
	Links          []RenderedLink `json:"links"`
	Body           []byte         `json:"-"`
	ContentType    string         `json:"-"`
	ETag           string         `json:"etag"`
	UserInfoHeader string         `json:"userinfo_header,omitempty"`
}

// BuildNodeURI builds a standard tsubasa:// share URI compatible with core/outbound/tsubasa.ParseURI
// by delegating to server/internal/node/link.BuildWithOptions so tsubasax-node, tsubasax-control,
// and tsubasax-ctl share a single URI renderer.
func BuildNodeURI(n model.Node, user model.User, transportOverride string) (RenderedLink, error) {
	return buildNodeURIWithLogger(n, user, transportOverride, slog.Default())
}

func buildNodeURIWithLogger(n model.Node, user model.User, transportOverride string, logger *slog.Logger) (RenderedLink, error) {
	if logger == nil {
		logger = slog.Default()
	}
	if strings.TrimSpace(user.Password) == "" {
		logger.Warn("rejected node URI build due to empty user password",
			logging.KeyEvent, "subscription_node_link_failed",
			"node_id", n.ID,
			"user", user.Name,
			"reason", "empty_password",
		)
		return RenderedLink{}, fmt.Errorf("%w: user %q has empty password", model.ErrInvalidInput, user.Name)
	}
	effectiveTransport := strings.ToLower(strings.TrimSpace(transportOverride))
	if effectiveTransport == "" {
		effectiveTransport = strings.ToLower(strings.TrimSpace(n.Transport))
	}
	if err := model.ValidateTransport(effectiveTransport, true); err != nil {
		logger.Warn("rejected node URI build due to invalid transport",
			logging.KeyEvent, "subscription_node_link_failed",
			"node_id", n.ID,
			"user", user.Name,
			"transport", effectiveTransport,
			logging.KeyErr, err,
		)
		return RenderedLink{}, err
	}

	cfg := toNodeConfig(n)
	sh, err := link.BuildWithOptions(cfg, peers.Peer{
		Name:        nodeconfig.DefaultPeerName,
		Password:    user.Password,
		IPs:         user.IPs,
		StreamsOnly: user.StreamsOnly,
		To:          user.To,
	}, link.BuildOptions{
		Transport: effectiveTransport,
		Via:       n.Via,
		Also:      n.Also,
		PeerIPs:   user.IPs,
		Logger:    logger,
	})
	if err != nil {
		logger.Warn("failed to build node share URI",
			logging.KeyEvent, "subscription_node_link_failed",
			"node_id", n.ID,
			"user", user.Name,
			"transport", effectiveTransport,
			logging.KeyErr, err,
		)
		return RenderedLink{}, fmt.Errorf("%w: build link for node %q: %w", model.ErrInvalidInput, n.ID, err)
	}
	return RenderedLink{
		NodeID:    n.ID,
		NodeName:  n.Name,
		Region:    n.Region,
		Transport: sh.Transport,
		IP:        sh.IP,
		URI:       sh.URI,
	}, nil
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
	cfg.WireTransport = n.EffectiveWireTransport()
	cfg.Look = n.Look
	cfg.LookSite = n.LookSite
	cfg.CarryListen = n.CarryListen
	cfg.CarryPassword = n.CarryPassword
	cfg.ClientToClient = n.ClientToClient
	cfg.NoTailRepair = n.NoTailRepair
	cfg.Also = slices.Clone(n.Also)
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

func Render(nodes []model.Node, user model.User, opts RenderOptions) (RenderedSubscription, error) {
	logger := opts.Logger
	if logger == nil {
		logger = slog.Default()
	}
	if !user.Enabled {
		logger.Warn("subscription render rejected for disabled user",
			logging.KeyEvent, "subscription_render_rejected",
			"user", user.Name,
			"reason", "user_disabled",
		)
		return RenderedSubscription{}, fmt.Errorf("%w: user %q is disabled", model.ErrForbidden, user.Name)
	}
	if strings.TrimSpace(user.To) != "" {
		logger.Warn("subscription render rejected for mesh relay user",
			logging.KeyEvent, "subscription_render_rejected",
			"user", user.Name,
			"to", strings.TrimSpace(user.To),
			"reason", "mesh_relay_user",
		)
		return RenderedSubscription{}, fmt.Errorf("%w: user %q forwards to mesh node %q; issue share links from the destination node with --via-server and --via-password", model.ErrInvalidInput, user.Name, strings.TrimSpace(user.To))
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
		rl, err := buildNodeURIWithLogger(n, user, opts.TransportOverride, logger)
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

	var userInfo string
	if !opts.DisableUserInfo {
		userInfo = user.SubscriptionUserInfoHeader()
	}

	logger.Info("subscription rendered",
		logging.KeyEvent, "subscription_rendered",
		"user", user.Name,
		"node_count", len(links),
		"base64", opts.Base64,
		"has_userinfo", userInfo != "",
	)

	return RenderedSubscription{
		UserName:       user.Name,
		Links:          links,
		Body:           body,
		ContentType:    contentType,
		ETag:           etag,
		UserInfoHeader: userInfo,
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
