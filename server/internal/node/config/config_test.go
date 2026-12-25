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
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := config.DefaultNodeConfig()
			cfg.PublicHost = "203.0.113.10"
			tc.mutate(&cfg)
			require.Error(t, cfg.Validate())
		})
	}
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
	assert.Contains(t, rendered, `tun-addr = "10.9.0.1/24,fd09::1/64"`)
	assert.Contains(t, rendered, `gateway = false`)
	assert.Contains(t, rendered, `streams = true`)
	assert.Contains(t, rendered, `fec = true`)
	assert.Contains(t, rendered, `harq = true`)
	assert.Contains(t, rendered, `obfs = true`)
	assert.Contains(t, rendered, `obfs-prefix = "tls"`)
	assert.Contains(t, rendered, `multi = true`)
	assert.NotContains(t, rendered, `tcp-listen`)
	assert.NotContains(t, rendered, `tcp-cert`)
	assert.NotContains(t, rendered, `tcp-key`)
	assert.Contains(t, rendered, `max-rate = "200M"`)
	assert.Contains(t, rendered, `conn-window = "16M"`)
	assert.Contains(t, rendered, `control = "unix:/run/tsubasax-node/control.sock"`)

	// Native multi-port PortSet range renders listen = ":FIRST-LAST" and default HopRange is off.
	assert.False(t, cfg.HopRange.Enabled())
	cfg.UDPPort = 15300
	cfg.UDPPortEnd = 15315
	renderedRange, err := config.RenderServerTOML(cfg, paths)
	require.NoError(t, err)
	assert.Contains(t, renderedRange, `listen = ":15300-15315"`)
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
