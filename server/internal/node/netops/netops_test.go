package netops_test

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/allrealai/oro-proxy/server/internal/node/config"
	"github.com/allrealai/oro-proxy/server/internal/node/netops"
)

func TestRenderNFTablesIsolatedDualStackAndSafeCoexistence(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 443
	cfg.HopRange = config.HopRange{Start: 20000, End: 50000}
	cfg.TunName = "tsub0"
	cfg.TunCIDR = "10.9.0.1/24"
	cfg.TunCIDR6 = "fd09::1/64"
	cfg.ExternalInterface = "eth0"

	rules, err := netops.RenderNFTables(cfg)
	require.NoError(t, err)

	// Must never flush host ruleset or create a dropping input chain.
	assert.NotContains(t, rules, "flush ruleset")
	assert.NotContains(t, rules, "hook input")
	assert.NotContains(t, rules, "destroy table")

	// Cross-version atomic idempotent header.
	assert.Contains(t, rules, "table inet oro_node\ndelete table inet oro_node\n")
	assert.Contains(t, rules, `iifname "eth0" udp dport 20000-50000 counter redirect to :443`)
	assert.Contains(t, rules, `ip saddr 10.9.0.0/24 oifname "eth0" masquerade`)
	assert.Contains(t, rules, `ip6 saddr fd09::/64 oifname "eth0" masquerade`)
	assert.Contains(t, rules, `iifname "tsub0" accept`)
}

func TestRenderNFTablesWithoutHopOrExternalInterface(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.HopRange = config.HopRange{}
	cfg.ExternalInterface = ""

	rules, err := netops.RenderNFTables(cfg)
	require.NoError(t, err)
	assert.NotContains(t, rules, "chain prerouting")
	assert.Contains(t, rules, `ip saddr 10.9.0.0/24 oifname != "tsub0" masquerade`)
}

func TestComputeTuningProfileAndSysctlRendering(t *testing.T) {
	small := netops.ComputeTuningProfile(512*1024*1024, true, true, "eth0")
	assert.Equal(t, 4*1024*1024, small.RmemMax)
	assert.Equal(t, 4*1024*1024, small.WmemMax)
	assert.Equal(t, "307MiB", small.GoMemLimit)
	assert.True(t, small.EnableBBR)

	conf := netops.RenderSysctlConf(small)
	assert.Contains(t, conf, "net.ipv4.ip_forward = 1")
	assert.Contains(t, conf, "net.ipv6.conf.all.forwarding = 1")
	assert.Contains(t, conf, "net.ipv6.conf.eth0.accept_ra = 2")
	assert.Contains(t, conf, "net.core.rmem_max = 4194304")
	assert.Contains(t, conf, "net.ipv4.tcp_congestion_control = bbr")

	large := netops.ComputeTuningProfile(4*1024*1024*1024, false, false, "")
	assert.Equal(t, 8*1024*1024, large.RmemMax)
	assert.Equal(t, "1024MiB", large.GoMemLimit)
	largeConf := netops.RenderSysctlConf(large)
	assert.NotContains(t, largeConf, "bbr")
	assert.NotContains(t, largeConf, "ipv6")

	vlan := netops.ComputeTuningProfile(512*1024*1024, false, true, "eth0.100")
	assert.Contains(t, netops.RenderSysctlConf(vlan), "net/ipv6/conf/eth0.100/accept_ra = 2")

	tiny := netops.ComputeTuningProfile(256*1024*1024, false, false, "")
	assert.Equal(t, "192MiB", tiny.GoMemLimit)
}

func TestParseMemInfoAndDefaultRoute(t *testing.T) {
	meminfo := "MemTotal:        1048576 kB\nMemFree:          123456 kB\n"
	assert.Equal(t, uint64(1048576*1024), netops.ParseProcMemInfoTotalBytes(meminfo))

	route := "default via 192.0.2.1 dev ens3 proto dhcp src 192.0.2.10 metric 100\n"
	assert.Equal(t, "ens3", netops.ParseDefaultRouteInterface(route))
}

func TestFirewallOpenAndCloseCommands(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 443
	cfg.TCPPort = 443
	cfg.HopRange = config.HopRange{Start: 20000, End: 50000}

	ufwOpen := netops.FirewallOpenCommands(config.FirewallUFW, cfg)
	assert.Len(t, ufwOpen, 5)
	assert.Equal(t, []string{"ufw", "allow", "20000:50000/udp", "comment", "oro-node"}, ufwOpen[2])
	assert.Equal(t, []string{"ufw", "route", "allow", "in", "on", "tsub0", "comment", "oro-node"}, ufwOpen[3])
	assert.Equal(t, []string{"ufw", "route", "allow", "out", "on", "tsub0", "comment", "oro-node"}, ufwOpen[4])

	ufwClose := netops.FirewallCloseCommands(config.FirewallUFW, cfg)
	assert.Len(t, ufwClose, 5)

	fwdOpen := netops.FirewallOpenCommands(config.FirewallFirewalld, cfg)
	assert.Len(t, fwdOpen, 5)
	assert.Equal(t, []string{"firewall-cmd", "--permanent", "--zone=trusted", "--add-interface=tsub0"}, fwdOpen[3])
	assert.Equal(t, []string{"firewall-cmd", "--reload"}, fwdOpen[4])

	assert.Nil(t, netops.FirewallOpenCommands(config.FirewallNone, cfg))
}
