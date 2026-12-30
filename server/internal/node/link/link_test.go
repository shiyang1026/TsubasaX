package link_test

import (
	"bytes"
	"log/slog"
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
		assert.Empty(t, u.Query().Get("hello"))
		assert.Equal(t, "10.9.0.2/24", u.Query().Get("ip"))
		assert.Equal(t, "10.9.0.2/24", got.IP)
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
		assert.Equal(t, "browser", got.Hello)
		assert.Equal(t, "www.cloudflare.com", got.SNI)
		assert.Equal(t, []string{"2001:db8::1", "198.51.100.9:8443"}, got.Also)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "faketcp-auto", u.Query().Get("transport"))
		assert.Equal(t, "quic", u.Query().Get("look"))
		assert.Equal(t, "browser", u.Query().Get("hello"))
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
		assert.Equal(t, "browser", u.Query().Get("hello"))
		assert.Equal(t, "cdn.example.com", u.Query().Get("sni"))
		assert.Empty(t, u.Query().Get("obfs"))

		// UDP link override must be rejected on a faketcp-only server.
		_, err = link.Build(cfg, peer, "udp")
		require.Error(t, err)
	})

	t.Run("v313.33 look=quic and look=tls allow omitted sni for 16-site auto-selection", func(t *testing.T) {
		cfgQUIC := config.DefaultNodeConfig()
		cfgQUIC.NodeName = "JP-AutoSite"
		cfgQUIC.PublicHost = "203.0.113.31"
		cfgQUIC.UDPPort = 443
		cfgQUIC.TCPPort = 0
		cfgQUIC.TLSMode = config.TLSModeNone
		cfgQUIC.Obfs = false
		cfgQUIC.Look = config.LookQUIC

		gotQUIC, err := link.Build(cfgQUIC, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "quic", gotQUIC.Look)
		assert.Equal(t, "browser", gotQUIC.Hello)
		assert.Empty(t, gotQUIC.SNI)
		uQUIC, err := url.Parse(gotQUIC.URI)
		require.NoError(t, err)
		assert.Equal(t, "quic", uQUIC.Query().Get("look"))
		assert.Equal(t, "browser", uQUIC.Query().Get("hello"))
		assert.False(t, uQUIC.Query().Has("sni"))

		// Self-signed placeholder SNI must never leak into look=quic URI.
		cfgAutoSelf := config.DefaultNodeConfig()
		cfgAutoSelf.NodeName = "JP-AutoSelf"
		cfgAutoSelf.PublicHost = "203.0.113.32"
		cfgAutoSelf.UDPPort = 443
		cfgAutoSelf.TCPPort = 443
		cfgAutoSelf.TLSMode = config.TLSModeSelfSigned
		cfgAutoSelf.SNI = config.DefaultSelfSignedSNI
		cfgAutoSelf.Obfs = false
		cfgAutoSelf.Look = config.LookQUIC

		gotAutoSelf, err := link.Build(cfgAutoSelf, peer, "")
		require.NoError(t, err)
		assert.Empty(t, gotAutoSelf.SNI)
		uAutoSelf, err := url.Parse(gotAutoSelf.URI)
		require.NoError(t, err)
		assert.False(t, uAutoSelf.Query().Has("sni"))

		cfgTLS := config.DefaultNodeConfig()
		cfgTLS.NodeName = "US-FakeTLS-Auto"
		cfgTLS.PublicHost = "203.0.113.33"
		cfgTLS.UDPPort = 443
		cfgTLS.TCPPort = 0
		cfgTLS.TLSMode = config.TLSModeNone
		cfgTLS.WireTransport = config.WireTransportFakeTCP
		cfgTLS.Obfs = false
		cfgTLS.Look = config.LookTLS

		gotTLS, err := link.Build(cfgTLS, peer, "")
		require.NoError(t, err)
		assert.Equal(t, "tls", gotTLS.Look)
		assert.Empty(t, gotTLS.SNI)
		uTLS, err := url.Parse(gotTLS.URI)
		require.NoError(t, err)
		assert.Equal(t, "tls", uTLS.Query().Get("look"))
		assert.Equal(t, "browser", uTLS.Query().Get("hello"))
		assert.False(t, uTLS.Query().Has("sni"))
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

func TestBuildShareLinkPeerIPAndStructuredLogging(t *testing.T) {
	t.Run("single IPv4, masked subnet, dual-stack IPv4+IPv6, empty IPs, and invalid IP skipping", func(t *testing.T) {
		var logBuf bytes.Buffer
		logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

		cfg := config.DefaultNodeConfig()
		cfg.NodeName = "JP-Dual"
		cfg.PublicHost = "203.0.113.40"
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.TunCIDR = "10.9.0.1/24"
		cfg.TunCIDR6 = "fd09::1/64"

		// Dual-stack IPv4 + IPv6 via Peer.IPs.
		dualPeer := peers.Peer{
			Name:     "alice",
			Password: "super-secret-peer-pw",
			IPs:      []string{"10.9.0.5", "fd09::5"},
		}
		gotDual, err := link.BuildWithOptions(cfg, dualPeer, link.BuildOptions{Logger: logger})
		require.NoError(t, err)
		assert.Equal(t, "10.9.0.5/24,fd09::5/64", gotDual.IP)
		uDual, err := url.Parse(gotDual.URI)
		require.NoError(t, err)
		assert.Equal(t, "10.9.0.5/24,fd09::5/64", uDual.Query().Get("ip"))
		assert.Contains(t, logBuf.String(), `"event":"share_link_built"`)
		assert.NotContains(t, logBuf.String(), "super-secret-peer-pw")

		// Masked subnet picks first host address with server TUN prefix bits.
		gotSubnet, err := link.BuildWithOptions(cfg, peers.Peer{
			Name:     "subnet-user",
			Password: "pw-subnet",
			IPs:      []string{"10.9.0.16/28"},
		}, link.BuildOptions{Logger: logger})
		require.NoError(t, err)
		assert.Equal(t, "10.9.0.17/24", gotSubnet.IP)

		// Empty IPs omit ip= parameter.
		gotEmpty, err := link.BuildWithOptions(cfg, peers.Peer{
			Name:     "unbound",
			Password: "pw-empty",
		}, link.BuildOptions{Logger: logger})
		require.NoError(t, err)
		assert.Empty(t, gotEmpty.IP)
		uEmpty, err := url.Parse(gotEmpty.URI)
		require.NoError(t, err)
		assert.Empty(t, uEmpty.Query().Get("ip"))

		// Invalid IP entries and IPv6 when server TunCIDR6 is disabled are skipped with peer_ip_skipped warning.
		logBuf.Reset()
		cfgV4Only := cfg
		cfgV4Only.TunCIDR6 = ""
		gotSkipped, err := link.BuildWithOptions(cfgV4Only, peers.Peer{
			Name:     "mixed",
			Password: "pw-mixed-secret",
		}, link.BuildOptions{
			PeerIPs: []string{"not-an-ip", "fe80::1%eth0", "fd09::9", "10.9.0.9"},
			Logger:  logger,
		})
		require.NoError(t, err)
		assert.Equal(t, "10.9.0.9/24", gotSkipped.IP)
		assert.Contains(t, logBuf.String(), `"event":"peer_ip_skipped"`)
		assert.Contains(t, logBuf.String(), `"reason":"invalid_ip_or_cidr"`)
		assert.Contains(t, logBuf.String(), `"reason":"zoned_address"`)
		assert.Contains(t, logBuf.String(), `"reason":"server_tun_cidr6_disabled"`)
		assert.NotContains(t, logBuf.String(), "pw-mixed-secret")
	})
}

func TestBuildShareLinkMeshViaServerAndRelayPeer(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.NodeName = "Rome-Exit"
	cfg.PublicHost = "198.51.100.50"
	cfg.UDPPort = 443
	cfg.TCPPort = 0
	cfg.TLSMode = config.TLSModeNone
	cfg.Obfs = false
	cfg.Look = config.LookQUIC

	exitPeer := peers.Peer{
		Name:     "alice",
		Password: "exit-secret-password",
		IPs:      []string{"10.9.0.2"},
	}

	t.Run("via-server overrides URI host with entry node while keeping exit password and via query", func(t *testing.T) {
		var logBuf bytes.Buffer
		logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

		got, err := link.BuildWithOptions(cfg, exitPeer, link.BuildOptions{
			Via:       "entry-relay-secret",
			ViaServer: "203.0.113.8:8443",
			Logger:    logger,
		})
		require.NoError(t, err)
		assert.Equal(t, "203.0.113.8:8443", got.ViaServer)

		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "exit-secret-password", u.User.Username())
		assert.Equal(t, "203.0.113.8:8443", u.Host)
		assert.Equal(t, "entry-relay-secret", u.Query().Get("via"))
		assert.Equal(t, "quic", u.Query().Get("look"))
		assert.Contains(t, logBuf.String(), `"via_server":"203.0.113.8:8443"`)
		assert.Contains(t, logBuf.String(), `"has_via":true`)
		assert.NotContains(t, logBuf.String(), "entry-relay-secret")
		assert.NotContains(t, logBuf.String(), "exit-secret-password")
	})

	t.Run("ipv6 via-server is canonicalized", func(t *testing.T) {
		got, err := link.BuildWithOptions(cfg, exitPeer, link.BuildOptions{
			Via:       "entry-relay-secret",
			ViaServer: "[2001:0db8::1]:443",
		})
		require.NoError(t, err)
		assert.Equal(t, "[2001:db8::1]:443", got.ViaServer)
		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.Equal(t, "[2001:db8::1]:443", u.Host)
	})

	t.Run("via-server validation errors", func(t *testing.T) {
		_, err := link.BuildWithOptions(cfg, exitPeer, link.BuildOptions{
			ViaServer: "203.0.113.8:443",
		})
		require.Error(t, err)

		for _, bad := range []string{"203.0.113.8", ":443", "203.0.113.8:0", "203.0.113.8:70000", "bad host:443"} {
			_, err = link.BuildWithOptions(cfg, exitPeer, link.BuildOptions{
				Via:       "entry-relay-secret",
				ViaServer: bad,
			})
			require.Error(t, err, "expected error for via_server %q", bad)
		}
	})

	t.Run("relay peer with to rejects local share link and guides exit node issuance", func(t *testing.T) {
		relayPeer := peers.Peer{
			Name:     "to-rome",
			Password: "relay-password",
			To:       "rome",
		}
		_, err := link.BuildWithOptions(cfg, relayPeer, link.BuildOptions{})
		require.Error(t, err)
		assert.Contains(t, err.Error(), "rome")
		assert.Contains(t, err.Error(), "--via-server")
		assert.Contains(t, err.Error(), "--via-password")
		assert.NotContains(t, err.Error(), "relay-password")
	})

	t.Run("streams-only peer emits valid link without ip parameter", func(t *testing.T) {
		streamPeer := peers.Peer{
			Name:        "stream-only",
			Password:    "stream-pw",
			StreamsOnly: true,
		}
		got, err := link.BuildWithOptions(cfg, streamPeer, link.BuildOptions{})
		require.NoError(t, err)
		assert.Empty(t, got.IP)
		u, err := url.Parse(got.URI)
		require.NoError(t, err)
		assert.False(t, u.Query().Has("ip"))
	})
}
