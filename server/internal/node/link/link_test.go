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

func TestBuildShareLinkV312OrchestrationParameters(t *testing.T) {
	peer := peers.Peer{Name: config.DefaultPeerName, Password: "user-secret", IPs: []string{"10.9.0.2"}}

	t.Run("server transport=auto emits faketcp-auto with look=quic, sni from look-site, and canonical also", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "JP-Auto"
		cfg.PublicHost = "203.0.113.20"
		cfg.UDPPort = 443
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportAuto
		cfg.Obfs = false
		cfg.Look = config.LookQUIC
		cfg.LookSite = "www.cloudflare.com:443"
		cfg.Also = []string{"2001:0db8::1", "198.51.100.9:8443"}

		got, err := link.Build(cfg, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "faketcp-auto", got.Transport)
		assert.Equal(t, "quic", got.Look)
		assert.Equal(t, "www.cloudflare.com", got.SNI)
		assert.Equal(t, []string{"2001:db8::1", "198.51.100.9:8443"}, got.Also)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "faketcp-auto", u.Query().Get("transport"))
		assert.Equal(t, "quic", u.Query().Get("look"))
		assert.Equal(t, "www.cloudflare.com", u.Query().Get("sni"))
		assert.Equal(t, "2001:db8::1,198.51.100.9:8443", u.Query().Get("also"))
		assert.Empty(t, u.Query().Get("obfs"))
		assert.Empty(t, u.Query().Get("pin"))

		// Explicit SNI takes precedence over look_site DNS host.
		cfg.SNI = "explicit.sni.example"
		gotExplicit, err := link.Build(cfg, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "explicit.sni.example", gotExplicit.SNI)
		uExplicit, err := url.Parse(gotExplicit.URI)
		require.NoError(t, err)
		assert.Equal(t, "explicit.sni.example", uExplicit.Query().Get("sni"))
	})

	t.Run("server transport=faketcp emits faketcp with look=tls", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "US-FakeTCP"
		cfg.PublicHost = "203.0.113.30"
		cfg.UDPPort = 443
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportFakeTCP
		cfg.Obfs = false
		cfg.Look = config.LookTLS
		cfg.SNI = "cdn.example.com"

		got, err := link.Build(cfg, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "faketcp", got.Transport)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "faketcp", u.Query().Get("transport"))
		assert.Equal(t, "tls", u.Query().Get("look"))
		assert.Equal(t, "cdn.example.com", u.Query().Get("sni"))
		assert.Empty(t, u.Query().Get("obfs"))

		// UDP link override must be rejected on a faketcp-only server.
		_, err = link.Build(cfg, peer, "udp")
		require.Error(t, err)
	})

	t.Run("via relay chain and incompatibility guards", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "Relay-1"
		cfg.PublicHost = "198.51.100.5"
		cfg.UDPPort = 15300
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone

		got, err := link.BuildWithOptions(cfg, peer, link.BuildOptions{
			Transport: "faketcp-auto",
			Via:       "relay-hop-pw",
		})
		require.NoError(t, err)
		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "faketcp-auto", u.Query().Get("transport"))
		assert.Equal(t, "relay-hop-pw", u.Query().Get("via"))

		// also + via is rejected.
		_, err = link.BuildWithOptions(cfg, peer, link.BuildOptions{
			Transport: "udp",
			Via:       "relay-hop-pw",
			Also:      []string{"2001:db8::2"},
		})
		require.Error(t, err)

		// also + faketcp is rejected.
		cfg.WireTransport = config.WireTransportFakeTCP
		_, err = link.BuildWithOptions(cfg, peer, link.BuildOptions{
			Transport: "faketcp",
			Also:      []string{"2001:db8::2"},
		})
		require.Error(t, err)
	})
}
