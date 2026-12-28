package config_test

import (
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

func TestNodeConfigValidationAndPersistence(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "node.json")

	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.TLSPin = strings.Repeat("a", 64)
	cfg.CreatedAt = time.Now().UTC().Truncate(time.Second)
	cfg.UpdatedAt = cfg.CreatedAt

	require.NoError(t, config.Save(path, cfg))
	loaded, err := config.Load(path)
	require.NoError(t, err)
	assert.Equal(t, cfg.PublicHost, loaded.PublicHost)
	assert.Equal(t, cfg.HopRange, loaded.HopRange)
	assert.Equal(t, cfg.TLSPin, loaded.TLSPin)
}

func TestNodeConfigRejectsInvalidFields(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(*config.NodeConfig)
	}{
		{
			name:   "empty public host",
			mutate: func(c *config.NodeConfig) { c.PublicHost = "" },
		},
		{
			name: "hop range overlaps udp port",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 25000
				c.HopRange = config.HopRange{Start: 20000, End: 30000}
			},
		},
		{
			name: "hop range overlaps udp multi-port range",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 15300
				c.UDPPortEnd = 15315
				c.HopRange = config.HopRange{Start: 15310, End: 16000}
			},
		},
		{
			name: "udp_port_end below udp_port",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 15300
				c.UDPPortEnd = 15299
			},
		},
		{
			name: "udp multi-port range exceeds max 64 ports",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 15300
				c.UDPPortEnd = 15364
			},
		},
		{
			name:   "network address as tun cidr",
			mutate: func(c *config.NodeConfig) { c.TunCIDR = "10.9.0.0/24" },
		},
		{
			name: "acme without domain",
			mutate: func(c *config.NodeConfig) {
				c.TLSMode = config.TLSModeACME
				c.Domain = ""
			},
		},
		{
			name: "acme with ip as domain",
			mutate: func(c *config.NodeConfig) {
				c.TLSMode = config.TLSModeACME
				c.Domain = "203.0.113.10"
			},
		},
		{
			name:   "uppercase pin rejected",
			mutate: func(c *config.NodeConfig) { c.TLSPin = strings.Repeat("A", 64) },
		},
		{
			name:   "invalid interface name",
			mutate: func(c *config.NodeConfig) { c.TunName = "bad iface!" },
		},
		{
			name:   "conn_window below minimum",
			mutate: func(c *config.NodeConfig) { c.ConnWindow = "64K" },
		},
		{
			name:   "relative control socket rejected",
			mutate: func(c *config.NodeConfig) { c.ControlSocket = "run/control.sock" },
		},
		{
			name:   "invalid wire transport",
			mutate: func(c *config.NodeConfig) { c.WireTransport = "quic" },
		},
		{
			name: "faketcp overlaps tcp fallback port",
			mutate: func(c *config.NodeConfig) {
				c.WireTransport = config.WireTransportFakeTCP
				c.UDPPort = 443
				c.TCPPort = 443
			},
		},
		{
			name: "faketcp with hop range rejected",
			mutate: func(c *config.NodeConfig) {
				c.WireTransport = config.WireTransportFakeTCP
				c.TCPPort = 0
				c.TLSMode = config.TLSModeNone
				c.HopRange = config.HopRange{Start: 20000, End: 21000}
			},
		},
		{
			name: "look tls on udp transport rejected",
			mutate: func(c *config.NodeConfig) {
				c.WireTransport = config.WireTransportUDP
				c.Obfs = false
				c.Look = config.LookTLS
				c.SNI = "www.example.com"
			},
		},
		{
			name: "look quic on faketcp transport rejected",
			mutate: func(c *config.NodeConfig) {
				c.WireTransport = config.WireTransportFakeTCP
				c.TCPPort = 0
				c.TLSMode = config.TLSModeNone
				c.Obfs = false
				c.Look = config.LookQUIC
				c.SNI = "www.example.com"
			},
		},
		{
			name: "look combined with obfs rejected",
			mutate: func(c *config.NodeConfig) {
				c.Obfs = true
				c.Look = config.LookQUIC
				c.SNI = "www.example.com"
			},
		},
		{
			name: "control_socket exceeding Unix path limit rejected",
			mutate: func(c *config.NodeConfig) {
				c.ControlSocket = "/" + strings.Repeat("a", config.MaxControlSocketPathLen)
			},
		},
		{
			name: "carry_listen without carry_password rejected",
			mutate: func(c *config.NodeConfig) {
				c.CarryListen = ":16000"
			},
		},
		{
			name: "carry_password without carry_listen rejected",
			mutate: func(c *config.NodeConfig) {
				c.CarryPassword = "chain-secret"
			},
		},
		{
			name: "carry_listen overlapping udp listen range rejected",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 15300
				c.UDPPortEnd = 15310
				c.CarryListen = ":15308-15312"
				c.CarryPassword = "chain-secret"
			},
		},
		{
			name: "invalid also domain entry rejected",
			mutate: func(c *config.NodeConfig) {
				c.Also = []string{"edge.example.com"}
			},
		},
		{
			name: "duplicate also entries rejected",
			mutate: func(c *config.NodeConfig) {
				c.Also = []string{"2001:db8::1", "2001:0db8::1"}
			},
		},
		{
			name: "relative mesh_dir rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "var/lib/tsubasax-node/mesh"
			},
		},
		{
			name: "traversal mesh_dir rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/var/lib/tsubasax-node/../mesh"
			},
		},
		{
			name: "root mesh_dir rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/"
			},
		},
		{
			name: "whitespace in mesh_dir rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/var/lib/tsubasax node/mesh"
			},
		},
		{
			name: "mesh_dir whose control.sock exceeds Unix socket path limit rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/" + strings.Repeat("m", config.MaxControlSocketPathLen-len("/control.sock"))
			},
		},
		{
			name: "mesh_out without mesh_dir rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshOut = "tokyo"
			},
		},
		{
			name: "mesh_out uppercase node name rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/var/lib/tsubasax-node/mesh"
				c.MeshOut = "Tokyo"
			},
		},
		{
			name: "mesh_out self-relay rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/var/lib/tsubasax-node/mesh"
				c.MeshOut = "tokyo>tokyo"
			},
		},
		{
			name: "mesh_out triple chain rejected",
			mutate: func(c *config.NodeConfig) {
				c.MeshDir = "/var/lib/tsubasax-node/mesh"
				c.MeshOut = "sg>hk>tokyo"
			},
		},
		{
			name: "free_port_fallback rejected on faketcp",
			mutate: func(c *config.NodeConfig) {
				c.WireTransport = config.WireTransportFakeTCP
				c.TCPPort = 0
				c.TLSMode = config.TLSModeNone
				c.FreePortFallback = true
			},
		},
		{
			name: "free_port_fallback rejected on udp port range",
			mutate: func(c *config.NodeConfig) {
				c.UDPPort = 15300
				c.UDPPortEnd = 15305
				c.FreePortFallback = true
			},
		},
		{
			name: "free_port_fallback rejected with hop_range",
			mutate: func(c *config.NodeConfig) {
				c.HopRange = config.HopRange{Start: 20000, End: 21000}
				c.FreePortFallback = true
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := config.DefaultNodeConfig()
			cfg.PublicHost = "203.0.113.10"
			tc.mutate(&cfg)
			require.Error(t, cfg.Validate())
		})
	}

	// v313.33: look=quic and look=tls allow omitted SNI, and free_port_fallback
	// is valid on transport=udp|auto as well as with look=quic.
	t.Run("v313.33 valid combinations", func(t *testing.T) {
		validCases := []struct {
			name   string
			mutate func(*config.NodeConfig)
		}{
			{
				name: "look=quic without sni or dns look_site",
				mutate: func(c *config.NodeConfig) {
					c.Obfs = false
					c.Look = config.LookQUIC
					c.LookSite = "198.51.100.1:443"
					c.TCPPort = 0
					c.TLSMode = config.TLSModeNone
				},
			},
			{
				name: "look=tls without sni",
				mutate: func(c *config.NodeConfig) {
					c.WireTransport = config.WireTransportFakeTCP
					c.Obfs = false
					c.Look = config.LookTLS
					c.TCPPort = 0
					c.TLSMode = config.TLSModeNone
				},
			},
			{
				name: "free_port_fallback with transport=auto and look=quic",
				mutate: func(c *config.NodeConfig) {
					c.WireTransport = config.WireTransportAuto
					c.Obfs = false
					c.Look = config.LookQUIC
					c.TCPPort = 0
					c.TLSMode = config.TLSModeNone
					c.FreePortFallback = true
				},
			},
		}
		for _, vc := range validCases {
			t.Run(vc.name, func(t *testing.T) {
				cfg := config.DefaultNodeConfig()
				cfg.PublicHost = "203.0.113.10"
				vc.mutate(&cfg)
				require.NoError(t, cfg.Validate())
			})
		}
	})
}

func TestRenderServerTOMLMatchesTsubasaConfContract(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "edge.example.com"
	cfg.Domain = "edge.example.com"
	cfg.TLSMode = config.TLSModeACME
	cfg.TunCIDR6 = "fd09::1/64"
	cfg.MaxRate = "200M"
	cfg.ConnWindow = "16M"
	cfg.ControlSocket = config.DefaultControlSocket

	paths := config.Paths{ConfigDir: "/etc/tsubasax-node", StateDir: "/var/lib/tsubasax-node"}
	rendered, err := config.RenderServerTOML(cfg, paths)
	require.NoError(t, err)

	assert.Contains(t, rendered, `mode = "server"`)
	assert.Contains(t, rendered, `listen = ":443"`)
	assert.Contains(t, rendered, `transport = "udp"`)
	assert.Contains(t, rendered, `tun-addr = "10.9.0.1/24,fd09::1/64"`)
	assert.Contains(t, rendered, `gateway = false`)
	assert.Contains(t, rendered, `firewall = false`)
	assert.Contains(t, rendered, `streams = true`)
	assert.Contains(t, rendered, `tail-repair = true`)
	assert.Contains(t, rendered, `fec = true`)
	assert.Contains(t, rendered, `harq = true`)
	assert.Contains(t, rendered, `obfs = true`)
	assert.NotContains(t, rendered, `obfs-prefix`)
	assert.Contains(t, rendered, `multi = true`)
	assert.NotContains(t, rendered, `client-to-client`)
	assert.NotContains(t, rendered, `carry-listen`)
	assert.NotContains(t, rendered, `tcp-listen`)
	assert.NotContains(t, rendered, `tcp-cert`)
	assert.NotContains(t, rendered, `tcp-key`)
	assert.Contains(t, rendered, `max-rate = "200M"`)
	assert.Contains(t, rendered, `conn-window = "16M"`)
	assert.Contains(t, rendered, `control = "unix:/run/tsubasax-node/control.sock"`)
	assert.NotContains(t, rendered, `mesh = `)
	assert.NotContains(t, rendered, `out = `)

	// Explicit obfs_prefix overrides ("tls" and "none") are still emitted when requested.
	cfgTLS := cfg
	cfgTLS.ObfsPrefix = "tls"
	renderedTLS, err := config.RenderServerTOML(cfgTLS, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedTLS, `obfs-prefix = "tls"`)

	cfgNone := cfg
	cfgNone.ObfsPrefix = "none"
	renderedNone, err := config.RenderServerTOML(cfgNone, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedNone, `obfs-prefix = "none"`)

	// Native multi-port PortSet range renders listen = ":FIRST-LAST" and default HopRange is off.
	assert.False(t, cfg.HopRange.Enabled())
	cfg.UDPPort = 15300
	cfg.UDPPortEnd = 15315
	renderedRange, err := config.RenderServerTOML(cfg, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedRange, `listen = ":15300-15315"`)

	// Anti-censorship, relay carry, client-to-client, and tail-repair=false fields.
	adv := config.DefaultNodeConfig()
	adv.PublicHost = "203.0.113.10"
	adv.UDPPort = 443
	adv.TCPPort = 0
	adv.TLSMode = config.TLSModeNone
	adv.WireTransport = config.WireTransportAuto
	adv.Obfs = false
	adv.Look = config.LookQUIC
	adv.LookSite = "www.cloudflare.com:443"
	adv.CarryListen = ":16000-16003"
	adv.CarryPassword = `chain"secret\pw`
	adv.ClientToClient = true
	adv.NoTailRepair = true

	renderedAdv, err := config.RenderServerTOML(adv, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedAdv, `firewall = false`)
	assert.Contains(t, renderedAdv, `transport = "auto"`)
	assert.Contains(t, renderedAdv, `look = "quic"`)
	assert.Contains(t, renderedAdv, `look-site = "www.cloudflare.com:443"`)
	assert.Contains(t, renderedAdv, `carry-listen = ":16000-16003"`)
	assert.Contains(t, renderedAdv, `carry-password = "chain\"secret\\pw"`)
	assert.Contains(t, renderedAdv, `client-to-client = true`)
	assert.Contains(t, renderedAdv, `tail-repair = false`)
	assert.Contains(t, renderedAdv, `obfs = false`)
	assert.NotContains(t, renderedAdv, `obfs-prefix`)

	// Mesh self-networking fields emit mesh and optional out (NAME or BY>NAME).
	meshCfg := cfg
	meshCfg.MeshDir = "/var/lib/tsubasax-node/mesh"
	meshCfg.MeshOut = "hk>tokyo"
	renderedMesh, err := config.RenderServerTOML(meshCfg, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedMesh, `mesh = "/var/lib/tsubasax-node/mesh"`)
	assert.Contains(t, renderedMesh, `out = "hk>tokyo"`)

	meshDirectCfg := cfg
	meshDirectCfg.MeshDir = "/var/lib/tsubasax-node/mesh"
	renderedMeshDirect, err := config.RenderServerTOML(meshDirectCfg, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedMeshDirect, `mesh = "/var/lib/tsubasax-node/mesh"`)
	assert.NotContains(t, renderedMeshDirect, "\nout = ")

	// Enabling free_port_fallback delegates firewall=true to tsubasa-tun so
	// SparePorts / FreePorts detection works for CapElsewhere spare ports.
	spareCfg := config.DefaultNodeConfig()
	spareCfg.PublicHost = "203.0.113.10"
	spareCfg.UDPPort = 443
	spareCfg.TCPPort = 0
	spareCfg.TLSMode = config.TLSModeNone
	spareCfg.Obfs = false
	spareCfg.Look = config.LookQUIC
	spareCfg.FreePortFallback = true
	renderedSpare, err := config.RenderServerTOML(spareCfg, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedSpare, `gateway = false`)
	assert.Contains(t, renderedSpare, `firewall = true`)
	assert.Contains(t, renderedSpare, `look = "quic"`)
}

func TestParseHopRange(t *testing.T) {
	hr, err := config.ParseHopRange("20000-50000")
	require.NoError(t, err)
	assert.True(t, hr.Enabled())
	assert.Equal(t, "20000-50000", hr.String())

	disabled, err := config.ParseHopRange("off")
	require.NoError(t, err)
	assert.False(t, disabled.Enabled())
	assert.Equal(t, "off", disabled.String())

	_, err = config.ParseHopRange("50000-20000")
	require.Error(t, err)
	_, err = config.ParseHopRange("invalid")
	require.Error(t, err)
}

func TestNormalizeAndValidateMeshNodeName(t *testing.T) {
	cases := []struct {
		name     string
		raw      string
		fallback string
		want     string
	}{
		{name: "already valid", raw: "tokyo-01", fallback: "machine", want: "tokyo-01"},
		{name: "fqdn strips domain", raw: "vps.example.com", fallback: "machine", want: "vps"},
		{name: "fqdn uppercase and underscore", raw: "VPS_01.Example.COM", fallback: "machine", want: "vps-01"},
		{name: "chinese apostrophe and spaces", raw: "张三's iPhone 16 Pro", fallback: "iphone", want: "s-iphone-16-pro"},
		{name: "consecutive non-alnum collapse", raw: "---a___b   c---", fallback: "machine", want: "a-b-c"},
		{name: "all non-ascii falls back to custom fallback", raw: "张三的服务器", fallback: "linux-vps", want: "linux-vps"},
		{name: "empty and invalid fallback falls back to machine", raw: "中文", fallback: "!!!", want: "machine"},
		{name: "leading dot empty host falls back", raw: ".example.com", fallback: "machine", want: "machine"},
		{name: "63-byte truncation strips trailing dash", raw: strings.Repeat("a", 62) + "-bbb", fallback: "machine", want: strings.Repeat("a", 62)},
		{name: "overlong label truncates to 63", raw: strings.Repeat("x", 80), fallback: "machine", want: strings.Repeat("x", 63)},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := config.NormalizeMeshNodeName(tc.raw, tc.fallback)
			assert.Equal(t, tc.want, got)
			assert.NoError(t, config.ValidateMeshNodeName(got))
		})
	}

	t.Run("ValidateMeshNodeName rejects invalid names with suggestion", func(t *testing.T) {
		require.NoError(t, config.ValidateMeshNodeName("a"))
		require.NoError(t, config.ValidateMeshNodeName("edge-01"))

		err := config.ValidateMeshNodeName("VPS_01.example.com")
		require.Error(t, err)
		assert.Contains(t, err.Error(), `suggestion: "vps-01"`)

		errLeading := config.ValidateMeshNodeName("-bad-")
		require.Error(t, errLeading)
		assert.Contains(t, errLeading.Error(), `suggestion: "bad"`)

		errLong := config.ValidateMeshNodeName(strings.Repeat("a", 64))
		require.Error(t, errLong)
		assert.Contains(t, errLong.Error(), `suggestion: "`+strings.Repeat("a", 63)+`"`)
	})

	t.Run("ValidateMeshOut includes normalized suggestion", func(t *testing.T) {
		err := config.ValidateMeshOut("Tokyo_01")
		require.Error(t, err)
		assert.Contains(t, err.Error(), `suggestion: "tokyo-01"`)

		errChain := config.ValidateMeshOut("HK_1>Tokyo_2")
		require.Error(t, errChain)
		assert.Contains(t, errChain.Error(), `suggestion: "hk-1>tokyo-2"`)
	})

	t.Run("ValidateMeshDir enforces 107-byte control.sock boundary", func(t *testing.T) {
		maxDirLen := config.MaxControlSocketPathLen - len("/control.sock")
		exact := "/" + strings.Repeat("m", maxDirLen-1)
		require.Equal(t, config.MaxControlSocketPathLen, len(exact+"/control.sock"))
		require.NoError(t, config.ValidateMeshDir(exact))

		tooLong := "/" + strings.Repeat("m", maxDirLen)
		err := config.ValidateMeshDir(tooLong)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "exceeds Unix socket limit")
	})
}
