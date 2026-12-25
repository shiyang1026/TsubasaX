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
