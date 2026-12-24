package link_test

import (
	"net/url"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

func TestBuildShareLinkSelfSignedAndACME(t *testing.T) {
	pin := strings.Repeat("ab", 32)
	peer := peers.Peer{Name: "laptop", Password: "secret-password-value", IPs: []string{"10.9.0.2"}}

	t.Run("self-signed includes sni and sha256 pin for auto transport", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "Tokyo-01"
		cfg.PublicHost = "203.0.113.10"
		cfg.TLSMode = config.TLSModeSelfSigned
		cfg.TLSPin = pin

		got, err := link.Build(cfg, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "auto", got.Transport)
		assert.Equal(t, pin, got.TLSPin)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "tsubasa", u.Scheme)
		assert.Equal(t, "203.0.113.10:443", u.Host)
		assert.Equal(t, "secret-password-value", u.User.Username())
		assert.Equal(t, "auto", u.Query().Get("transport"))
		assert.Equal(t, "tls", u.Query().Get("obfs"))
		assert.Equal(t, config.DefaultSelfSignedSNI, u.Query().Get("sni"))
		assert.Equal(t, pin, u.Query().Get("pin"))
		assert.Equal(t, "Tokyo-01-laptop", u.Fragment)
	})

	t.Run("acme domain omits pin and uses domain sni", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "SG-01"
		cfg.PublicHost = "edge.example.com"
		cfg.Domain = "edge.example.com"
		cfg.TLSMode = config.TLSModeACME
		cfg.TLSPin = pin

		defaultPeer := peers.Peer{Name: config.DefaultPeerName, Password: "pw", IPs: []string{"10.9.0.2"}}
		got, err := link.Build(cfg, defaultPeer, "")
		require.NoError(t, err)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "edge.example.com:443", u.Host)
		assert.Equal(t, "edge.example.com", u.Query().Get("sni"))
		assert.Empty(t, u.Query().Get("pin"))
		assert.Equal(t, "SG-01", u.Fragment)
	})

	t.Run("ipv6 host formatted with brackets and udp override omits tls params", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "2001:db8::1"
		cfg.TLSPin = pin

		got, err := link.Build(cfg, peer, "udp")
		require.NoError(t, err)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "[2001:db8::1]:443", u.Host)
		assert.Empty(t, u.Query().Get("transport"))
		assert.Empty(t, u.Query().Get("sni"))
		assert.Empty(t, u.Query().Get("pin"))
	})
}
