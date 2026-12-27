package netops

import (
	"context"
	"fmt"
	"log/slog"
	"net/netip"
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
)

type NFTablesRenderOptions struct {
	DisableUDPFloodGuard    bool
	DisableFreePortFallback bool
	DisableOpenNAT          bool
	Logger                  *slog.Logger
}

type NFTablesApplyResult struct {
	UDPFloodGuardActive    bool
	FreePortFallbackActive bool
	OpenNATActive          bool
	DegradedFeatures       []string
}

type NFTablesFeaturesStatus struct {
	HasUDPFloodGuard    bool
	HasFreePortFallback bool
	HasOpenNAT          bool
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
	udpFloodActive := cfg.EffectiveUDPFloodGuard() && !opts.DisableUDPFloodGuard && len(udpListenPorts) > 0
	freePortActive := cfg.FreePortFallback && !opts.DisableFreePortFallback
	openNATActive := cfg.OpenNAT && !opts.DisableOpenNAT
	needsStrangerChain := udpFloodActive || freePortActive || openNATActive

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

	if freePortActive {
		writeFreePortFallbackRules(&b, cfg.UDPPort)
	}

	b.WriteString("    chain postrouting {\n")
	b.WriteString("        type nat hook postrouting priority srcnat; policy accept;\n")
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
			"udp_flood_guard", udpFloodActive,
			"free_port_fallback", freePortActive,
			"open_nat", openNATActive,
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

// writeFreePortFallbackRules redirects unoccupied host UDP ports to the single listen port.
// `socket transparent { 0, 1 } return` skips ports bound by any existing local socket
// (matching upstream netcfg/serverrules.go with Linux 4.18+ compatibility).
func writeFreePortFallbackRules(b *strings.Builder, udpPort uint16) {
	b.WriteString("    set free_port_came4 {\n")
	b.WriteString("        type ipv4_addr . inet_service\n")
	fmt.Fprintf(b, "        size %d\n", FreePortSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", FreePortSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    set free_port_came6 {\n")
	b.WriteString("        type ipv6_addr . inet_service\n")
	fmt.Fprintf(b, "        size %d\n", FreePortSetSize)
	b.WriteString("        flags dynamic, timeout\n")
	fmt.Fprintf(b, "        timeout %s\n", FreePortSetTimeout)
	b.WriteString("    }\n\n")

	b.WriteString("    chain free_port_fallback {\n")
	b.WriteString("        type nat hook prerouting priority -90; policy accept;\n")
	b.WriteString("        meta l4proto != udp return\n")
	b.WriteString("        fib daddr type != local return\n")
	b.WriteString("        socket transparent { 0, 1 } return\n")
	b.WriteString("        jump udp_stranger\n")
	b.WriteString("        update @free_port_came4 { ip saddr . udp sport }\n")
	b.WriteString("        update @free_port_came6 { ip6 saddr . udp sport }\n")
	fmt.Fprintf(b, "        meta l4proto udp counter redirect to :%d\n", udpPort)
	b.WriteString("    }\n\n")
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
// degrading optional kernel-dependent features (free_port_fallback -> open_nat -> udp_flood_guard)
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
	err := ApplyNFTables(ctx, runner, filePath)
	if err == nil {
		return NFTablesApplyResult{
			UDPFloodGuardActive:    cfg.EffectiveUDPFloodGuard() && len(collectUDPListenPorts(cfg)) > 0,
			FreePortFallbackActive: cfg.FreePortFallback,
			OpenNATActive:          cfg.OpenNAT,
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
			name:    "free_port_fallback",
			enabled: func() bool { return cfg.FreePortFallback && !opts.DisableFreePortFallback },
			apply:   func(o *NFTablesRenderOptions) { o.DisableFreePortFallback = true },
		},
		{
			name:    "open_nat",
			enabled: func() bool { return cfg.OpenNAT && !opts.DisableOpenNAT },
			apply:   func(o *NFTablesRenderOptions) { o.DisableOpenNAT = true },
		},
		{
			name: "udp_flood_guard",
			enabled: func() bool {
				return cfg.EffectiveUDPFloodGuard() && len(collectUDPListenPorts(cfg)) > 0 && !opts.DisableUDPFloodGuard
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
				UDPFloodGuardActive:    cfg.EffectiveUDPFloodGuard() && !opts.DisableUDPFloodGuard && len(collectUDPListenPorts(cfg)) > 0,
				FreePortFallbackActive: cfg.FreePortFallback && !opts.DisableFreePortFallback,
				OpenNATActive:          cfg.OpenNAT && !opts.DisableOpenNAT,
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
	return NFTablesFeaturesStatus{
		HasUDPFloodGuard:    strings.Contains(out, "chain udp_flood_in"),
		HasFreePortFallback: strings.Contains(out, "chain free_port_fallback"),
		HasOpenNAT:          strings.Contains(out, "chain open_nat_comes"),
	}, true, nil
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
