package netops

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const ufwManagedComment = "tsubasax-node"

func DetectFirewall(ctx context.Context, runner system.Runner) string {
	if runner == nil {
		return config.FirewallNone
	}
	if _, err := runner.LookPath("ufw"); err == nil {
		if res, rerr := runner.Run(ctx, "ufw", "status"); rerr == nil {
			if strings.Contains(strings.ToLower(res.Stdout), "status: active") {
				return config.FirewallUFW
			}
		}
	}
	if _, err := runner.LookPath("firewall-cmd"); err == nil {
		if res, rerr := runner.Run(ctx, "firewall-cmd", "--state"); rerr == nil {
			if strings.TrimSpace(strings.ToLower(res.Stdout)) == "running" {
				return config.FirewallFirewalld
			}
		}
	}
	return config.FirewallNone
}

func formatFirewallPortSpec(backend string, first, last uint16, proto string) string {
	if last <= first {
		return fmt.Sprintf("%d/%s", first, proto)
	}
	if backend == config.FirewallUFW {
		return fmt.Sprintf("%d:%d/%s", first, last, proto)
	}
	return fmt.Sprintf("%d-%d/%s", first, last, proto)
}

func DesiredFirewallRules(backend string, cfg config.NodeConfig) []config.ManagedFirewallRule {
	if backend != config.FirewallUFW && backend != config.FirewallFirewalld {
		return nil
	}

	var rules []config.ManagedFirewallRule
	if cfg.WireUsesUDP() {
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRulePort,
			Spec: formatFirewallPortSpec(backend, cfg.UDPPort, cfg.EffectiveUDPPortEnd(), "udp"),
		})
	}
	if cfg.WireUsesFakeTCP() {
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRulePort,
			Spec: formatFirewallPortSpec(backend, cfg.UDPPort, cfg.EffectiveUDPPortEnd(), "tcp"),
		})
	}
	if cfg.TCPPort > 0 {
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRulePort,
			Spec: formatFirewallPortSpec(backend, cfg.TCPPort, cfg.TCPPort, "tcp"),
		})
	}
	if first, last, ok := cfg.CarryPorts(); ok {
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRulePort,
			Spec: formatFirewallPortSpec(backend, first, last, "udp"),
		})
	}
	if cfg.HopRange.Enabled() {
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRulePort,
			Spec: formatFirewallPortSpec(backend, cfg.HopRange.Start, cfg.HopRange.End, "udp"),
		})
	}

	switch backend {
	case config.FirewallUFW:
		// UFW defaults DEFAULT_FORWARD_POLICY to DROP; explicitly allow TUN routed traffic.
		rules = append(rules,
			config.ManagedFirewallRule{Kind: config.FirewallRuleRouteIn, Spec: cfg.TunName},
			config.ManagedFirewallRule{Kind: config.FirewallRuleRouteOut, Spec: cfg.TunName},
		)
	case config.FirewallFirewalld:
		rules = append(rules, config.ManagedFirewallRule{
			Kind: config.FirewallRuleInterface,
			Spec: cfg.TunName,
		})
	}
	return rules
}

func FirewallOpenCommand(backend string, rule config.ManagedFirewallRule) []string {
	switch backend {
	case config.FirewallUFW:
		switch rule.Kind {
		case config.FirewallRulePort:
			return []string{"ufw", "allow", rule.Spec, "comment", ufwManagedComment}
		case config.FirewallRuleRouteIn:
			return []string{"ufw", "route", "allow", "in", "on", rule.Spec, "comment", ufwManagedComment}
		case config.FirewallRuleRouteOut:
			return []string{"ufw", "route", "allow", "out", "on", rule.Spec, "comment", ufwManagedComment}
		}
	case config.FirewallFirewalld:
		switch rule.Kind {
		case config.FirewallRulePort:
			return []string{"firewall-cmd", "--permanent", "--add-port=" + rule.Spec}
		case config.FirewallRuleInterface:
			return []string{"firewall-cmd", "--permanent", "--zone=trusted", "--add-interface=" + rule.Spec}
		}
	}
	return nil
}

func FirewallCloseCommand(backend string, rule config.ManagedFirewallRule) []string {
	switch backend {
	case config.FirewallUFW:
		switch rule.Kind {
		case config.FirewallRulePort:
			return []string{"ufw", "--force", "delete", "allow", rule.Spec}
		case config.FirewallRuleRouteIn:
			return []string{"ufw", "--force", "route", "delete", "allow", "in", "on", rule.Spec}
		case config.FirewallRuleRouteOut:
			return []string{"ufw", "--force", "route", "delete", "allow", "out", "on", rule.Spec}
		}
	case config.FirewallFirewalld:
		switch rule.Kind {
		case config.FirewallRulePort:
			return []string{"firewall-cmd", "--permanent", "--remove-port=" + rule.Spec}
		case config.FirewallRuleInterface:
			return []string{"firewall-cmd", "--permanent", "--zone=trusted", "--remove-interface=" + rule.Spec}
		}
	}
	return nil
}

func FirewallOpenCommands(backend string, cfg config.NodeConfig) [][]string {
	rules := DesiredFirewallRules(backend, cfg)
	if len(rules) == 0 {
		return nil
	}
	cmds := make([][]string, 0, len(rules)+1)
	for _, rule := range rules {
		if cmd := FirewallOpenCommand(backend, rule); len(cmd) > 0 {
			cmds = append(cmds, cmd)
		}
	}
	if backend == config.FirewallFirewalld && len(cmds) > 0 {
		cmds = append(cmds, []string{"firewall-cmd", "--reload"})
	}
	return cmds
}

func FirewallCloseCommands(backend string, cfg config.NodeConfig) [][]string {
	rules := DesiredFirewallRules(backend, cfg)
	if len(rules) == 0 {
		return nil
	}
	cmds := make([][]string, 0, len(rules)+1)
	for _, rule := range rules {
		if cmd := FirewallCloseCommand(backend, rule); len(cmd) > 0 {
			cmds = append(cmds, cmd)
		}
	}
	if backend == config.FirewallFirewalld && len(cmds) > 0 {
		cmds = append(cmds, []string{"firewall-cmd", "--reload"})
	}
	return cmds
}

type UFWAddedRuleState struct {
	Present   bool
	OwnedByUs bool
}

func ParseUFWAddedRules(output string) map[config.ManagedFirewallRule]UFWAddedRuleState {
	rules := make(map[config.ManagedFirewallRule]UFWAddedRuleState)
	for rawLine := range strings.SplitSeq(output, "\n") {
		line := strings.TrimSpace(rawLine)
		if !strings.HasPrefix(line, "ufw ") {
			continue
		}
		ruleBody, comment := splitUFWComment(line)
		ownedByUs := strings.EqualFold(comment, ufwManagedComment)
		fields := strings.Fields(ruleBody)
		if len(fields) < 3 {
			continue
		}
		for _, parsed := range parseUFWCommandFields(fields) {
			prev := rules[parsed]
			rules[parsed] = UFWAddedRuleState{
				Present:   true,
				OwnedByUs: prev.OwnedByUs || ownedByUs,
			}
		}
	}
	return rules
}

func splitUFWComment(line string) (string, string) {
	before, after, ok := strings.Cut(line, " comment ")
	if !ok {
		return line, ""
	}
	body := strings.TrimSpace(before)
	rawComment := strings.TrimSpace(after)
	if len(rawComment) >= 2 && ((rawComment[0] == '\'' && rawComment[len(rawComment)-1] == '\'') ||
		(rawComment[0] == '"' && rawComment[len(rawComment)-1] == '"')) {
		rawComment = rawComment[1 : len(rawComment)-1]
	}
	return body, rawComment
}

// Restrict matching to unrestricted global inbound rules so interface-scoped,
// outbound, source/destination-restricted, or source-port rules are never treated as open.
func parseUFWCommandFields(fields []string) []config.ManagedFirewallRule {
	if len(fields) == 6 && fields[1] == "route" && fields[2] == "allow" && fields[4] == "on" {
		switch fields[3] {
		case "in":
			return []config.ManagedFirewallRule{{Kind: config.FirewallRuleRouteIn, Spec: fields[5]}}
		case "out":
			return []config.ManagedFirewallRule{{Kind: config.FirewallRuleRouteOut, Spec: fields[5]}}
		}
		return nil
	}

	if fields[1] != "allow" {
		return nil
	}

	args := fields[2:]
	if len(args) > 0 && strings.EqualFold(args[0], "in") {
		args = args[1:]
	}
	if len(args) == 0 {
		return nil
	}
	if len(args) == 1 {
		return expandUFWPortSpec(args[0])
	}

	// Strict whitelist parser for explicit UFW syntax:
	// `ufw allow [in] [proto <tcp|udp>] [from any] to any port <spec> [proto <tcp|udp>]`
	var (
		proto    string
		dstPort  string
		inToAny  bool
		sawToAny bool
	)
	for i := 0; i < len(args); i++ {
		tok := strings.ToLower(args[i])
		switch tok {
		case "proto":
			if i+1 >= len(args) || proto != "" {
				return nil
			}
			p := strings.ToLower(args[i+1])
			if p != "tcp" && p != "udp" {
				return nil
			}
			proto = p
			i++
		case "from":
			if i+1 >= len(args) || strings.ToLower(args[i+1]) != "any" {
				return nil
			}
			inToAny = false
			i++
		case "to":
			if i+1 >= len(args) || strings.ToLower(args[i+1]) != "any" {
				return nil
			}
			inToAny = true
			sawToAny = true
			i++
		case "port":
			// Only destination ports after `to any` count as globally open inbound ports.
			if !inToAny || i+1 >= len(args) || dstPort != "" {
				return nil
			}
			spec := strings.ToLower(args[i+1])
			if !isPortOrRange(spec) {
				return nil
			}
			dstPort = spec
			i++
		default:
			return nil
		}
	}
	if !sawToAny || dstPort == "" {
		return nil
	}
	if proto != "" {
		return []config.ManagedFirewallRule{{Kind: config.FirewallRulePort, Spec: dstPort + "/" + proto}}
	}
	return expandUFWPortSpec(dstPort)
}

func expandUFWPortSpec(raw string) []config.ManagedFirewallRule {
	spec := strings.ToLower(strings.TrimSpace(raw))
	if spec == "" {
		return nil
	}
	if portPart, protoPart, ok := strings.Cut(spec, "/"); ok {
		if !isPortOrRange(portPart) || (protoPart != "tcp" && protoPart != "udp") {
			return nil
		}
		return []config.ManagedFirewallRule{{Kind: config.FirewallRulePort, Spec: portPart + "/" + protoPart}}
	}
	if !isPortOrRange(spec) {
		return nil
	}
	return []config.ManagedFirewallRule{
		{Kind: config.FirewallRulePort, Spec: spec + "/tcp"},
		{Kind: config.FirewallRulePort, Spec: spec + "/udp"},
	}
}

func isPortOrRange(spec string) bool {
	if start, end, ok := strings.Cut(spec, ":"); ok {
		return isValidPortNumber(start) && isValidPortNumber(end)
	}
	return isValidPortNumber(spec)
}

func isValidPortNumber(raw string) bool {
	n, err := strconv.Atoi(raw)
	return err == nil && n >= 1 && n <= 65535
}

func queryFirewalldRuleExists(ctx context.Context, runner system.Runner, rule config.ManagedFirewallRule, permanent bool) bool {
	var args []string
	if permanent {
		args = append(args, "--permanent")
	}
	switch rule.Kind {
	case config.FirewallRulePort:
		args = append(args, "--query-port="+rule.Spec)
	case config.FirewallRuleInterface:
		args = append(args, "--zone=trusted", "--query-interface="+rule.Spec)
	default:
		return false
	}
	res, err := runner.Run(ctx, "firewall-cmd", args...)
	if err != nil {
		return false
	}
	out := strings.TrimSpace(strings.ToLower(res.Stdout))
	return out == "" || out == "yes"
}

func ApplyFirewallOpen(
	ctx context.Context,
	runner system.Runner,
	backend string,
	cfg config.NodeConfig,
	inherited []config.ManagedFirewallRule,
) ([]config.ManagedFirewallRule, []config.ManagedFirewallRule, error) {
	desired := DesiredFirewallRules(backend, cfg)
	if len(desired) == 0 {
		return nil, nil, nil
	}
	if runner == nil {
		return nil, nil, errors.New("firewall runner is nil")
	}

	inheritedSet := make(map[config.ManagedFirewallRule]struct{}, len(inherited))
	for _, r := range inherited {
		inheritedSet[r] = struct{}{}
	}

	var ufwExisting map[config.ManagedFirewallRule]UFWAddedRuleState
	if backend == config.FirewallUFW {
		res, err := runner.Run(ctx, "ufw", "show", "added")
		if err != nil {
			return nil, nil, fmt.Errorf("inspect existing ufw rules: %w", err)
		}
		ufwExisting = ParseUFWAddedRules(res.Stdout)
	}

	var managed []config.ManagedFirewallRule
	var newlyAdded []config.ManagedFirewallRule

	// Remove newly staged rules without calling firewall-cmd --reload because runtime
	// was never reloaded during the staging loop (avoiding disruption to Docker/Fail2Ban).
	rollbackStaged := func() {
		cleanCtx := context.WithoutCancel(ctx)
		for _, rule := range slices.Backward(newlyAdded) {
			if cmd := FirewallCloseCommand(backend, rule); len(cmd) > 0 {
				_, _ = runner.Run(cleanCtx, cmd[0], cmd[1:]...)
			}
		}
	}

	for _, rule := range desired {
		_, wasInherited := inheritedSet[rule]
		exists := false
		ownedByUs := wasInherited

		switch backend {
		case config.FirewallUFW:
			st := ufwExisting[rule]
			exists = st.Present
			ownedByUs = ownedByUs || st.OwnedByUs
		case config.FirewallFirewalld:
			exists = queryFirewalldRuleExists(ctx, runner, rule, true)
		}

		if exists {
			if ownedByUs {
				managed = append(managed, rule)
			}
			continue
		}

		cmd := FirewallOpenCommand(backend, rule)
		if len(cmd) == 0 {
			continue
		}
		if _, err := runner.Run(ctx, cmd[0], cmd[1:]...); err != nil {
			rollbackStaged()
			return nil, nil, fmt.Errorf("open firewall rule (%s %s): %w", backend, rule.Spec, err)
		}
		newlyAdded = append(newlyAdded, rule)
		managed = append(managed, rule)
	}

	if backend == config.FirewallFirewalld && len(newlyAdded) > 0 {
		if _, err := runner.Run(ctx, "firewall-cmd", "--reload"); err != nil {
			rollbackStaged()
			return nil, nil, fmt.Errorf("reload firewalld: %w", err)
		}
	}

	return managed, newlyAdded, nil
}

func ApplyFirewallCloseRules(ctx context.Context, runner system.Runner, backend string, rules []config.ManagedFirewallRule) error {
	if len(rules) == 0 {
		return nil
	}
	if runner == nil {
		return errors.New("firewall runner is nil")
	}
	var errs []error
	closedAny := false
	for _, rule := range rules {
		cmd := FirewallCloseCommand(backend, rule)
		if len(cmd) == 0 {
			continue
		}
		if _, err := runner.Run(ctx, cmd[0], cmd[1:]...); err != nil {
			errs = append(errs, fmt.Errorf("close firewall rule (%s %s): %w", backend, rule.Spec, err))
			continue
		}
		closedAny = true
	}
	if backend == config.FirewallFirewalld && closedAny {
		if _, err := runner.Run(ctx, "firewall-cmd", "--reload"); err != nil {
			errs = append(errs, fmt.Errorf("reload firewalld: %w", err))
		}
	}
	return errors.Join(errs...)
}

func ApplyFirewallClose(ctx context.Context, runner system.Runner, backend string, cfg config.NodeConfig) error {
	rules := DesiredFirewallRules(backend, cfg)
	if backend == config.FirewallUFW && runner != nil {
		if res, err := runner.Run(ctx, "ufw", "show", "added"); err == nil && strings.TrimSpace(res.Stdout) != "" {
			existing := ParseUFWAddedRules(res.Stdout)
			filtered := make([]config.ManagedFirewallRule, 0, len(rules))
			for _, rule := range rules {
				st := existing[rule]
				if st.Present && !st.OwnedByUs {
					continue
				}
				filtered = append(filtered, rule)
			}
			rules = filtered
		}
	}
	return ApplyFirewallCloseRules(ctx, runner, backend, rules)
}

func OpenACMEChallengePort(ctx context.Context, runner system.Runner, backend string, port uint16) (func(), error) {
	if runner == nil || port == 0 || backend == "" || backend == config.FirewallNone {
		return func() {}, nil
	}
	portSpec := fmt.Sprintf("%d/tcp", port)
	rule := config.ManagedFirewallRule{Kind: config.FirewallRulePort, Spec: portSpec}

	switch backend {
	case config.FirewallUFW:
		res, err := runner.Run(ctx, "ufw", "show", "added")
		if err != nil {
			return nil, fmt.Errorf("inspect existing ufw rules for acme port %s: %w", portSpec, err)
		}
		if ParseUFWAddedRules(res.Stdout)[rule].Present {
			return func() {}, nil
		}
		if _, aerr := runner.Run(ctx, "ufw", "allow", portSpec, "comment", "tsubasax-node-acme"); aerr != nil {
			return nil, fmt.Errorf("open ufw port %s for acme: %w", portSpec, aerr)
		}
		return func() {
			cleanCtx := context.WithoutCancel(ctx)
			_, _ = runner.Run(cleanCtx, "ufw", "--force", "delete", "allow", portSpec)
		}, nil

	case config.FirewallFirewalld:
		// ACME challenges require the port to be open in the active runtime configuration.
		if queryFirewalldRuleExists(ctx, runner, rule, false) {
			return func() {}, nil
		}
		if _, aerr := runner.Run(ctx, "firewall-cmd", "--add-port="+portSpec); aerr != nil {
			return nil, fmt.Errorf("open firewalld runtime port %s for acme: %w", portSpec, aerr)
		}
		return func() {
			cleanCtx := context.WithoutCancel(ctx)
			_, _ = runner.Run(cleanCtx, "firewall-cmd", "--remove-port="+portSpec)
		}, nil

	default:
		return func() {}, nil
	}
}
