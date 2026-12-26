package netops

import (
	"context"
	"fmt"
	"net/netip"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	NFTTableName         = "tsubasax_node"
	FakeTCPSYNRateLimit  = "15/second"
	FakeTCPSYNRateBurst  = 30
	FakeTCPSYNSetSize    = 65535
	FakeTCPSYNSetTimeout = "1m"
)

// RenderNFTables generates a standalone inet table for tsubasax-node that coexists with
// Docker, UFW, and firewalld. It uses `table inet tsubasax_node; delete table inet tsubasax_node`
// before re-creating the table so reloads are atomic and idempotent across all nftables
// versions (including nft < 1.0.7 where `destroy table` is unavailable).
func RenderNFTables(cfg config.NodeConfig) (string, error) {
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

	var b strings.Builder
	b.WriteString("#!/usr/sbin/nft -f\n")
	b.WriteString("# Managed by tsubasax-node. Isolated table: never flushes host ruleset.\n")
	fmt.Fprintf(&b, "table inet %s\n", NFTTableName)
	fmt.Fprintf(&b, "delete table inet %s\n\n", NFTTableName)
	fmt.Fprintf(&b, "table inet %s {\n", NFTTableName)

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
	return b.String(), nil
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
