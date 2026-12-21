package netops

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/allrealai/oro-proxy/server/internal/node/config"
	"github.com/allrealai/oro-proxy/server/internal/node/system"
)

func DetectFirewall(ctx context.Context, runner system.Runner) string {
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

func FirewallOpenCommands(backend string, cfg config.NodeConfig) [][]string {
	switch backend {
	case config.FirewallUFW:
		cmds := [][]string{
			{"ufw", "allow", fmt.Sprintf("%d/udp", cfg.UDPPort), "comment", "oro-node"},
		}
		if cfg.TCPPort > 0 {
			cmds = append(cmds, []string{"ufw", "allow", fmt.Sprintf("%d/tcp", cfg.TCPPort), "comment", "oro-node"})
		}
		if cfg.HopRange.Enabled() {
			cmds = append(cmds, []string{"ufw", "allow", fmt.Sprintf("%d:%d/udp", cfg.HopRange.Start, cfg.HopRange.End), "comment", "oro-node"})
		}
		// UFW defaults DEFAULT_FORWARD_POLICY to DROP; explicitly allow TUN routed traffic.
		cmds = append(cmds,
			[]string{"ufw", "route", "allow", "in", "on", cfg.TunName, "comment", "oro-node"},
			[]string{"ufw", "route", "allow", "out", "on", cfg.TunName, "comment", "oro-node"},
		)
		return cmds

	case config.FirewallFirewalld:
		cmds := [][]string{
			{"firewall-cmd", "--permanent", "--add-port=" + strconv.Itoa(int(cfg.UDPPort)) + "/udp"},
		}
		if cfg.TCPPort > 0 {
			cmds = append(cmds, []string{"firewall-cmd", "--permanent", "--add-port=" + strconv.Itoa(int(cfg.TCPPort)) + "/tcp"})
		}
		if cfg.HopRange.Enabled() {
			cmds = append(cmds, []string{"firewall-cmd", "--permanent", fmt.Sprintf("--add-port=%d-%d/udp", cfg.HopRange.Start, cfg.HopRange.End)})
		}
		cmds = append(cmds,
			[]string{"firewall-cmd", "--permanent", "--zone=trusted", "--add-interface=" + cfg.TunName},
			[]string{"firewall-cmd", "--reload"},
		)
		return cmds

	default:
		return nil
	}
}

func FirewallCloseCommands(backend string, cfg config.NodeConfig) [][]string {
	switch backend {
	case config.FirewallUFW:
		cmds := [][]string{
			{"ufw", "--force", "delete", "allow", fmt.Sprintf("%d/udp", cfg.UDPPort)},
		}
		if cfg.TCPPort > 0 {
			cmds = append(cmds, []string{"ufw", "--force", "delete", "allow", fmt.Sprintf("%d/tcp", cfg.TCPPort)})
		}
		if cfg.HopRange.Enabled() {
			cmds = append(cmds, []string{"ufw", "--force", "delete", "allow", fmt.Sprintf("%d:%d/udp", cfg.HopRange.Start, cfg.HopRange.End)})
		}
		cmds = append(cmds,
			[]string{"ufw", "--force", "route", "delete", "allow", "in", "on", cfg.TunName},
			[]string{"ufw", "--force", "route", "delete", "allow", "out", "on", cfg.TunName},
		)
		return cmds

	case config.FirewallFirewalld:
		cmds := [][]string{
			{"firewall-cmd", "--permanent", "--remove-port=" + strconv.Itoa(int(cfg.UDPPort)) + "/udp"},
		}
		if cfg.TCPPort > 0 {
			cmds = append(cmds, []string{"firewall-cmd", "--permanent", "--remove-port=" + strconv.Itoa(int(cfg.TCPPort)) + "/tcp"})
		}
		if cfg.HopRange.Enabled() {
			cmds = append(cmds, []string{"firewall-cmd", "--permanent", fmt.Sprintf("--remove-port=%d-%d/udp", cfg.HopRange.Start, cfg.HopRange.End)})
		}
		cmds = append(cmds,
			[]string{"firewall-cmd", "--permanent", "--zone=trusted", "--remove-interface=" + cfg.TunName},
			[]string{"firewall-cmd", "--reload"},
		)
		return cmds

	default:
		return nil
	}
}

func ApplyFirewallOpen(ctx context.Context, runner system.Runner, backend string, cfg config.NodeConfig) error {
	openCmds := FirewallOpenCommands(backend, cfg)
	closeCmds := FirewallCloseCommands(backend, cfg)
	for i, cmd := range openCmds {
		if _, err := runner.Run(ctx, cmd[0], cmd[1:]...); err != nil {
			// Roll back previously applied rules so partial firewall failure leaves no residue.
			for j := i - 1; j >= 0 && j < len(closeCmds); j-- {
				_, _ = runner.Run(ctx, closeCmds[j][0], closeCmds[j][1:]...)
			}
			if backend == config.FirewallFirewalld && i > 0 {
				_, _ = runner.Run(ctx, "firewall-cmd", "--reload")
			}
			return fmt.Errorf("open firewall rule (%s): %w", backend, err)
		}
	}
	return nil
}

func ApplyFirewallClose(ctx context.Context, runner system.Runner, backend string, cfg config.NodeConfig) error {
	var errs []error
	for _, cmd := range FirewallCloseCommands(backend, cfg) {
		if _, err := runner.Run(ctx, cmd[0], cmd[1:]...); err != nil {
			errs = append(errs, fmt.Errorf("close firewall rule (%s): %w", backend, err))
		}
	}
	return errors.Join(errs...)
}

func OpenACMEChallengePort(ctx context.Context, runner system.Runner, backend string, port uint16) (func(), error) {
	if runner == nil || port == 0 || backend == "" || backend == config.FirewallNone {
		return func() {}, nil
	}
	portSpec := fmt.Sprintf("%d/tcp", port)
	switch backend {
	case config.FirewallUFW:
		if _, err := runner.Run(ctx, "ufw", "allow", portSpec, "comment", "oro-node-acme"); err != nil {
			return nil, fmt.Errorf("open ufw port %s for acme: %w", portSpec, err)
		}
		return func() {
			cleanCtx := context.WithoutCancel(ctx)
			_, _ = runner.Run(cleanCtx, "ufw", "--force", "delete", "allow", portSpec)
		}, nil

	case config.FirewallFirewalld:
		if _, err := runner.Run(ctx, "firewall-cmd", "--add-port="+portSpec); err != nil {
			return nil, fmt.Errorf("open firewalld runtime port %s for acme: %w", portSpec, err)
		}
		return func() {
			cleanCtx := context.WithoutCancel(ctx)
			_, _ = runner.Run(cleanCtx, "firewall-cmd", "--remove-port="+portSpec)
		}, nil

	default:
		return func() {}, nil
	}
}
