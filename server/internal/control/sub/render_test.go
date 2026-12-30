package sub

import (
	"bytes"
	"encoding/base64"
	"log/slog"
	"net/url"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

func TestRenderPlainBase64FilterAndETag(t *testing.T) {
	pin := strings.Repeat("a", 64)
	nodes := []model.Node{
		{
			ID:         "us-la-1",
			Name:       "US-LA",
			Region:     "us-west",
			Tags:       []string{"us"},
			Enabled:    true,
			PublicHost: "203.0.113.20",
			UDPPort:    443,
			TCPPort:    443,
			TLSMode:    nodeconfig.TLSModeSelfSigned,
			TLSPin:     pin,
			SNI:        "la.tsubasax.local",
			Obfs:       true,
		},
		{
			ID:         "jp-tokyo-1",
			Name:       "JP-Tokyo",
			Region:     "ap-northeast",
			Tags:       []string{"asia", "fast"},
			Enabled:    true,
			PublicHost: "jp1.example.com",
			UDPPort:    443,
			TCPPort:    443,
			TLSMode:    nodeconfig.TLSModeACME,
			SNI:        "jp1.example.com",
			Obfs:       true,
		},
		{
			ID:         "disabled-node",
			Name:       "Disabled",
			Tags:       []string{"asia"},
			Enabled:    false,
			PublicHost: "off.example.com",
			UDPPort:    443,
			TLSMode:    nodeconfig.TLSModeNone,
		},
	}

	user := model.User{
		Name:     "alice",
		Password: "secret-password-value",
		Enabled:  true,
	}

	plain, err := Render(nodes, user, RenderOptions{})
	require.NoError(t, err)
	require.Len(t, plain.Links, 2)
	// Sorted deterministically by node ID.
	require.Equal(t, "jp-tokyo-1", plain.Links[0].NodeID)
	require.Equal(t, "us-la-1", plain.Links[1].NodeID)
	require.NotEmpty(t, plain.ETag)

	lines := strings.Split(strings.TrimSpace(string(plain.Body)), "\n")
	require.Len(t, lines, 2)

	// Verify URI format strictly matches core/outbound/tsubasa.ParseURI expectations.
	u0, err := url.Parse(lines[0])
	require.NoError(t, err)
	require.Equal(t, "tsubasa", u0.Scheme)
	require.Equal(t, user.Password, u0.User.Username())
	require.Equal(t, "jp1.example.com:443", u0.Host)
	require.Equal(t, "auto", u0.Query().Get("transport"))
	require.Equal(t, "tls", u0.Query().Get("obfs"))
	require.Empty(t, u0.Query().Get("hello"))
	require.Equal(t, "jp1.example.com", u0.Query().Get("sni"))
	require.Empty(t, u0.Query().Get("pin"))
	require.Equal(t, "JP-Tokyo", u0.Fragment)

	u1, err := url.Parse(lines[1])
	require.NoError(t, err)
	require.Equal(t, pin, u1.Query().Get("pin"))
	require.Equal(t, "la.tsubasax.local", u1.Query().Get("sni"))
	require.Equal(t, "US-LA", u1.Fragment)

	// Base64 output decodes back to exact plain output.
	b64, err := Render(nodes, user, RenderOptions{Base64: true})
	require.NoError(t, err)
	decoded, err := base64.StdEncoding.DecodeString(string(b64.Body))
	require.NoError(t, err)
	require.Equal(t, string(plain.Body), string(decoded))

	// Tag filter narrows nodes cleanly.
	filtered, err := Render(nodes, user, RenderOptions{NodeTags: []string{"asia"}})
	require.NoError(t, err)
	require.Len(t, filtered.Links, 1)
	require.Equal(t, "jp-tokyo-1", filtered.Links[0].NodeID)
	require.NotEqual(t, plain.ETag, filtered.ETag)

	// Disabled user must be rejected.
	user.Enabled = false
	_, err = Render(nodes, user, RenderOptions{})
	require.ErrorIs(t, err, model.ErrForbidden)
}

func TestBuildNodeURIV312FakeTCPLookViaAndAlso(t *testing.T) {
	user := model.User{Name: "alice", Password: "user-pw", Enabled: true}

	t.Run("faketcp-auto with look=quic, look_site sni, and also", func(t *testing.T) {
		n := model.Node{
			ID:         "jp-1",
			Name:       "JP-1",
			Enabled:    true,
			PublicHost: "203.0.113.10",
			UDPPort:    443,
			TCPPort:    0,
			TLSMode:    nodeconfig.TLSModeNone,
			Transport:  "faketcp-auto",
			Look:       "quic",
			LookSite:   "www.cloudflare.com:443",
			Also:       []string{"2001:db8::1", "198.51.100.2:8443"},
		}
		rl, err := BuildNodeURI(n, user, "")
		require.NoError(t, err)
		require.Equal(t, "faketcp-auto", rl.Transport)

		u, err := url.Parse(rl.URI)
		require.NoError(t, err)
		require.Equal(t, "203.0.113.10:443", u.Host)
		require.Equal(t, "faketcp-auto", u.Query().Get("transport"))
		require.Equal(t, "quic", u.Query().Get("look"))
		require.Equal(t, "browser", u.Query().Get("hello"))
		require.Equal(t, "www.cloudflare.com", u.Query().Get("sni"))
		require.Equal(t, "2001:db8::1,198.51.100.2:8443", u.Query().Get("also"))
		require.Empty(t, u.Query().Get("pin"))
	})

	t.Run("faketcp with look=tls and via relay chain", func(t *testing.T) {
		n := model.Node{
			ID:         "relay-1",
			Name:       "Relay-1",
			Enabled:    true,
			PublicHost: "203.0.113.20",
			UDPPort:    443,
			TCPPort:    0,
			TLSMode:    nodeconfig.TLSModeNone,
			Transport:  "faketcp",
			Look:       "tls",
			SNI:        "cdn.example.com",
			Via:        "hop1-secret",
		}
		rl, err := BuildNodeURI(n, user, "")
		require.NoError(t, err)
		require.Equal(t, "faketcp", rl.Transport)

		u, err := url.Parse(rl.URI)
		require.NoError(t, err)
		require.Equal(t, "faketcp", u.Query().Get("transport"))
		require.Equal(t, "tls", u.Query().Get("look"))
		require.Equal(t, "browser", u.Query().Get("hello"))
		require.Equal(t, "cdn.example.com", u.Query().Get("sni"))
		require.Equal(t, "hop1-secret", u.Query().Get("via"))
	})

	t.Run("look=quic without sni omits sni query parameter", func(t *testing.T) {
		n := model.Node{
			ID:         "quic-auto-site",
			Name:       "QUIC-Auto",
			Enabled:    true,
			PublicHost: "203.0.113.25",
			UDPPort:    443,
			TCPPort:    0,
			TLSMode:    nodeconfig.TLSModeNone,
			Transport:  "udp",
			Look:       "quic",
		}
		rl, err := BuildNodeURI(n, user, "")
		require.NoError(t, err)
		u, err := url.Parse(rl.URI)
		require.NoError(t, err)
		require.Equal(t, "quic", u.Query().Get("look"))
		require.Equal(t, "browser", u.Query().Get("hello"))
		require.False(t, u.Query().Has("sni"))
	})
}

func TestRenderUserPeerIPsAndStructuredLogging(t *testing.T) {
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

	nodes := []model.Node{
		{
			ID:         "dual-1",
			Name:       "Dual-1",
			Enabled:    true,
			PublicHost: "dual.example.com",
			UDPPort:    443,
			TCPPort:    0,
			TLSMode:    nodeconfig.TLSModeNone,
			TunCIDR:    "10.9.0.1/24",
			TunCIDR6:   "fd09::1/64",
			Obfs:       true,
		},
		{
			ID:         "v4-only",
			Name:       "V4-Only",
			Enabled:    true,
			PublicHost: "v4.example.com",
			UDPPort:    443,
			TCPPort:    0,
			TLSMode:    nodeconfig.TLSModeNone,
			TunCIDR:    "10.10.0.1/24",
			Obfs:       true,
		},
	}

	user := model.User{
		Name:     "alice",
		Password: "secret-sub-user-pw",
		Enabled:  true,
		IPs:      []string{"not-valid", "10.9.0.5", "fd09::5"},
	}

	rendered, err := Render(nodes, user, RenderOptions{Logger: logger})
	require.NoError(t, err)
	require.Len(t, rendered.Links, 2)

	// dual-1 emits dual-stack ip=10.9.0.5/24,fd09::5/64.
	require.Equal(t, "dual-1", rendered.Links[0].NodeID)
	require.Equal(t, "10.9.0.5/24,fd09::5/64", rendered.Links[0].IP)
	uDual, err := url.Parse(rendered.Links[0].URI)
	require.NoError(t, err)
	require.Equal(t, "10.9.0.5/24,fd09::5/64", uDual.Query().Get("ip"))

	// v4-only emits single IPv4 ip=10.9.0.5/24 and skips IPv6 with peer_ip_skipped.
	require.Equal(t, "v4-only", rendered.Links[1].NodeID)
	require.Equal(t, "10.9.0.5/24", rendered.Links[1].IP)
	uV4, err := url.Parse(rendered.Links[1].URI)
	require.NoError(t, err)
	require.Equal(t, "10.9.0.5/24", uV4.Query().Get("ip"))

	require.Contains(t, logBuf.String(), `"event":"peer_ip_skipped"`)
	require.Contains(t, logBuf.String(), `"event":"share_link_built"`)
	require.Contains(t, logBuf.String(), `"event":"subscription_rendered"`)
	require.NotContains(t, logBuf.String(), "secret-sub-user-pw")

	// User without bound IPs omits ip= cleanly.
	unbound := model.User{Name: "bob", Password: "bob-pw", Enabled: true}
	renderedUnbound, err := Render(nodes[:1], unbound, RenderOptions{Logger: logger})
	require.NoError(t, err)
	require.Empty(t, renderedUnbound.Links[0].IP)
	uUnbound, err := url.Parse(renderedUnbound.Links[0].URI)
	require.NoError(t, err)
	require.Empty(t, uUnbound.Query().Get("ip"))

	// Streams-only user renders normally without ip= query.
	streamUser := model.User{Name: "stream-u", Password: "stream-pw", StreamsOnly: true, Enabled: true}
	renderedStream, err := Render(nodes[:1], streamUser, RenderOptions{Logger: logger})
	require.NoError(t, err)
	require.Len(t, renderedStream.Links, 1)
	require.Empty(t, renderedStream.Links[0].IP)

	// Mesh relay user with to= cannot issue direct entry subscription links.
	relayUser := model.User{Name: "to-rome", Password: "relay-pw", To: "rome", Enabled: true}
	_, err = Render(nodes[:1], relayUser, RenderOptions{Logger: logger})
	require.ErrorIs(t, err, model.ErrInvalidInput)
	_, err = BuildNodeURI(nodes[0], relayUser, "")
	require.ErrorIs(t, err, model.ErrInvalidInput)
}
