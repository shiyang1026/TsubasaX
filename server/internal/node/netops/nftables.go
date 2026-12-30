package netops

import (
	"context"
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"slices"
	"strconv"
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

	// Per-source and aggregate new-UDP ingress rate limits for non-delegated hosts.
	UDPIngressPerIPRate   = "250/second"
	UDPIngressPerIPBurst  = 500
	UDPIngressGlobalRate  = "5000/second"
	UDPIngressGlobalBurst = 5000
	UDPIngressSetSize     = 32768
	UDPIngressSetTimeout  = "30s"

	// RFC 4787 Endpoint-Independent Mapping (Full-Cone UDP NAT) table parameters.
	EIMMapSize       = 32768
	EIMMapTimeout    = "3m"
	EIMInboundRate   = "2000/second"
	EIMInboundBurst  = 2000
	EIMMapPriority   = "dstnat + 5"
	EIMLearnPriority = "srcnat + 10"

	// Default IANA dynamic/private ephemeral range for isolated NAT egress ports.
	DefaultNATPortPoolLo      uint16 = 49152
	DefaultNATPortPoolHi      uint16 = 65000
	DelegatedReservedUDPFloor uint16 = 32768
	MinNATPortPoolSize               = 256
)

type portInterval struct {
	start uint16
	end   uint16
}

func (p portInterval) width() int {
	if p.end < p.start {
		return 0
	}
	return int(p.end) - int(p.start) + 1
}

type NFTablesRenderOptions struct {
	DisableUDPFloodGuard       bool
	DisableOpenNAT             bool
	DisableSourcePortIsolation bool
	DisableConfusedTCPGuard    bool
	SystemPortRange            [2]uint16
	Logger                     *slog.Logger
}

type NFTablesApplyResult struct {
	FirewallDelegated         bool
	UDPFloodGuardActive       bool
	FreePortFallbackActive    bool
	OpenNATActive             bool
	SourcePortIsolationActive bool
	ConfusedTCPGuardActive    bool
	DegradedFeatures          []string
}

type NFTablesFeaturesStatus struct {
	HasUDPFloodGuard       bool
	HasOpenNAT             bool
	HasSourcePortIsolation bool
	HasConfusedTCPGuard    bool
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
	openNATActive := cfg.OpenNAT && !opts.DisableOpenNAT

	natPool, hasSafePool := resolveSourcePortPool(cfg, delegatedFirewall, opts.SystemPortRange)
	sourcePortIsolationActive := !opts.DisableSourcePortIsolation && hasSafePool
	confusedTCPGuardActive := !opts.DisableConfusedTCPGuard

	var b strings.Builder
	b.WriteString("#!/usr/sbin/nft -f\n")
	b.WriteString("# Managed by tsubasax-node. Isolated table: never flushes host ruleset.\n")
	fmt.Fprintf(&b, "table inet %s\n", NFTTableName)
	fmt.Fprintf(&b, "delete table inet %s\n\n", NFTTableName)
	fmt.Fprintf(&b, "table inet %s {\n", NFTTableName)

	if udpFloodActive {
		writeUDPIngressGuard(&b, udpIngressPorts)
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
		writeEIMNATRules(&b, cfg, v4Net, v6Net, udpIngressPorts)
	}

	b.WriteString("    chain postrouting {\n")
	b.WriteString("        type nat hook postrouting priority srcnat; policy accept;\n")
	outMatch := formatExternalOutMatch(cfg)
	if sourcePortIsolationActive {
		fmt.Fprintf(&b, "        ip saddr %s %s meta l4proto { tcp, udp } masquerade to :%d-%d\n", v4Net, outMatch, natPool.start, natPool.end)
		if v6Net != "" {
			fmt.Fprintf(&b, "        ip6 saddr %s %s meta l4proto { tcp, udp } masquerade to :%d-%d\n", v6Net, outMatch, natPool.start, natPool.end)
		}
	}
	fmt.Fprintf(&b, "        ip saddr %s %s masquerade\n", v4Net, outMatch)
	if v6Net != "" {
		fmt.Fprintf(&b, "        ip6 saddr %s %s masquerade\n", v6Net, outMatch)
	}
	b.WriteString("    }\n\n")

	b.WriteString("    chain forward {\n")
	b.WriteString("        type filter hook forward priority filter; policy accept;\n")
	fmt.Fprintf(&b, "        iifname %q accept\n", cfg.TunName)
	fmt.Fprintf(&b, "        oifname %q ct state established,related accept\n", cfg.TunName)
	if openNATActive {
		fmt.Fprintf(&b, "        oifname %q ct state new ct status dnat limit rate over %s burst %d packets counter drop\n",
			cfg.TunName, EIMInboundRate, EIMInboundBurst)
		fmt.Fprintf(&b, "        oifname %q ct status dnat accept\n", cfg.TunName)
	}
	b.WriteString("    }\n")

	if confusedTCPGuardActive {
		writeConfusedTCPGuard(&b)
	}

	// Bound per-source-IP new TCP SYN rate on FakeTCP ports so unauthenticated scanners
	// cannot exhaust concurrent TCP flow capacity while leaving established traffic untouched.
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
			"free_port_fallback", delegatedFirewall,
			"open_nat", openNATActive,
			"source_port_isolation", sourcePortIsolationActive,
			"confused_tcp_guard", confusedTCPGuardActive,
			"faketcp_syn_limit", cfg.WireUsesFakeTCP(),
			"hop_range", cfg.HopRange.String(),
		)
	}
	return b.String(), nil
}

func formatExternalOutMatch(cfg config.NodeConfig) string {
	if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
		return fmt.Sprintf("oifname %q", ext)
	}
	return fmt.Sprintf("oifname != %q", cfg.TunName)
}

func formatExternalInMatch(cfg config.NodeConfig) string {
	if ext := strings.TrimSpace(cfg.ExternalInterface); ext != "" {
		return fmt.Sprintf("iifname %q", ext)
	}
	return fmt.Sprintf("iifname != { \"lo\", %q }", cfg.TunName)
}

// writeUDPIngressGuard caps unestablished UDP packet rates hitting local server
// UDP ports while leaving established conntrack sessions unaffected.
func writeUDPIngressGuard(b *strings.Builder, ingressPorts []string) {
	ingressExpr := formatNFTPortExpr(ingressPorts)

	b.WriteString("    set udp_rate_v4 {\n")
	b.WriteString("        type ipv4_addr\n")
	fmt.Fprintf(b, "        size %d\n", UDPIngressSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", UDPIngressSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    set udp_rate_v6 {\n")
	b.WriteString("        type ipv6_addr\n")
	fmt.Fprintf(b, "        size %d\n", UDPIngressSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", UDPIngressSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    chain udp_ingress_guard {\n")
	b.WriteString("        type filter hook prerouting priority mangle; policy accept;\n")
	b.WriteString("        meta l4proto != udp return\n")
	fmt.Fprintf(b, "        ct state != new return\n")
	fmt.Fprintf(b, "        udp dport != %s return\n", ingressExpr)
	b.WriteString("        fib daddr type != local return\n")
	fmt.Fprintf(b, "        meta nfproto ipv4 update @udp_rate_v4 { ip saddr limit rate over %s burst %d packets } counter drop\n",
		UDPIngressPerIPRate, UDPIngressPerIPBurst)
	fmt.Fprintf(b, "        meta nfproto ipv6 update @udp_rate_v6 { ip6 saddr & ffff:ffff:ffff:ffff:: limit rate over %s burst %d packets } counter drop\n",
		UDPIngressPerIPRate, UDPIngressPerIPBurst)
	fmt.Fprintf(b, "        limit rate over %s burst %d packets counter drop\n",
		UDPIngressGlobalRate, UDPIngressGlobalBurst)
	b.WriteString("    }\n\n")
}

// writeConfusedTCPGuard drops forged non-loopback IPv4 ICMP error packets quoting
// Linux's internal LOOPBACK4_IPV6 placeholder (127.0.0.6, 0x7f000006) as the inner
// source address (RFC 792 8-byte ICMP header + 12-byte inner IPv4 saddr offset = @th,160,32),
// mitigating CVE-2026-157840 across all host TCP/UDP services.
func writeConfusedTCPGuard(b *strings.Builder) {
	b.WriteString("\n")
	b.WriteString("    chain host_icmp_guard {\n")
	b.WriteString("        type filter hook input priority filter; policy accept;\n")
	b.WriteString("        iifname != \"lo\" meta nfproto ipv4 icmp type { destination-unreachable, source-quench, redirect, time-exceeded, parameter-problem } @th,160,32 0x7f000006 counter drop\n")
	b.WriteString("    }\n")
}

// writeEIMNATRules emits RFC 4787 Endpoint-Independent (Full-Cone) UDP NAT rules
// using standard nftables concatenated dynamic maps (address . port).
func writeEIMNATRules(b *strings.Builder, cfg config.NodeConfig, v4Net, v6Net string, ownUDPPorts []string) {
	b.WriteString("    map eim_udp_v4 {\n")
	b.WriteString("        type inet_service : ipv4_addr . inet_service\n")
	fmt.Fprintf(b, "        size %d\n", EIMMapSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", EIMMapTimeout)
	b.WriteString("    }\n\n")

	if v6Net != "" {
		b.WriteString("    map eim_udp_v6 {\n")
		b.WriteString("        type inet_service : ipv6_addr . inet_service\n")
		fmt.Fprintf(b, "        size %d\n", EIMMapSize)
		b.WriteString("        flags dynamic, timeout\n")
		fmt.Fprintf(b, "        timeout %s\n", EIMMapTimeout)
		b.WriteString("    }\n\n")
	}

	outMatch := formatExternalOutMatch(cfg)
	inMatch := formatExternalInMatch(cfg)

	b.WriteString("    chain eim_nat_learn {\n")
	fmt.Fprintf(b, "        type filter hook postrouting priority %s; policy accept;\n", EIMLearnPriority)
	b.WriteString("        meta l4proto != udp return\n")
	fmt.Fprintf(b, "        meta nfproto ipv4 %s ct status snat ct original ip saddr %s update @eim_udp_v4 { udp sport : ct original ip saddr . ct original proto-src }\n", outMatch, v4Net)
	if v6Net != "" {
		fmt.Fprintf(b, "        meta nfproto ipv6 %s ct status snat ct original ip6 saddr %s update @eim_udp_v6 { udp sport : ct original ip6 saddr . ct original proto-src }\n", outMatch, v6Net)
	}
	b.WriteString("    }\n\n")

	b.WriteString("    chain eim_nat_inbound {\n")
	fmt.Fprintf(b, "        type nat hook prerouting priority %s; policy accept;\n", EIMMapPriority)
	b.WriteString("        meta l4proto != udp return\n")
	if len(ownUDPPorts) > 0 {
		fmt.Fprintf(b, "        udp dport %s return\n", formatNFTPortExpr(ownUDPPorts))
	}
	fmt.Fprintf(b, "        meta nfproto ipv4 %s fib daddr type local dnat ip to udp dport map @eim_udp_v4\n", inMatch)
	if v6Net != "" {
		fmt.Fprintf(b, "        meta nfproto ipv6 %s fib daddr type local dnat ip6 to udp dport map @eim_udp_v6\n", inMatch)
	}
	b.WriteString("    }\n\n")
}

func HasSourcePortIsolationPool(cfg config.NodeConfig) bool {
	_, ok := resolveSourcePortPool(cfg, cfg.DelegatesHostFirewall(), [2]uint16{})
	return ok
}

func resolveSourcePortPool(cfg config.NodeConfig, delegatedFirewall bool, override [2]uint16) (portInterval, bool) {
	basePool := readKernelEphemeralPool(override)
	reservedSpans := collectReservedPortIntervals(cfg, delegatedFirewall)
	return selectLargestFreeInterval(basePool, reservedSpans)
}

func readKernelEphemeralPool(override [2]uint16) portInterval {
	if override[0] >= 1024 && override[0] < override[1] {
		return portInterval{start: override[0], end: override[1]}
	}
	if raw, err := os.ReadFile("/proc/sys/net/ipv4/ip_local_port_range"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) >= 2 {
			lo, errLo := strconv.ParseUint(fields[0], 10, 16)
			hi, errHi := strconv.ParseUint(fields[1], 10, 16)
			if errLo == nil && errHi == nil && lo >= 1024 && lo < hi {
				return portInterval{start: uint16(lo), end: uint16(hi)}
			}
		}
	}
	return portInterval{start: DefaultNATPortPoolLo, end: DefaultNATPortPoolHi}
}

func collectReservedPortIntervals(cfg config.NodeConfig, delegatedFirewall bool) []portInterval {
	var spans []portInterval
	if cfg.UDPPort > 0 {
		end := cfg.EffectiveUDPPortEnd()
		if end >= cfg.UDPPort {
			spans = append(spans, portInterval{start: cfg.UDPPort, end: end})
		}
	}
	if cfg.TCPPort > 0 {
		spans = append(spans, portInterval{start: cfg.TCPPort, end: cfg.TCPPort})
	}
	if cfg.HopRange.Enabled() && cfg.HopRange.End >= cfg.HopRange.Start {
		spans = append(spans, portInterval{start: cfg.HopRange.Start, end: cfg.HopRange.End})
	}
	if lo, hi, ok := cfg.CarryPorts(); ok && hi >= lo {
		spans = append(spans, portInterval{start: lo, end: hi})
	}
	if delegatedFirewall {
		// Keep masqueraded egress ports clear of lower ephemeral ports when host firewall is delegated.
		spans = append(spans, portInterval{start: 1024, end: DelegatedReservedUDPFloor - 1})
	}
	return spans
}

// selectLargestFreeInterval subtracts all reserved spans from pool and returns
// the widest contiguous port interval available for NAT egress masquerading.
func selectLargestFreeInterval(pool portInterval, reserved []portInterval) (portInterval, bool) {
	if pool.width() < MinNATPortPoolSize {
		return portInterval{}, false
	}
	available := []portInterval{pool}
	for _, cut := range reserved {
		if cut.width() == 0 {
			continue
		}
		next := make([]portInterval, 0, len(available)+1)
		for _, iv := range available {
			if cut.end < iv.start || cut.start > iv.end {
				next = append(next, iv)
				continue
			}
			if cut.start > iv.start {
				next = append(next, portInterval{start: iv.start, end: cut.start - 1})
			}
			if cut.end < iv.end {
				next = append(next, portInterval{start: cut.end + 1, end: iv.end})
			}
		}
		available = next
		if len(available) == 0 {
			return portInterval{}, false
		}
	}
	best := slices.MaxFunc(available, func(a, b portInterval) int {
		if diff := a.width() - b.width(); diff != 0 {
			return diff
		}
		if a.start < b.start {
			return 1
		}
		if a.start > b.start {
			return -1
		}
		return 0
	})
	if best.width() < MinNATPortPoolSize {
		return portInterval{}, false
	}
	return best, true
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
// degrading optional kernel-dependent features (open_nat -> source_port_isolation ->
// confused_tcp_guard -> udp_flood_guard) when an older Linux kernel or nftables version
// lacks concatenated dynamic maps, raw payload offsets, or meters.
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
	_, hasSafePool := resolveSourcePortPool(cfg, delegated, [2]uint16{})

	err := ApplyNFTables(ctx, runner, filePath)
	if err == nil {
		return NFTablesApplyResult{
			FirewallDelegated:         delegated,
			UDPFloodGuardActive:       !delegated && cfg.EffectiveUDPFloodGuard() && hasUDPListen,
			FreePortFallbackActive:    delegated,
			OpenNATActive:             cfg.OpenNAT,
			SourcePortIsolationActive: hasSafePool,
			ConfusedTCPGuardActive:    true,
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
			name:    "open_nat",
			enabled: func() bool { return cfg.OpenNAT && !opts.DisableOpenNAT },
			apply:   func(o *NFTablesRenderOptions) { o.DisableOpenNAT = true },
		},
		{
			name:    "source_port_isolation",
			enabled: func() bool { return hasSafePool && !opts.DisableSourcePortIsolation },
			apply:   func(o *NFTablesRenderOptions) { o.DisableSourcePortIsolation = true },
		},
		{
			name:    "confused_tcp_guard",
			enabled: func() bool { return !opts.DisableConfusedTCPGuard },
			apply:   func(o *NFTablesRenderOptions) { o.DisableConfusedTCPGuard = true },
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
				FirewallDelegated:         delegated,
				UDPFloodGuardActive:       !delegated && cfg.EffectiveUDPFloodGuard() && !opts.DisableUDPFloodGuard && hasUDPListen,
				FreePortFallbackActive:    delegated,
				OpenNATActive:             cfg.OpenNAT && !opts.DisableOpenNAT,
				SourcePortIsolationActive: hasSafePool && !opts.DisableSourcePortIsolation,
				ConfusedTCPGuardActive:    !opts.DisableConfusedTCPGuard,
				DegradedFeatures:          degraded,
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
	return NFTablesFeaturesStatus{
		HasUDPFloodGuard:       strings.Contains(out, "chain udp_ingress_guard"),
		HasOpenNAT:             strings.Contains(out, "chain eim_nat_inbound"),
		HasSourcePortIsolation: strings.Contains(out, "masquerade to :"),
		HasConfusedTCPGuard:    strings.Contains(out, "chain host_icmp_guard"),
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
