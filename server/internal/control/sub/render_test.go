package sub

import (
	"encoding/base64"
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
			ObfsPrefix: "tls",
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
			ObfsPrefix: "tls",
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
		require.Equal(t, "cdn.example.com", u.Query().Get("sni"))
		require.Equal(t, "hop1-secret", u.Query().Get("via"))
	})
}
