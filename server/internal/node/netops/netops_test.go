package netops_test

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/netops"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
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
	assert.Contains(t, rules, "table inet tsubasax_node\ndelete table inet tsubasax_node\n")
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
	assert.Equal(t, 8*1024*1024, small.RmemMax)
	assert.Equal(t, 8*1024*1024, small.WmemMax)
	assert.Equal(t, 512*1024, small.RmemDefault)
	assert.Equal(t, 4096, small.NetdevMaxBacklog)
	assert.Equal(t, "16M", small.ConnWindow)
	assert.Equal(t, 50, small.GoGC)
	assert.Equal(t, "256MiB", small.GoMemLimit)
	assert.True(t, small.EnableBBR)

	conf := netops.RenderSysctlConf(small)
	assert.Contains(t, conf, "net.ipv4.ip_forward = 1")
	assert.Contains(t, conf, "net.ipv6.conf.all.forwarding = 1")
	assert.Contains(t, conf, "net.ipv6.conf.eth0.accept_ra = 2")
	assert.Contains(t, conf, "net.core.rmem_max = 8388608")
	assert.Contains(t, conf, "net.core.rmem_default = 524288")
	assert.Contains(t, conf, "net.core.netdev_max_backlog = 4096")
	assert.Contains(t, conf, "net.ipv4.tcp_mtu_probing = 1")
	assert.Contains(t, conf, "net.ipv4.tcp_slow_start_after_idle = 0")
	assert.Contains(t, conf, "net.netfilter.nf_conntrack_max = 65536")
	assert.Contains(t, conf, "net.ipv4.tcp_congestion_control = bbr")

	medium := netops.ComputeTuningProfile(1024*1024*1024, true, false, "eth0")
	assert.Equal(t, 16*1024*1024, medium.RmemMax)
	assert.Equal(t, 1*1024*1024, medium.RmemDefault)
	assert.Equal(t, 16384, medium.NetdevMaxBacklog)
	assert.Equal(t, 75, medium.GoGC)
	assert.Equal(t, "614MiB", medium.GoMemLimit)
	assert.Empty(t, medium.ConnWindow)

	large := netops.ComputeTuningProfile(4*1024*1024*1024, false, false, "")
	assert.Equal(t, 64*1024*1024, large.RmemMax)
	assert.Equal(t, 100, large.GoGC)
	assert.Equal(t, "2048MiB", large.GoMemLimit)
	assert.Equal(t, "64M", large.ConnWindow)
	largeConf := netops.RenderSysctlConf(large)
	assert.NotContains(t, largeConf, "bbr")
	assert.NotContains(t, largeConf, "ipv6")

	// Non-downgrading bounds preserve higher host limits (including tcp_rmem/tcp_wmem) and omit unavailable conntrack.
	bounded := large.ApplyNonDowngradingBounds(netops.SysctlSnapshot{
		RmemMax:            128 * 1024 * 1024,
		WmemMax:            16 * 1024 * 1024,
		NetdevMaxBacklog:   32768,
		TCPRmem:            [3]int{8192, 262144, 67108864},
		TCPWmem:            [3]int{4096, 65536, 16777216},
		ConntrackAvailable: false,
	})
	assert.Equal(t, 128*1024*1024, bounded.RmemMax)
	assert.Equal(t, 64*1024*1024, bounded.WmemMax)
	assert.Equal(t, 32768, bounded.NetdevMaxBacklog)
	assert.Equal(t, "8192 262144 67108864", bounded.TCPRmem)
	assert.Equal(t, "4096 131072 33554432", bounded.TCPWmem)
	assert.Equal(t, 0, bounded.ConntrackMax)
	assert.NotContains(t, netops.RenderSysctlConf(bounded), "nf_conntrack_max")

	// Available conntrack with higher existing cap is preserved, and modules-load conf includes both modules.
	withCT := small.ApplyNonDowngradingBounds(netops.SysctlSnapshot{
		ConntrackAvailable: true,
		ConntrackMax:       262144,
	})
	assert.Equal(t, 262144, withCT.ConntrackMax)
	modConf := netops.RenderModulesLoadConf(withCT)
	assert.Contains(t, modConf, "tcp_bbr\n")
	assert.Contains(t, modConf, "nf_conntrack\n")

	vlan := netops.ComputeTuningProfile(512*1024*1024, false, true, "eth0.100")
	assert.Contains(t, netops.RenderSysctlConf(vlan), "net/ipv6/conf/eth0.100/accept_ra = 2")

	tiny := netops.ComputeTuningProfile(256*1024*1024, false, false, "")
	assert.Equal(t, 50, tiny.GoGC)
	assert.Equal(t, "140MiB", tiny.GoMemLimit)

	runner := &stubRunner{}
	assert.True(t, netops.LoadBBRModule(context.Background(), runner))
	applied, fqErr := netops.ApplyLiveFQ(context.Background(), runner, "eth0")
	require.NoError(t, fqErr)
	assert.True(t, applied)
	assert.Contains(t, runner.calls, "modprobe tcp_bbr")
	assert.Contains(t, runner.calls, "tc qdisc replace dev eth0 root fq")

	failRunner := &stubRunner{failOnMatch: "tc qdisc replace"}
	applied, fqErr = netops.ApplyLiveFQ(context.Background(), failRunner, "eth0")
	require.Error(t, fqErr)
	assert.False(t, applied)

	applied, fqErr = netops.ApplyLiveFQ(context.Background(), nil, "eth0")
	require.NoError(t, fqErr)
	assert.False(t, applied)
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
	assert.Equal(t, []string{"ufw", "allow", "20000:50000/udp", "comment", "tsubasax-node"}, ufwOpen[2])
	assert.Equal(t, []string{"ufw", "route", "allow", "in", "on", "tsub0", "comment", "tsubasax-node"}, ufwOpen[3])
	assert.Equal(t, []string{"ufw", "route", "allow", "out", "on", "tsub0", "comment", "tsubasax-node"}, ufwOpen[4])

	ufwClose := netops.FirewallCloseCommands(config.FirewallUFW, cfg)
	assert.Len(t, ufwClose, 5)

	fwdOpen := netops.FirewallOpenCommands(config.FirewallFirewalld, cfg)
	assert.Len(t, fwdOpen, 5)
	assert.Equal(t, []string{"firewall-cmd", "--permanent", "--zone=trusted", "--add-interface=tsub0"}, fwdOpen[3])
	assert.Equal(t, []string{"firewall-cmd", "--reload"}, fwdOpen[4])

	assert.Nil(t, netops.FirewallOpenCommands(config.FirewallNone, cfg))

	// Native multi-port PortSet emits UDP range rules for both UFW and firewalld.
	rangeCfg := config.DefaultNodeConfig()
	rangeCfg.PublicHost = "203.0.113.10"
	rangeCfg.UDPPort = 15300
	rangeCfg.UDPPortEnd = 15315
	rangeCfg.TCPPort = 443
	ufwRange := netops.FirewallOpenCommands(config.FirewallUFW, rangeCfg)
	assert.Equal(t, []string{"ufw", "allow", "15300:15315/udp", "comment", "tsubasax-node"}, ufwRange[0])
	fwdRange := netops.FirewallOpenCommands(config.FirewallFirewalld, rangeCfg)
	assert.Equal(t, []string{"firewall-cmd", "--permanent", "--add-port=15300-15315/udp"}, fwdRange[0])
}

type stubRunner struct {
	calls       []string
	ufwAdded    string
	ssOutput    string
	failOnMatch string
	fwdExisting map[string]bool
}

func (s *stubRunner) Run(_ context.Context, name string, args ...string) (system.CommandResult, error) {
	line := strings.TrimSpace(name + " " + strings.Join(args, " "))
	s.calls = append(s.calls, line)
	if s.failOnMatch != "" && strings.Contains(line, s.failOnMatch) {
		return system.CommandResult{ExitCode: 1}, errors.New("injected error")
	}
	if line == "ufw show added" {
		return system.CommandResult{Stdout: s.ufwAdded}, nil
	}
	if name == "ss" {
		return system.CommandResult{Stdout: s.ssOutput}, nil
	}
	if name == "firewall-cmd" {
		for _, a := range args {
			if strings.HasPrefix(a, "--query-port=") || strings.HasPrefix(a, "--query-interface=") {
				if s.fwdExisting[a] {
					return system.CommandResult{Stdout: "yes\n"}, nil
				}
				return system.CommandResult{Stdout: "no\n", ExitCode: 1}, errors.New("not present")
			}
		}
	}
	return system.CommandResult{}, nil
}

func (s *stubRunner) RunWithStdin(ctx context.Context, _ string, name string, args ...string) (system.CommandResult, error) {
	return s.Run(ctx, name, args...)
}

func (s *stubRunner) LookPath(name string) (string, error) {
	return "/usr/sbin/" + name, nil
}

func TestParseUFWAddedRulesAndHostRuleProtection(t *testing.T) {
	added := strings.Join([]string{
		"Added user rules (see 'ufw status' for running firewall):",
		"ufw allow 80/tcp comment 'HTTP (ACME / redirect)'",
		"ufw allow 443/tcp comment 'Caddy HTTPS'",
		"ufw allow 443/udp comment 'Caddy HTTP3'",
		"ufw allow 53",
		"ufw allow from 10.0.0.0/8 to any port 8443 proto udp",
		"ufw allow from any to 10.0.0.5 port 8444 proto tcp",
		"ufw allow out to any port 8445 proto tcp",
		"ufw allow in on docker0 to any port 8446 proto tcp",
		"ufw allow from any port 8447 to any proto tcp",
		"ufw allow proto tcp from any to any port 8448",
		"ufw allow 20000:50000/udp comment 'tsubasax-node'",
		"ufw route allow in on tsub0 comment 'tsubasax-node'",
	}, "\n")

	parsed := netops.ParseUFWAddedRules(added)
	assert.True(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"}].OwnedByUs)
	assert.True(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "53/tcp"}].Present)
	assert.True(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "53/udp"}].Present)
	assert.True(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8448/tcp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8443/udp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8444/tcp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8445/tcp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8446/tcp"}].Present)
	assert.False(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "8447/tcp"}].Present)
	assert.True(t, parsed[config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "20000:50000/udp"}].OwnedByUs)

	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 443
	cfg.TCPPort = 443
	cfg.HopRange = config.HopRange{Start: 20000, End: 50000}
	cfg.TunName = "tsub0"

	runner := &stubRunner{ufwAdded: added}
	managed, newlyAdded, err := netops.ApplyFirewallOpen(context.Background(), runner, config.FirewallUFW, cfg, nil)
	require.NoError(t, err)

	// 443/udp & 443/tcp belong to Caddy and must neither be overwritten nor tracked as managed.
	assert.NotContains(t, managed, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"})
	assert.NotContains(t, managed, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/udp"})
	assert.Contains(t, managed, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "20000:50000/udp"})
	assert.Contains(t, managed, config.ManagedFirewallRule{Kind: config.FirewallRuleRouteIn, Spec: "tsub0"})
	assert.Equal(t, []config.ManagedFirewallRule{{Kind: config.FirewallRuleRouteOut, Spec: "tsub0"}}, newlyAdded)

	for _, call := range runner.calls {
		assert.NotContains(t, call, "allow 443/tcp")
		assert.NotContains(t, call, "allow 443/udp")
	}

	// OpenACMEChallengePort must be a no-op when 80/tcp is already allowed by the host.
	acmeRunner := &stubRunner{ufwAdded: added}
	closeACME, err := netops.OpenACMEChallengePort(context.Background(), acmeRunner, config.FirewallUFW, 80)
	require.NoError(t, err)
	closeACME()
	assert.Equal(t, []string{"ufw show added"}, acmeRunner.calls)
}

func TestApplyFirewallOpenPartialFailureRollsBackOnlyNewlyAdded(t *testing.T) {
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 8443
	cfg.TCPPort = 443
	cfg.HopRange = config.HopRange{Start: 20000, End: 50000}

	runner := &stubRunner{
		ufwAdded:    "ufw allow 443/tcp comment 'Caddy HTTPS'\n",
		failOnMatch: "allow 20000:50000/udp",
	}
	_, _, err := netops.ApplyFirewallOpen(context.Background(), runner, config.FirewallUFW, cfg, nil)
	require.Error(t, err)

	assert.Contains(t, runner.calls, "ufw --force delete allow 8443/udp")
	for _, call := range runner.calls {
		assert.NotContains(t, call, "delete allow 443/tcp", "pre-existing host rule must not be deleted on rollback")
	}
}

func TestParseSSListeningOwnersAndKernelPortProbe(t *testing.T) {
	ssOut := `UNCONN 0 0 *:443 *:* users:(("caddy",pid=994704,fd=7),("caddy",pid=994704,fd=8))`
	owners := netops.ParseSSListeningOwners(ssOut)
	assert.Equal(t, []netops.PortOwner{{Process: "caddy", PID: 994704}}, owners)

	// Real kernel TCP bind conflict test.
	ln, err := net.Listen("tcp", ":0")
	require.NoError(t, err)
	defer func() { _ = ln.Close() }()
	tcpPort := uint16(ln.Addr().(*net.TCPAddr).Port)

	runner := &stubRunner{
		ssOutput: `LISTEN 0 4096 *:8443 *:* users:(("caddy",pid=994704,fd=10))`,
	}
	err = netops.CheckPortAvailable(context.Background(), runner, "tcp", tcpPort, 0)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "caddy (pid 994704)")
	assert.Contains(t, err.Error(), "--tcp-port")

	// Allowed PID matches the sole owner -> reinstall over self succeeds.
	require.NoError(t, netops.CheckPortAvailable(context.Background(), runner, "tcp", tcpPort, 994704))

	// Real kernel UDP bind conflict test.
	pc, err := net.ListenPacket("udp", ":0")
	require.NoError(t, err)
	defer func() { _ = pc.Close() }()
	udpPort := uint16(pc.LocalAddr().(*net.UDPAddr).Port)

	err = netops.CheckPortAvailable(context.Background(), runner, "udp", udpPort, 12345)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "--udp-port")

	// After releasing the socket, kernel probe succeeds.
	require.NoError(t, pc.Close())
	require.NoError(t, netops.CheckPortAvailable(context.Background(), runner, "udp", udpPort, 0))

	// Anonymous/kernel listening line alongside allowedPID must still reject conflict.
	mixedSS := "UNCONN 0 0 0.0.0.0:8443 0.0.0.0:* users:((\"tsubasa-tun\",pid=994704,fd=7))\nUNCONN 0 0 [::]:8443 [::]:*\n"
	mixedOwners := netops.ParseSSListeningOwners(mixedSS)
	assert.Len(t, mixedOwners, 2)
	assert.Contains(t, mixedOwners, netops.PortOwner{})

	ln2, err := net.Listen("tcp", ":0")
	require.NoError(t, err)
	defer func() { _ = ln2.Close() }()
	mixedRunner := &stubRunner{ssOutput: mixedSS}
	require.Error(t, netops.CheckPortAvailable(context.Background(), mixedRunner, "tcp", uint16(ln2.Addr().(*net.TCPAddr).Port), 994704))
}

func TestInspectListeningOwnersRangeSingleInvocation(t *testing.T) {
	ssOut := strings.Join([]string{
		`LISTEN 0 4096 0.0.0.0:15300 0.0.0.0:* users:(("tsubasa-tun",pid=5555,fd=7),("tsubasa-tun",pid=5555,fd=8))`,
		`LISTEN 0 511 [::]:15301 [::]:* users:(("nginx",pid=2222,fd=6))`,
		`LISTEN 0 128 127.0.0.1%lo:15363 0.0.0.0:*`,
		`LISTEN 0 128 *:15364 *:* users:(("other",pid=9999,fd=3))`,
	}, "\n")
	runner := &stubRunner{ssOutput: ssOut}

	byPort, supported, err := netops.InspectListeningOwnersRange(context.Background(), runner, "tcp", 15300, 15363)
	require.NoError(t, err)
	assert.True(t, supported)
	require.Len(t, runner.calls, 1, "64-port range must issue exactly one ss subprocess")
	assert.Equal(t, "ss -H -tlnp sport >= :15300 and sport <= :15363", runner.calls[0])

	assert.Equal(t, []netops.PortOwner{{Process: "tsubasa-tun", PID: 5555}}, byPort[15300])
	assert.Equal(t, []netops.PortOwner{{Process: "nginx", PID: 2222}}, byPort[15301])
	assert.Equal(t, []netops.PortOwner{{}}, byPort[15363])
	assert.NotContains(t, byPort, uint16(15364))

	runnerSingle := &stubRunner{ssOutput: `LISTEN 0 4096 *:443 *:* users:(("caddy",pid=100,fd=5))`}
	single, supported, err := netops.InspectListeningOwnersRange(context.Background(), runnerSingle, "tcp", 443, 443)
	require.NoError(t, err)
	assert.True(t, supported)
	require.Len(t, runnerSingle.calls, 1)
	assert.Equal(t, "ss -H -tlnp sport = :443", runnerSingle.calls[0])
	assert.Equal(t, []netops.PortOwner{{Process: "caddy", PID: 100}}, single[443])
}

func TestFirewalldACMERuntimeCheckAndStagedRollbackWithoutReload(t *testing.T) {
	// Permanent-only port must still be opened in runtime for ACME challenges.
	fwdRunner := &stubRunner{fwdExisting: map[string]bool{}}
	closeACME, err := netops.OpenACMEChallengePort(context.Background(), fwdRunner, config.FirewallFirewalld, 80)
	require.NoError(t, err)
	assert.Contains(t, fwdRunner.calls, "firewall-cmd --query-port=80/tcp")
	assert.Contains(t, fwdRunner.calls, "firewall-cmd --add-port=80/tcp")
	closeACME()
	assert.Contains(t, fwdRunner.calls, "firewall-cmd --remove-port=80/tcp")

	// Staged --permanent failure must remove staged rules without triggering --reload.
	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.UDPPort = 8443
	cfg.TCPPort = 8443
	cfg.HopRange = config.HopRange{Start: 20000, End: 50000}

	failRunner := &stubRunner{failOnMatch: "--add-port=20000-50000/udp"}
	_, _, err = netops.ApplyFirewallOpen(context.Background(), failRunner, config.FirewallFirewalld, cfg, nil)
	require.Error(t, err)
	assert.Contains(t, failRunner.calls, "firewall-cmd --permanent --remove-port=8443/udp")
	assert.NotContains(t, failRunner.calls, "firewall-cmd --reload")
}

func TestDesiredFirewallRulesForFakeTCPAutoAndCarryListen(t *testing.T) {
	t.Run("faketcp opens tcp only plus carry_listen udp", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportFakeTCP
		cfg.CarryListen = ":16000-16003"
		cfg.CarryPassword = "chain-password"

		ufwRules := netops.DesiredFirewallRules(config.FirewallUFW, cfg)
		assert.Contains(t, ufwRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"})
		assert.NotContains(t, ufwRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/udp"})
		assert.Contains(t, ufwRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "16000:16003/udp"})

		fwdRules := netops.DesiredFirewallRules(config.FirewallFirewalld, cfg)
		assert.Contains(t, fwdRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/tcp"})
		assert.NotContains(t, fwdRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "443/udp"})
		assert.Contains(t, fwdRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "16000-16003/udp"})
	})

	t.Run("auto opens both udp and tcp ranges", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 15300
		cfg.UDPPortEnd = 15305
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportAuto

		ufwRules := netops.DesiredFirewallRules(config.FirewallUFW, cfg)
		assert.Contains(t, ufwRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "15300:15305/udp"})
		assert.Contains(t, ufwRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "15300:15305/tcp"})

		fwdRules := netops.DesiredFirewallRules(config.FirewallFirewalld, cfg)
		assert.Contains(t, fwdRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "15300-15305/udp"})
		assert.Contains(t, fwdRules, config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: "15300-15305/tcp"})
	})
}

func TestRenderNFTablesFakeTCPSYNRateLimit(t *testing.T) {
	t.Run("single port faketcp", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportFakeTCP

		rules, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		assert.Contains(t, rules, "set faketcp_syn_limit_v4")
		assert.Contains(t, rules, "set faketcp_syn_limit_v6")
		assert.Contains(t, rules, "flags dynamic, timeout")
		assert.Contains(t, rules, "type filter hook input priority filter; policy accept;")
		assert.Contains(t, rules, `meta nfproto ipv4 iifname != "lo" iifname != "tsub0" tcp dport 443 tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v4 { ip saddr limit rate over 15/second burst 30 packets } counter drop`)
		assert.Contains(t, rules, `meta nfproto ipv6 iifname != "lo" iifname != "tsub0" tcp dport 443 tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v6 { ip6 saddr limit rate over 15/second burst 30 packets } counter drop`)
	})

	t.Run("port range auto with hop_range and external interface", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 15300
		cfg.UDPPortEnd = 15305
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.WireTransport = config.WireTransportAuto
		cfg.HopRange = config.HopRange{Start: 20000, End: 21000}
		cfg.ExternalInterface = "eth0"

		rules, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		assert.Contains(t, rules, `iifname "eth0" udp dport 20000-21000 counter redirect to :15300`)
		assert.Contains(t, rules, `tcp dport 15300-15305 tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v4`)
		assert.Contains(t, rules, `tcp dport 15300-15305 tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v6`)
	})
}

func TestRenderNFTablesUDPFloodGuardFreePortFallbackAndOpenNAT(t *testing.T) {
	t.Run("default UDP flood guard emits stranger rate limit with hop_range and carry_listen", func(t *testing.T) {
		var logBuf bytes.Buffer
		logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.HopRange = config.HopRange{Start: 20000, End: 21000}
		cfg.CarryListen = ":16000-16002"
		cfg.CarryPassword = "carry-secret"
		cfg.ExternalInterface = "eth0"

		rules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{Logger: logger})
		require.NoError(t, err)
		assert.Contains(t, rules, "set udp_stranger_seen4")
		assert.Contains(t, rules, "set udp_stranger_seen6")
		assert.Contains(t, rules, "chain udp_stranger")
		assert.Contains(t, rules, "chain udp_flood_in")
		assert.Contains(t, rules, "ct state new udp dport { 443, 16000-16002, 20000-21000 } fib daddr type local jump udp_stranger")
		assert.Contains(t, rules, "ct mark 0x233300 jump udp_stranger")
		assert.Contains(t, rules, "chain udp_flood_out")
		assert.Contains(t, rules, "meta mark 0x233300 udp sport { 443, 16000-16002 } ct mark set meta mark")
		assert.NotContains(t, rules, "chain free_port_fallback")
		assert.NotContains(t, rules, "chain open_nat_comes")
		assert.Contains(t, logBuf.String(), `"event":"nftables_rules_rendered"`)
		assert.Contains(t, logBuf.String(), `"udp_flood_guard":true`)
	})

	t.Run("explicitly disabling UDP flood guard omits stranger chains", func(t *testing.T) {
		off := false
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPFloodGuard = &off

		rules, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		assert.NotContains(t, rules, "chain udp_stranger")
		assert.NotContains(t, rules, "chain udp_flood_in")
	})

	t.Run("free_port_fallback delegates firewall to tsubasa-tun and guards SparePorts 10000-32767", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.TunCIDR = "10.9.0.1/24"
		cfg.TunCIDR6 = "fd09::1/64"
		cfg.ExternalInterface = "eth0"
		cfg.FreePortFallback = true
		cfg.OpenNAT = true

		rules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{
			SystemPortRange: [2]int{32768, 60999},
		})
		require.NoError(t, err)
		// Delegated to table inet tsubasa_<port> via firewall=true; no duplicate chains in tsubasax_node.
		assert.NotContains(t, rules, "chain free_port_fallback")
		assert.NotContains(t, rules, "chain udp_flood_in")

		// OpenNAT still keeps udp_stranger helper chain and dual-stack DNAT maps.
		assert.Contains(t, rules, "chain udp_stranger")
		assert.Contains(t, rules, "map open_nat_ip_who")
		assert.Contains(t, rules, "map open_nat_ip_port")
		assert.Contains(t, rules, "map open_nat_ip6_who")
		assert.Contains(t, rules, "map open_nat_ip6_port")
		assert.Contains(t, rules, "chain open_nat_goes")
		assert.Contains(t, rules, "type filter hook postrouting priority 110; policy accept;")
		assert.Contains(t, rules, "chain open_nat_comes")
		assert.Contains(t, rules, "type nat hook prerouting priority -95; policy accept;")
		assert.Contains(t, rules, "dnat ip to udp dport map @open_nat_ip_who : udp dport map @open_nat_ip_port")
		assert.Contains(t, rules, "dnat ip6 to udp dport map @open_nat_ip6_who : udp dport map @open_nat_ip6_port")
		assert.Contains(t, rules, `oifname "tsub0" ct status dnat accept`)

		// CVE-2021-3773 dynamic port isolation guards own ports and delegated SparePorts 10000-32767.
		assert.Contains(t, rules, "set lent_hosts")
		assert.Contains(t, rules, "elements = { udp . 443, tcp . 443 }")
		assert.Contains(t, rules, "chain lent_asked")
		assert.Contains(t, rules, "type nat hook prerouting priority -94; policy accept;")
		assert.Contains(t, rules, "chain lent_lends")
		assert.Contains(t, rules, "type nat hook postrouting priority 99; policy accept;")
		assert.Contains(t, rules, `ip saddr 10.9.0.0/24 oifname "eth0" udp sport 10000-32767 masquerade to :32768-60999`)
		assert.Contains(t, rules, `ip6 saddr fd09::/64 oifname "eth0" udp sport 10000-32767 masquerade to :32768-60999`)
		assert.Contains(t, rules, `ip saddr 10.9.0.0/24 oifname "eth0" meta l4proto { tcp, udp } masquerade to :32768-60999`)
		assert.Contains(t, rules, `ip6 saddr fd09::/64 oifname "eth0" meta l4proto { tcp, udp } masquerade to :32768-60999`)
	})

	t.Run("CVE-2021-3773 lent port range excludes own ports inside ephemeral range and clears SparePorts", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 40000
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.ExternalInterface = "eth0"

		rules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{
			SystemPortRange: [2]int{32768, 60999},
		})
		require.NoError(t, err)
		assert.Contains(t, rules, "elements = { udp . 40000, tcp . 40000 }")
		assert.Contains(t, rules, "masquerade to :40001-60999")

		// Even if host ip_local_port_range starts below 32768, FreePortFallback keeps remapped range above 32767.
		cfgSpare := config.DefaultNodeConfig()
		cfgSpare.PublicHost = "203.0.113.10"
		cfgSpare.UDPPort = 443
		cfgSpare.TCPPort = 0
		cfgSpare.TLSMode = config.TLSModeNone
		cfgSpare.FreePortFallback = true
		cfgSpare.ExternalInterface = "eth0"

		rulesSpare, err := netops.RenderNFTablesWithOptions(cfgSpare, netops.NFTablesRenderOptions{
			SystemPortRange: [2]int{15000, 60999},
		})
		require.NoError(t, err)
		assert.Contains(t, rulesSpare, "udp sport 10000-32767 masquerade to :32768-60999")
	})
}

type degradingNFTRunner struct {
	rejectLentDynamic bool
	rejectOpenNAT     bool
	calls             []string
}

func (r *degradingNFTRunner) Run(_ context.Context, name string, args ...string) (system.CommandResult, error) {
	line := strings.TrimSpace(name + " " + strings.Join(args, " "))
	r.calls = append(r.calls, line)
	if name == "nft" && len(args) >= 3 && args[0] == "-c" && args[1] == "-f" {
		raw, err := os.ReadFile(args[2])
		if err != nil {
			return system.CommandResult{ExitCode: 1}, err
		}
		text := string(raw)
		if r.rejectLentDynamic && strings.Contains(text, "chain lent_asked") {
			return system.CommandResult{ExitCode: 1, Stderr: "Error: Could not process rule: No such file or directory"}, errors.New("nft_socket unsupported")
		}
		if r.rejectOpenNAT && strings.Contains(text, "chain open_nat_comes") {
			return system.CommandResult{ExitCode: 1, Stderr: "Error: Could not process rule: Operation not supported"}, errors.New("dynamic dnat map unsupported")
		}
	}
	return system.CommandResult{}, nil
}

func (r *degradingNFTRunner) RunWithStdin(ctx context.Context, _ string, name string, args ...string) (system.CommandResult, error) {
	return r.Run(ctx, name, args...)
}

func (r *degradingNFTRunner) LookPath(name string) (string, error) {
	return "/usr/sbin/" + name, nil
}

func TestApplyNFTablesWithFallbackDegradesGracefully(t *testing.T) {
	t.Run("delegated free_port_fallback degrades dynamic lent and open_nat to static port protection", func(t *testing.T) {
		var logBuf bytes.Buffer
		logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.FreePortFallback = true
		cfg.OpenNAT = true

		nftFile := filepath.Join(t.TempDir(), "nftables.nft")
		initial, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(nftFile, []byte(initial), 0o644))

		runner := &degradingNFTRunner{rejectLentDynamic: true, rejectOpenNAT: true}
		res, err := netops.ApplyNFTablesWithFallback(context.Background(), runner, nftFile, cfg, logger)
		require.NoError(t, err)
		assert.True(t, res.FirewallDelegated)
		assert.False(t, res.UDPFloodGuardActive)
		assert.True(t, res.FreePortFallbackActive)
		assert.False(t, res.OpenNATActive)
		assert.False(t, res.LentDynamicActive)
		assert.True(t, res.LentStaticActive)
		assert.Equal(t, []string{"lent_port_guard", "open_nat"}, res.DegradedFeatures)
		assert.Contains(t, logBuf.String(), `"event":"nftables_feature_degraded"`)

		finalRules, err := os.ReadFile(nftFile)
		require.NoError(t, err)
		assert.NotContains(t, string(finalRules), "chain lent_asked")
		assert.NotContains(t, string(finalRules), "chain open_nat_comes")
		assert.Contains(t, string(finalRules), "udp sport 10000-32767 masquerade to :")
		assert.Contains(t, string(finalRules), "udp sport { 443 } masquerade to :")
		assert.Contains(t, string(finalRules), "tcp sport { 443 } masquerade to :")
	})

	t.Run("non-delegated mode keeps udp_flood_guard active when lent degrades to static", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 15300
		cfg.UDPPortEnd = 15303
		cfg.TCPPort = 443

		nftFile := filepath.Join(t.TempDir(), "nftables.nft")
		initial, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(nftFile, []byte(initial), 0o644))

		runner := &degradingNFTRunner{rejectLentDynamic: true}
		res, err := netops.ApplyNFTablesWithFallback(context.Background(), runner, nftFile, cfg, nil)
		require.NoError(t, err)
		assert.False(t, res.FirewallDelegated)
		assert.True(t, res.UDPFloodGuardActive)
		assert.False(t, res.LentDynamicActive)
		assert.True(t, res.LentStaticActive)
		assert.Equal(t, []string{"lent_port_guard"}, res.DegradedFeatures)

		finalRules, err := os.ReadFile(nftFile)
		require.NoError(t, err)
		assert.Contains(t, string(finalRules), "chain udp_flood_in")
		assert.Contains(t, string(finalRules), "udp sport { 443, 15300-15303 } masquerade to :")
		assert.Contains(t, string(finalRules), "tcp sport { 443, 15300-15303 } masquerade to :")
	})
}
