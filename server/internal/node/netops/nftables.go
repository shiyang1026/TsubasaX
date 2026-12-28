package netops

import (
	"context"
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"slices"
	"strings"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	NFTTableName         = "tsubasax_node"
	FakeTCPSYNRateLimit  = "15/second"
	FakeTCPSYNRateBurst  = 30
	FakeTCPSYNSetSize    = 65535
	FakeTCPSYNSetTimeout = "1m"

	// Upstream tsubasa netcfg/serverrules.go stranger mark and rate limits.
	StrangerMarkHex       = "0x233300"
	UDPStrangerRateLimit  = "1000/second"
	UDPStrangerRateBurst  = 2000
	UDPStrangersRateLimit = "10000/second"
	UDPStrangersRateBurst = 10000
	UDPStrangerSetSize    = 16384
	UDPStrangerSetTimeout = "10s"

	FreePortSetSize    = 4096
	FreePortSetTimeout = "1m"

	OpenNATMapSize    = 65535
	OpenNATMapTimeout = "2h"

	// Upstream tsubasa netcfg/lent.go CVE-2021-3773 source-port isolation defaults
	// and relay/freeports.go SparePorts range (10000-32767).
	LentHostsSetSize    = 65535
	DefaultSysPortFirst = 32768
	DefaultSysPortLast  = 60999
	SparePortFirst      = 10000
	SparePortLast       = 32767
)

type NFTablesRenderOptions struct {
	DisableUDPFloodGuard    bool
	DisableFreePortFallback bool
	DisableOpenNAT          bool
	DisableLentDynamic      bool
	SystemPortRange         [2]int
	Logger                  *slog.Logger
}

type NFTablesApplyResult struct {
	FirewallDelegated      bool
	UDPFloodGuardActive    bool
	FreePortFallbackActive bool
	OpenNATActive          bool
	LentDynamicActive      bool
	LentStaticActive       bool
	DegradedFeatures       []string
}

type NFTablesFeaturesStatus struct {
	HasUDPFloodGuard    bool
	HasFreePortFallback bool
	HasOpenNAT          bool
	HasLentDynamic      bool
	HasLentStatic       bool
}

type TsubasaFirewallStatus struct {
	TableName           string
	Present             bool
	HasStrangerGuard    bool
	HasFreePortRedirect bool
}

// RenderNFTables generates a standalone inet table for tsubasax-node that coexists with
// Docker, UFW, and firewalld. It uses `table inet tsubasax_node; delete table inet tsubasax_node`
// before re-creating the table so reloads are atomic and idempotent across all nftables
// versions (including nft < 1.0.7 where `destroy table` is unavailable).
func RenderNFTables(cfg config.NodeConfig) (string, error) {
	return RenderNFTablesWithOptions(cfg, NFTablesRenderOptions{})
}

func RenderNFTablesWithOptions(cfg config.NodeConfig, opts NFTablesRenderOptions) (string, error) {
	if err := cfg.Validate(); err != nil {
		return "", fmt.Errorf("validate config for nftables: %w", err)
	}
	v4Prefix, err := netip.ParsePrefix(strings.TrimSpace(cfg.TunCIDR))
	if err != nil {
		return "", fmt.Errorf("parse tun_cidr: %w", err)
	}
	v4Net := v4Prefix.Masked().String()

	var v6Net string
	if raw6 := strings.TrimSpace(cfg.TunCIDR6); raw6 != "" {
		v6Prefix, perr := netip.ParsePrefix(raw6)
		if perr != nil {
			return "", fmt.Errorf("parse tun_cidr6: %w", perr)
		}
		v6Net = v6Prefix.Masked().String()
	}

	udpListenPorts := collectUDPListenPorts(cfg)
	udpIngressPorts := collectUDPIngressPorts(cfg)
	delegatedFirewall := cfg.DelegatesHostFirewall()
	udpFloodActive := !delegatedFirewall && cfg.EffectiveUDPFloodGuard() && !opts.DisableUDPFloodGuard && len(udpListenPorts) > 0
	freePortActive := false
	openNATActive := cfg.OpenNAT && !opts.DisableOpenNAT
	needsStrangerChain := udpFloodActive || freePortActive || openNATActive

	ownPorts := collectServerOwnPorts(cfg)
	sysFirst, sysLast := resolveSystemPortRange(opts.SystemPortRange)
	if delegatedFirewall && sysFirst <= SparePortLast && sysLast > SparePortLast {
		// Keep remapped ephemeral ports clear of tsubasa-tun's SparePorts range (10000-32767).
		sysFirst = SparePortLast + 1
	}
	lentFirst, lentLast := computeLentPortRange(sysFirst, sysLast, ownPorts)
	lentDynamicActive := !opts.DisableLentDynamic && lentLast >= lentFirst
	lentStaticActive := !lentDynamicActive && (len(ownPorts) > 0 || delegatedFirewall) && lentLast >= lentFirst

	var b strings.Builder
	b.WriteString("#!/usr/sbin/nft -f\n")
	b.WriteString("# Managed by tsubasax-node. Isolated table: never flushes host ruleset.\n")
	fmt.Fprintf(&b, "table inet %s\n", NFTTableName)
	fmt.Fprintf(&b, "delete table inet %s\n\n", NFTTableName)
	fmt.Fprintf(&b, "table inet %s {\n", NFTTableName)

	if needsStrangerChain {
		writeUDPStrangerChain(&b)
	}

	if udpFloodActive {
		writeUDPFloodGuardChains(&b, udpIngressPorts, udpListenPorts)
	}

	if cfg.HopRange.Enabled() {
		b.WriteString("    chain prerouting {\n")
		b.WriteString("        type nat hook prerouting priority dstnat; policy accept;\n")
		if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
			fmt.Fprintf(&b, "        iifname %q udp dport %d-%d counter redirect to :%d\n",
				ext, cfg.HopRange.Start, cfg.HopRange.End, cfg.UDPPort)
		} else {
			fmt.Fprintf(&b, "        iifname != { \"lo\", %q } udp dport %d-%d counter redirect to :%d\n",
				cfg.TunName, cfg.HopRange.Start, cfg.HopRange.End, cfg.UDPPort)
		}
		b.WriteString("    }\n\n")
	}

	if openNATActive {
		writeOpenNATRules(&b, cfg, v4Net, v6Net)
	}

	if lentDynamicActive {
		writeLentDynamicRules(&b, cfg, v4Net, v6Net, ownPorts, lentFirst, lentLast, delegatedFirewall)
	}

	b.WriteString("    chain postrouting {\n")
	b.WriteString("        type nat hook postrouting priority srcnat; policy accept;\n")
	if lentStaticActive {
		writeLentStaticRules(&b, cfg, v4Net, v6Net, ownPorts, lentFirst, lentLast, delegatedFirewall)
	}
	if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
		fmt.Fprintf(&b, "        ip saddr %s oifname %q masquerade\n", v4Net, ext)
		if v6Net != "" {
			fmt.Fprintf(&b, "        ip6 saddr %s oifname %q masquerade\n", v6Net, ext)
		}
	} else {
		fmt.Fprintf(&b, "        ip saddr %s oifname != %q masquerade\n", v4Net, cfg.TunName)
		if v6Net != "" {
			fmt.Fprintf(&b, "        ip6 saddr %s oifname != %q masquerade\n", v6Net, cfg.TunName)
		}
	}
	b.WriteString("    }\n\n")

	b.WriteString("    chain forward {\n")
	b.WriteString("        type filter hook forward priority filter; policy accept;\n")
	fmt.Fprintf(&b, "        iifname %q accept\n", cfg.TunName)
	fmt.Fprintf(&b, "        oifname %q ct state established,related accept\n", cfg.TunName)
	if openNATActive {
		fmt.Fprintf(&b, "        oifname %q ct status dnat accept\n", cfg.TunName)
	}
	b.WriteString("    }\n")

	// Bound per-source-IP new TCP SYN rate on FakeTCP ports so unauthenticated scanners
	// cannot exhaust upstream sitestack's concurrent flow cap; established FakeTCP data
	// segments (PSH+ACK) are unaffected because only pure SYN packets are matched.
	if cfg.WireUsesFakeTCP() {
		portSpec := cfg.UDPPortDisplay()
		b.WriteString("\n")
		b.WriteString("    set faketcp_syn_limit_v4 {\n")
		b.WriteString("        type ipv4_addr\n")
		fmt.Fprintf(&b, "        size %d\n", FakeTCPSYNSetSize)
		b.WriteString("        flags dynamic, timeout\n")
		fmt.Fprintf(&b, "        timeout %s\n", FakeTCPSYNSetTimeout)
		b.WriteString("    }\n\n")

		b.WriteString("    set faketcp_syn_limit_v6 {\n")
		b.WriteString("        type ipv6_addr\n")
		fmt.Fprintf(&b, "        size %d\n", FakeTCPSYNSetSize)
		b.WriteString("        flags dynamic, timeout\n")
		fmt.Fprintf(&b, "        timeout %s\n", FakeTCPSYNSetTimeout)
		b.WriteString("    }\n\n")

		b.WriteString("    chain input {\n")
		b.WriteString("        type filter hook input priority filter; policy accept;\n")
		fmt.Fprintf(&b, "        meta nfproto ipv4 iifname != \"lo\" iifname != %q tcp dport %s tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v4 { ip saddr limit rate over %s burst %d packets } counter drop\n",
			cfg.TunName, portSpec, FakeTCPSYNRateLimit, FakeTCPSYNRateBurst)
		fmt.Fprintf(&b, "        meta nfproto ipv6 iifname != \"lo\" iifname != %q tcp dport %s tcp flags & (fin|syn|rst|ack) == syn update @faketcp_syn_limit_v6 { ip6 saddr limit rate over %s burst %d packets } counter drop\n",
			cfg.TunName, portSpec, FakeTCPSYNRateLimit, FakeTCPSYNRateBurst)
		b.WriteString("    }\n")
	}
	b.WriteString("}\n")

	if opts.Logger != nil {
		opts.Logger.Info("rendered nftables ruleset",
			logging.KeyEvent, "nftables_rules_rendered",
			"table", NFTTableName,
			"firewall_delegated", delegatedFirewall,
			"udp_flood_guard", udpFloodActive,
			"free_port_fallback", freePortActive,
			"open_nat", openNATActive,
			"lent_dynamic", lentDynamicActive,
			"lent_static", lentStaticActive,
			"faketcp_syn_limit", cfg.WireUsesFakeTCP(),
			"hop_range", cfg.HopRange.String(),
		)
	}
	return b.String(), nil
}

func writeUDPStrangerChain(b *strings.Builder) {
	b.WriteString("    set udp_stranger_seen4 {\n")
	b.WriteString("        type ipv4_addr\n")
	fmt.Fprintf(b, "        size %d\n", UDPStrangerSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", UDPStrangerSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    set udp_stranger_seen6 {\n")
	b.WriteString("        type ipv6_addr\n")
	fmt.Fprintf(b, "        size %d\n", UDPStrangerSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", UDPStrangerSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    chain udp_stranger {\n")
	fmt.Fprintf(b, "        update @udp_stranger_seen4 { ip saddr limit rate over %s burst %d packets } counter drop\n",
		UDPStrangerRateLimit, UDPStrangerRateBurst)
	fmt.Fprintf(b, "        update @udp_stranger_seen6 { ip6 saddr and ffff:ffff:ffff:ffff:: limit rate over %s burst %d packets } counter drop\n",
		UDPStrangerRateLimit, UDPStrangerRateBurst)
	fmt.Fprintf(b, "        limit rate over %s burst %d packets counter drop\n",
		UDPStrangersRateLimit, UDPStrangersRateBurst)
	b.WriteString("    }\n\n")
}

// writeUDPFloodGuardChains rate-limits unestablished UDP packets from unknown senders
// while leaving established sessions untouched; under a look, replies marked with
// StrangerMark (0x233300) keep the flow tagged as stranger so probes cannot bypass limits.
func writeUDPFloodGuardChains(b *strings.Builder, ingressPorts, listenPorts []string) {
	ingressExpr := formatNFTPortExpr(ingressPorts)
	listenExpr := formatNFTPortExpr(listenPorts)

	b.WriteString("    chain udp_flood_in {\n")
	b.WriteString("        type filter hook prerouting priority -150; policy accept;\n")
	fmt.Fprintf(b, "        ct state new udp dport %s fib daddr type local jump udp_stranger\n", ingressExpr)
	fmt.Fprintf(b, "        ct mark %s jump udp_stranger\n", StrangerMarkHex)
	b.WriteString("    }\n\n")

	b.WriteString("    chain udp_flood_out {\n")
	b.WriteString("        type filter hook output priority 0; policy accept;\n")
	fmt.Fprintf(b, "        meta mark %s udp sport %s ct original proto-dst != %s drop\n", StrangerMarkHex, listenExpr, listenExpr)
	fmt.Fprintf(b, "        meta mark %s udp sport %s ct mark set meta mark\n", StrangerMarkHex, listenExpr)
	b.WriteString("    }\n\n")
}

// writeLentDynamicRules prevents tunnel clients from masquerading out through
// server, host service, or delegated SparePorts (10000-32767) ports (CVE-2021-3773),
// matching upstream netcfg/lent.go. Only the first packet of each conntrack flow
// traverses these NAT hooks.
func writeLentDynamicRules(b *strings.Builder, cfg config.NodeConfig, v4Net, v6Net string, ownPorts []uint16, first, last int, protectSpareRange bool) {
	b.WriteString("    set lent_hosts {\n")
	b.WriteString("        type inet_proto . inet_service\n")
	fmt.Fprintf(b, "        size %d\n", LentHostsSetSize)
	b.WriteString("        flags dynamic\n")
	if len(ownPorts) > 0 {
		elems := make([]string, 0, len(ownPorts)*2)
		for _, p := range ownPorts {
			elems = append(elems, fmt.Sprintf("udp . %d", p), fmt.Sprintf("tcp . %d", p))
		}
		fmt.Fprintf(b, "        elements = { %s }\n", strings.Join(elems, ", "))
	}
	b.WriteString("    }\n\n")

	b.WriteString("    chain lent_asked {\n")
	b.WriteString("        type nat hook prerouting priority -94; policy accept;\n")
	b.WriteString("        meta l4proto != { tcp, udp } return\n")
	b.WriteString("        fib daddr type != local return\n")
	b.WriteString("        socket transparent { 0, 1 } add @lent_hosts { meta l4proto . th dport }\n")
	b.WriteString("    }\n\n")

	outMatch := fmt.Sprintf("oifname != %q", cfg.TunName)
	if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
		outMatch = fmt.Sprintf("oifname %q", ext)
	}

	b.WriteString("    chain lent_lends {\n")
	b.WriteString("        type nat hook postrouting priority 99; policy accept;\n")
	b.WriteString("        meta l4proto != { tcp, udp } return\n")
	if protectSpareRange {
		// tsubasa-tun draws unbound SparePorts from 10000-32767 when firewall=true,
		// so socket transparent in lent_asked cannot observe them; guard the range explicitly.
		fmt.Fprintf(b, "        ip saddr %s %s udp sport %d-%d masquerade to :%d-%d\n", v4Net, outMatch, SparePortFirst, SparePortLast, first, last)
		if v6Net != "" {
			fmt.Fprintf(b, "        ip6 saddr %s %s udp sport %d-%d masquerade to :%d-%d\n", v6Net, outMatch, SparePortFirst, SparePortLast, first, last)
		}
	}
	b.WriteString("        meta l4proto . th sport != @lent_hosts return\n")
	fmt.Fprintf(b, "        ip saddr %s %s meta l4proto { tcp, udp } masquerade to :%d-%d\n", v4Net, outMatch, first, last)
	if v6Net != "" {
		fmt.Fprintf(b, "        ip6 saddr %s %s meta l4proto { tcp, udp } masquerade to :%d-%d\n", v6Net, outMatch, first, last)
	}
	b.WriteString("    }\n\n")
}

// writeLentStaticRules provides kernel-portable CVE-2021-3773 protection for the
// server's own listening ports (and delegated SparePorts range) when nft_socket
// is unavailable, matching upstream netcfg/hostnet.go gatewayNftRules.
func writeLentStaticRules(b *strings.Builder, cfg config.NodeConfig, v4Net, v6Net string, ownPorts []uint16, first, last int, protectSpareRange bool) {
	outMatch := fmt.Sprintf("oifname != %q", cfg.TunName)
	if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
		outMatch = fmt.Sprintf("oifname %q", ext)
	}
	if protectSpareRange {
		fmt.Fprintf(b, "        ip saddr %s %s udp sport %d-%d masquerade to :%d-%d\n", v4Net, outMatch, SparePortFirst, SparePortLast, first, last)
		if v6Net != "" {
			fmt.Fprintf(b, "        ip6 saddr %s %s udp sport %d-%d masquerade to :%d-%d\n", v6Net, outMatch, SparePortFirst, SparePortLast, first, last)
		}
	}
	runs := formatPortRuns(ownPorts)
	if len(runs) == 0 {
		return
	}
	portSet := "{ " + strings.Join(runs, ", ") + " }"
	for _, proto := range []string{"udp", "tcp"} {
		fmt.Fprintf(b, "        ip saddr %s %s %s sport %s masquerade to :%d-%d\n", v4Net, outMatch, proto, portSet, first, last)
		if v6Net != "" {
			fmt.Fprintf(b, "        ip6 saddr %s %s %s sport %s masquerade to :%d-%d\n", v6Net, outMatch, proto, portSet, first, last)
		}
	}
}

func collectServerOwnPorts(cfg config.NodeConfig) []uint16 {
	var ports []uint16
	if cfg.UDPPort > 0 {
		end := cfg.EffectiveUDPPortEnd()
		for p := cfg.UDPPort; ; p++ {
			ports = append(ports, p)
			if p == end {
				break
			}
		}
	}
	if cfg.TCPPort > 0 {
		ports = append(ports, cfg.TCPPort)
	}
	if first, last, ok := cfg.CarryPorts(); ok {
		for p := first; ; p++ {
			ports = append(ports, p)
			if p == last {
				break
			}
		}
	}
	slices.Sort(ports)
	return slices.Compact(ports)
}

func resolveSystemPortRange(override [2]int) (first, last int) {
	if override[0] > 0 && override[0] < override[1] && override[1] < 65535 {
		return override[0], override[1]
	}
	first, last = DefaultSysPortFirst, DefaultSysPortLast
	if raw, err := os.ReadFile("/proc/sys/net/ipv4/ip_local_port_range"); err == nil {
		var a, z int
		if n, _ := fmt.Sscan(string(raw), &a, &z); n == 2 && a > 0 && a < z && z < 65535 {
			return a, z
		}
	}
	return first, last
}

// computeLentPortRange picks the widest contiguous range inside [first, last]
// that excludes every port in own (matching upstream netcfg.lentPorts).
func computeLentPortRange(first, last int, own []uint16) (from, to int) {
	from, to = first, first-1
	at := first
	sorted := slices.Clone(own)
	slices.Sort(sorted)
	sorted = slices.Compact(sorted)
	for _, p := range sorted {
		pi := int(p)
		if pi < first {
			continue
		}
		if pi > last+1 {
			break
		}
		if pi-at > to-from+1 {
			from, to = at, pi-1
		}
		at = pi + 1
	}
	if (last+1)-at > to-from+1 {
		from, to = at, last
	}
	return from, to
}

func formatPortRuns(ports []uint16) []string {
	if len(ports) == 0 {
		return nil
	}
	sorted := slices.Compact(slices.Sorted(slices.Values(ports)))
	var runs []string
	for i := 0; i < len(sorted); {
		j := i + 1
		for j < len(sorted) && sorted[j] == sorted[j-1]+1 {
			j++
		}
		if j-i > 1 {
			runs = append(runs, fmt.Sprintf("%d-%d", sorted[i], sorted[j-1]))
		} else {
			runs = append(runs, fmt.Sprintf("%d", sorted[i]))
		}
		i = j
	}
	return runs
}

// writeOpenNATRules emits Endpoint-Independent (Full-Cone) UDP NAT maps matching
// upstream netcfg/opennat.go (separate address and port maps for nft 1.0.9 IPv6 compatibility).
func writeOpenNATRules(b *strings.Builder, cfg config.NodeConfig, v4Net, v6Net string) {
	writeMaps := func(fam, addrType string) {
		fmt.Fprintf(b, "    map open_nat_%s_who {\n", fam)
		fmt.Fprintf(b, "        type inet_service : %s\n", addrType)
		fmt.Fprintf(b, "        size %d\n", OpenNATMapSize)
		b.WriteString("        flags dynamic, timeout\n")
		fmt.Fprintf(b, "        timeout %s\n", OpenNATMapTimeout)
		b.WriteString("    }\n\n")

		fmt.Fprintf(b, "    map open_nat_%s_port {\n", fam)
		b.WriteString("        type inet_service : inet_service\n")
		fmt.Fprintf(b, "        size %d\n", OpenNATMapSize)
		b.WriteString("        flags dynamic, timeout\n")
		fmt.Fprintf(b, "        timeout %s\n", OpenNATMapTimeout)
		b.WriteString("    }\n\n")
	}

	writeMaps("ip", "ipv4_addr")
	if v6Net != "" {
		writeMaps("ip6", "ipv6_addr")
	}

	ext := strings.TrimSpace(cfg.ExternalInterface)
	outMatch := fmt.Sprintf("oifname != %q", cfg.TunName)
	inReturn := fmt.Sprintf("iifname { \"lo\", %q } return", cfg.TunName)
	if ext != "" {
		outMatch = fmt.Sprintf("oifname %q", ext)
		inReturn = fmt.Sprintf("iifname != %q return", ext)
	}

	b.WriteString("    chain open_nat_goes {\n")
	b.WriteString("        type filter hook postrouting priority 110; policy accept;\n")
	b.WriteString("        ct state != new accept\n")
	fmt.Fprintf(b, "        ip daddr %s ct status dnat jump udp_stranger\n", v4Net)
	if v6Net != "" {
		fmt.Fprintf(b, "        ip6 daddr %s ct status dnat jump udp_stranger\n", v6Net)
	}
	b.WriteString("        ct status confirmed accept\n")
	fmt.Fprintf(b, "        %s meta l4proto udp ct original ip saddr %s delete @open_nat_ip_who { udp sport : ct original ip saddr } add @open_nat_ip_who { udp sport : ct original ip saddr }\n", outMatch, v4Net)
	fmt.Fprintf(b, "        %s meta l4proto udp ct original ip saddr %s delete @open_nat_ip_port { udp sport : ct original proto-src } add @open_nat_ip_port { udp sport : ct original proto-src }\n", outMatch, v4Net)
	if v6Net != "" {
		fmt.Fprintf(b, "        %s meta l4proto udp ct original ip6 saddr %s delete @open_nat_ip6_who { udp sport : ct original ip6 saddr } add @open_nat_ip6_who { udp sport : ct original ip6 saddr }\n", outMatch, v6Net)
		fmt.Fprintf(b, "        %s meta l4proto udp ct original ip6 saddr %s delete @open_nat_ip6_port { udp sport : ct original proto-src } add @open_nat_ip6_port { udp sport : ct original proto-src }\n", outMatch, v6Net)
	}
	b.WriteString("    }\n\n")

	b.WriteString("    chain open_nat_comes {\n")
	b.WriteString("        type nat hook prerouting priority -95; policy accept;\n")
	b.WriteString("        meta l4proto != udp return\n")
	fmt.Fprintf(b, "        %s\n", inReturn)
	b.WriteString("        fib daddr type != local return\n")
	b.WriteString("        socket transparent { 0, 1 } return\n")
	b.WriteString("        dnat ip to udp dport map @open_nat_ip_who : udp dport map @open_nat_ip_port\n")
	if v6Net != "" {
		b.WriteString("        dnat ip6 to udp dport map @open_nat_ip6_who : udp dport map @open_nat_ip6_port\n")
	}
	b.WriteString("    }\n\n")
}

func collectUDPListenPorts(cfg config.NodeConfig) []string {
	var ports []string
	if cfg.WireUsesUDP() {
		ports = append(ports, cfg.UDPPortDisplay())
	}
	if first, last, ok := cfg.CarryPorts(); ok {
		if last > first {
			ports = append(ports, fmt.Sprintf("%d-%d", first, last))
		} else {
			ports = append(ports, fmt.Sprintf("%d", first))
		}
	}
	return ports
}

func collectUDPIngressPorts(cfg config.NodeConfig) []string {
	ports := collectUDPListenPorts(cfg)
	if cfg.HopRange.Enabled() {
		ports = append(ports, cfg.HopRange.String())
	}
	return ports
}

func formatNFTPortExpr(entries []string) string {
	if len(entries) == 1 {
		return entries[0]
	}
	return "{ " + strings.Join(entries, ", ") + " }"
}

func ApplyNFTables(ctx context.Context, runner system.Runner, filePath string) error {
	if _, err := runner.Run(ctx, "nft", "-c", "-f", filePath); err != nil {
		return fmt.Errorf("validate nftables ruleset %s: %w", filePath, err)
	}
	if _, err := runner.Run(ctx, "nft", "-f", filePath); err != nil {
		return fmt.Errorf("apply nftables ruleset %s: %w", filePath, err)
	}
	return nil
}

// ApplyNFTablesWithFallback validates and applies nftables rules for cfg, progressively
// degrading optional kernel-dependent features (lent_port_guard -> open_nat -> udp_flood_guard)
// when an older Linux kernel or nftables version lacks nft_socket or dynamic maps.
func ApplyNFTablesWithFallback(
	ctx context.Context,
	runner system.Runner,
	filePath string,
	cfg config.NodeConfig,
	logger *slog.Logger,
) (NFTablesApplyResult, error) {
	if logger == nil {
		logger = slog.Default()
	}
	delegated := cfg.DelegatesHostFirewall()
	hasUDPListen := len(collectUDPListenPorts(cfg)) > 0
	hasOwnPorts := len(collectServerOwnPorts(cfg)) > 0

	err := ApplyNFTables(ctx, runner, filePath)
	if err == nil {
		return NFTablesApplyResult{
			FirewallDelegated:      delegated,
			UDPFloodGuardActive:    !delegated && cfg.EffectiveUDPFloodGuard() && hasUDPListen,
			FreePortFallbackActive: delegated,
			OpenNATActive:          cfg.OpenNAT,
			LentDynamicActive:      true,
		}, nil
	}
	if isNFTPermissionError(err) {
		logger.Error("failed to apply nftables ruleset due to insufficient privileges",
			logging.KeyEvent, "nftables_apply_failed",
			"path", filePath,
			logging.KeyErr, err,
		)
		return NFTablesApplyResult{}, err
	}

	opts := NFTablesRenderOptions{Logger: logger}
	var degraded []string
	lastErr := err

	type degradeStep struct {
		name    string
		enabled func() bool
		apply   func(*NFTablesRenderOptions)
	}
	steps := []degradeStep{
		{
			name:    "lent_port_guard",
			enabled: func() bool { return !opts.DisableLentDynamic },
			apply:   func(o *NFTablesRenderOptions) { o.DisableLentDynamic = true },
		},
		{
			name:    "open_nat",
			enabled: func() bool { return cfg.OpenNAT && !opts.DisableOpenNAT },
			apply:   func(o *NFTablesRenderOptions) { o.DisableOpenNAT = true },
		},
		{
			name: "udp_flood_guard",
			enabled: func() bool {
				return !delegated && cfg.EffectiveUDPFloodGuard() && hasUDPListen && !opts.DisableUDPFloodGuard
			},
			apply: func(o *NFTablesRenderOptions) { o.DisableUDPFloodGuard = true },
		},
	}

	for _, step := range steps {
		if !step.enabled() {
			continue
		}
		step.apply(&opts)
		degraded = append(degraded, step.name)
		logger.Warn("host nftables rejected optional feature; retrying with degraded ruleset",
			logging.KeyEvent, "nftables_feature_degraded",
			"feature", step.name,
			"path", filePath,
			logging.KeyErr, lastErr,
		)
		rendered, rerr := RenderNFTablesWithOptions(cfg, opts)
		if rerr != nil {
			return NFTablesApplyResult{}, rerr
		}
		if werr := system.WriteFileAtomic(filePath, []byte(rendered), 0o644); werr != nil {
			return NFTablesApplyResult{}, werr
		}
		aerr := ApplyNFTables(ctx, runner, filePath)
		if aerr == nil {
			return NFTablesApplyResult{
				FirewallDelegated:      delegated,
				UDPFloodGuardActive:    !delegated && cfg.EffectiveUDPFloodGuard() && !opts.DisableUDPFloodGuard && hasUDPListen,
				FreePortFallbackActive: delegated,
				OpenNATActive:          cfg.OpenNAT && !opts.DisableOpenNAT,
				LentDynamicActive:      !opts.DisableLentDynamic,
				LentStaticActive:       opts.DisableLentDynamic && (hasOwnPorts || delegated),
				DegradedFeatures:       degraded,
			}, nil
		}
		lastErr = aerr
		if isNFTPermissionError(aerr) {
			break
		}
	}

	logger.Error("failed to apply nftables ruleset",
		logging.KeyEvent, "nftables_apply_failed",
		"path", filePath,
		"degraded_features", degraded,
		logging.KeyErr, lastErr,
	)
	return NFTablesApplyResult{}, lastErr
}

func isNFTPermissionError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "operation not permitted") || strings.Contains(msg, "permission denied")
}

func InspectNFTablesFeatures(ctx context.Context, runner system.Runner) (NFTablesFeaturesStatus, bool, error) {
	if runner == nil {
		return NFTablesFeaturesStatus{}, false, nil
	}
	res, err := runner.Run(ctx, "nft", "list", "table", "inet", NFTTableName)
	if err != nil {
		return NFTablesFeaturesStatus{}, false, err
	}
	out := res.Stdout
	hasLentDynamic := strings.Contains(out, "chain lent_lends")
	hasLentStatic := !hasLentDynamic && strings.Contains(out, "masquerade to :")
	return NFTablesFeaturesStatus{
		HasUDPFloodGuard:    strings.Contains(out, "chain udp_flood_in"),
		HasFreePortFallback: strings.Contains(out, "chain free_port_fallback"),
		HasOpenNAT:          strings.Contains(out, "chain open_nat_comes"),
		HasLentDynamic:      hasLentDynamic,
		HasLentStatic:       hasLentStatic,
	}, true, nil
}

// InspectTsubasaFirewallTable checks the isolated table inet tsubasa_<udpPort>
// created by tsubasa-tun when firewall = true is delegated for free_port_fallback.
func InspectTsubasaFirewallTable(ctx context.Context, runner system.Runner, udpPort uint16) (TsubasaFirewallStatus, error) {
	tableName := fmt.Sprintf("tsubasa_%d", udpPort)
	status := TsubasaFirewallStatus{TableName: tableName}
	if runner == nil || udpPort == 0 {
		return status, nil
	}
	res, err := runner.Run(ctx, "nft", "list", "table", "inet", tableName)
	if err != nil {
		return status, err
	}
	status.Present = true
	status.HasStrangerGuard = strings.Contains(res.Stdout, "chain comes")
	status.HasFreePortRedirect = strings.Contains(res.Stdout, "chain nobodys")
	return status, nil
}

func HasNFTablesTable(ctx context.Context, runner system.Runner) (bool, error) {
	res, err := runner.Run(ctx, "nft", "list", "tables")
	if err != nil {
		return false, err
	}
	target := "table inet " + NFTTableName
	for line := range strings.SplitSeq(res.Stdout, "\n") {
		if strings.TrimSpace(line) == target {
			return true, nil
		}
	}
	return false, nil
}

func RemoveNFTables(ctx context.Context, runner system.Runner) error {
	exists, err := HasNFTablesTable(ctx, runner)
	if err != nil {
		return err
	}
	if !exists {
		return nil
	}
	if _, err := runner.Run(ctx, "nft", "delete", "table", "inet", NFTTableName); err != nil {
		return fmt.Errorf("delete nftables table inet %s: %w", NFTTableName, err)
	}
	return nil
}

func DetectExternalInterface(ctx context.Context, runner system.Runner) (string, error) {
	res, err := runner.Run(ctx, "ip", "-4", "route", "show", "default")
	if err != nil {
		return "", err
	}
	return ParseDefaultRouteInterface(res.Stdout), nil
}

func ParseDefaultRouteInterface(routeOutput string) string {
	for line := range strings.SplitSeq(routeOutput, "\n") {
		fields := strings.Fields(line)
		for i := 0; i < len(fields)-1; i++ {
			if fields[i] == "dev" {
				cand := strings.TrimSpace(fields[i+1])
				if config.ValidateInterfaceName(cand) == nil {
					return cand
				}
			}
		}
	}
	return ""
}
