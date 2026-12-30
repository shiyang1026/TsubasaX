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
	assert.NotContains(t, rules, "policy drop")
	assert.NotContains(t, rules, "chain input")
	assert.NotContains(t, rules, "destroy table")
	assert.Contains(t, rules, "chain host_icmp_guard")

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
	t.Run("default UDP flood guard emits ingress rate limit with hop_range and carry_listen", func(t *testing.T) {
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
		assert.Contains(t, rules, "set udp_rate_v4")
		assert.Contains(t, rules, "set udp_rate_v6")
		assert.Contains(t, rules, "chain udp_ingress_guard")
		assert.Contains(t, rules, "chain host_icmp_guard")
		assert.Contains(t, rules, `iifname != "lo" meta nfproto ipv4 icmp type { destination-unreachable, source-quench, redirect, time-exceeded, parameter-problem } @th,160,32 0x7f000006 counter drop`)
		assert.Contains(t, rules, "type filter hook prerouting priority mangle; policy accept;")
		assert.Contains(t, rules, "        meta l4proto != udp return\n        ct state != new return\n")
		assert.Contains(t, rules, "udp dport != { 443, 16000-16002, 20000-21000 } return")
		assert.Contains(t, rules, "update @udp_rate_v4 { ip saddr limit rate over 250/second burst 500 packets } counter drop")
		assert.Contains(t, rules, "update @udp_rate_v6 { ip6 saddr & ffff:ffff:ffff:ffff:: limit rate over 250/second burst 500 packets } counter drop")
		assert.NotContains(t, rules, "chain eim_nat_inbound")
		assert.Contains(t, logBuf.String(), `"event":"nftables_rules_rendered"`)
		assert.Contains(t, logBuf.String(), `"udp_flood_guard":true`)
	})

	t.Run("explicitly disabling UDP flood guard omits ingress rate limit chain", func(t *testing.T) {
		off := false
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPFloodGuard = &off

		rules, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		assert.NotContains(t, rules, "chain udp_ingress_guard")
		assert.NotContains(t, rules, "set udp_rate_v4")
	})

	t.Run("delegated free_port_fallback emits concatenated EIM OpenNAT maps and isolated NAT egress pool", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 443
		cfg.TunCIDR = "10.9.0.1/24"
		cfg.TunCIDR6 = "fd09::1/64"
		cfg.ExternalInterface = "eth0"
		cfg.FreePortFallback = true
		cfg.OpenNAT = true

		rules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{
			SystemPortRange: [2]uint16{32768, 60999},
		})
		require.NoError(t, err)
		assert.NotContains(t, rules, "chain udp_ingress_guard")

		// RFC 4787 Endpoint-Independent Mapping via concatenated address . port dynamic maps.
		assert.Contains(t, rules, "map eim_udp_v4")
		assert.Contains(t, rules, "type inet_service : ipv4_addr . inet_service")
		assert.Contains(t, rules, "timeout 3m")
		assert.Contains(t, rules, "map eim_udp_v6")
		assert.Contains(t, rules, "type inet_service : ipv6_addr . inet_service")
		assert.Contains(t, rules, "chain eim_nat_learn")
		assert.Contains(t, rules, "type filter hook postrouting priority srcnat + 10; policy accept;")
		assert.NotContains(t, rules, "ct status != snat")
		assert.Contains(t, rules, `meta nfproto ipv4 oifname "eth0" ct status snat ct original ip saddr 10.9.0.0/24 update @eim_udp_v4 { udp sport : ct original ip saddr . ct original proto-src }`)
		assert.Contains(t, rules, `meta nfproto ipv6 oifname "eth0" ct status snat ct original ip6 saddr fd09::/64 update @eim_udp_v6 { udp sport : ct original ip6 saddr . ct original proto-src }`)
		assert.Contains(t, rules, "chain eim_nat_inbound")
		assert.Contains(t, rules, "type nat hook prerouting priority dstnat + 5; policy accept;")
		assert.Contains(t, rules, "udp dport 443 return")
		assert.Contains(t, rules, `meta nfproto ipv4 iifname "eth0" fib daddr type local dnat ip to udp dport map @eim_udp_v4`)
		assert.Contains(t, rules, `meta nfproto ipv6 iifname "eth0" fib daddr type local dnat ip6 to udp dport map @eim_udp_v6`)
		assert.Contains(t, rules, `oifname "tsub0" ct state new ct status dnat limit rate over 2000/second burst 2000 packets counter drop`)
		assert.Contains(t, rules, `oifname "tsub0" ct status dnat accept`)

		// Egress TCP/UDP source ports are pinned into the collision-free NAT pool.
		assert.Contains(t, rules, `ip saddr 10.9.0.0/24 oifname "eth0" meta l4proto { tcp, udp } masquerade to :32768-60999`)
		assert.Contains(t, rules, `ip6 saddr fd09::/64 oifname "eth0" meta l4proto { tcp, udp } masquerade to :32768-60999`)
	})

	t.Run("NAT egress port pool subtracts server listening ports and lower delegated range", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 40000
		cfg.TCPPort = 0
		cfg.TLSMode = config.TLSModeNone
		cfg.ExternalInterface = "eth0"

		rules, err := netops.RenderNFTablesWithOptions(cfg, netops.NFTablesRenderOptions{
			SystemPortRange: [2]uint16{32768, 60999},
		})
		require.NoError(t, err)
		assert.Contains(t, rules, "masquerade to :40001-60999")

		// Even if host ip_local_port_range starts below 32768, delegated firewall keeps pool >= 32768.
		cfgDelegated := config.DefaultNodeConfig()
		cfgDelegated.PublicHost = "203.0.113.10"
		cfgDelegated.UDPPort = 443
		cfgDelegated.TCPPort = 0
		cfgDelegated.TLSMode = config.TLSModeNone
		cfgDelegated.FreePortFallback = true
		cfgDelegated.ExternalInterface = "eth0"

		rulesDelegated, err := netops.RenderNFTablesWithOptions(cfgDelegated, netops.NFTablesRenderOptions{
			SystemPortRange: [2]uint16{15000, 65535},
		})
		require.NoError(t, err)
		assert.Contains(t, rulesDelegated, "masquerade to :32768-65535")

		// HopRange is also subtracted so port-hopping prerouting redirects never overlap NAT egress ports.
		cfgHop := config.DefaultNodeConfig()
		cfgHop.PublicHost = "203.0.113.10"
		cfgHop.UDPPort = 443
		cfgHop.HopRange = config.HopRange{Start: 20000, End: 50000}
		cfgHop.ExternalInterface = "eth0"

		rulesHop, err := netops.RenderNFTablesWithOptions(cfgHop, netops.NFTablesRenderOptions{
			SystemPortRange: [2]uint16{32768, 60999},
		})
		require.NoError(t, err)
		assert.Contains(t, rulesHop, "masquerade to :50001-60999")

		// An exhausted pool narrower than MinNATPortPoolSize gracefully falls back to plain masquerade.
		rulesExhausted, err := netops.RenderNFTablesWithOptions(cfgHop, netops.NFTablesRenderOptions{
			SystemPortRange: [2]uint16{49900, 50100},
		})
		require.NoError(t, err)
		assert.NotContains(t, rulesExhausted, "masquerade to :")
	})
}

type degradingNFTRunner struct {
	rejectOpenNAT             bool
	rejectSourcePortIsolation bool
	calls                     []string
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
		if r.rejectOpenNAT && strings.Contains(text, "chain eim_nat_inbound") {
			return system.CommandResult{ExitCode: 1, Stderr: "Error: Could not process rule: Operation not supported"}, errors.New("dynamic dnat map unsupported")
		}
		if r.rejectSourcePortIsolation && strings.Contains(text, "masquerade to :") {
			return system.CommandResult{ExitCode: 1, Stderr: "Error: Could not process rule: Operation not supported"}, errors.New("masquerade range unsupported")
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
	t.Run("delegated free_port_fallback degrades open_nat while keeping source_port_isolation active", func(t *testing.T) {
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

		runner := &degradingNFTRunner{rejectOpenNAT: true}
		res, err := netops.ApplyNFTablesWithFallback(context.Background(), runner, nftFile, cfg, logger)
		require.NoError(t, err)
		assert.True(t, res.FirewallDelegated)
		assert.False(t, res.UDPFloodGuardActive)
		assert.True(t, res.FreePortFallbackActive)
		assert.False(t, res.OpenNATActive)
		assert.True(t, res.SourcePortIsolationActive)
		assert.Equal(t, []string{"open_nat"}, res.DegradedFeatures)
		assert.Contains(t, logBuf.String(), `"event":"nftables_feature_degraded"`)

		finalRules, err := os.ReadFile(nftFile)
		require.NoError(t, err)
		assert.NotContains(t, string(finalRules), "chain eim_nat_inbound")
		assert.Contains(t, string(finalRules), "masquerade to :")
	})

	t.Run("non-delegated mode keeps udp_flood_guard when source_port_isolation degrades", func(t *testing.T) {
		cfg := config.DefaultNodeConfig()
		cfg.PublicHost = "203.0.113.10"
		cfg.UDPPort = 15300
		cfg.UDPPortEnd = 15303
		cfg.TCPPort = 443

		nftFile := filepath.Join(t.TempDir(), "nftables.nft")
		initial, err := netops.RenderNFTables(cfg)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(nftFile, []byte(initial), 0o644))

		runner := &degradingNFTRunner{rejectSourcePortIsolation: true}
		res, err := netops.ApplyNFTablesWithFallback(context.Background(), runner, nftFile, cfg, nil)
		require.NoError(t, err)
		assert.False(t, res.FirewallDelegated)
		assert.True(t, res.UDPFloodGuardActive)
		assert.False(t, res.SourcePortIsolationActive)
		assert.Equal(t, []string{"source_port_isolation"}, res.DegradedFeatures)

		finalRules, err := os.ReadFile(nftFile)
		require.NoError(t, err)
		assert.Contains(t, string(finalRules), "chain udp_ingress_guard")
		assert.NotContains(t, string(finalRules), "masquerade to :")
		assert.Contains(t, string(finalRules), "masquerade\n")
	})
}
