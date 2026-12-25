package system

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
)

const (
	DefaultSystemdDir = "/etc/systemd/system"

	UnitMainService  = "tsubasax-node.service"
	UnitNFTService   = "tsubasax-node-nft.service"
	UnitRenewService = "tsubasax-node-renew.service"
	UnitRenewTimer   = "tsubasax-node-renew.timer"
)

type MainUnitOptions struct {
	TsubasaBin     string
	ServerTOMLPath string
	GoMemLimit     string
}

func RenderMainService(opts MainUnitOptions) string {
	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=TsubasaX Node Server (tsubasa-tun)\n")
	b.WriteString("Documentation=https://github.com/shiyang1026/TsubasaX\n")
	b.WriteString("After=network-online.target tsubasax-node-nft.service\n")
	b.WriteString("Wants=network-online.target tsubasax-node-nft.service\n\n")

	b.WriteString("[Service]\n")
	b.WriteString("Type=exec\n")
	b.WriteString("Environment=\"GOGC=75\"\n")
	if strings.TrimSpace(opts.GoMemLimit) != "" {
		fmt.Fprintf(&b, "Environment=\"GOMEMLIMIT=%s\"\n", strings.TrimSpace(opts.GoMemLimit))
	}
	fmt.Fprintf(&b, "ExecStart=%s -config %s\n", opts.TsubasaBin, opts.ServerTOMLPath)
	b.WriteString("Restart=on-failure\n")
	b.WriteString("RestartSec=3s\n")
	b.WriteString("KillSignal=SIGTERM\n")
	b.WriteString("TimeoutStopSec=20s\n")
	b.WriteString("LimitNOFILE=1048576\n")
	b.WriteString("RuntimeDirectory=tsubasax-node\n")
	b.WriteString("RuntimeDirectoryMode=0750\n\n")

	b.WriteString("# Least-privilege sandboxing: tsubasax-node manages sysctl and nftables separately.\n")
	b.WriteString("AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE\n")
	b.WriteString("CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE\n")
	b.WriteString("DevicePolicy=closed\n")
	b.WriteString("DeviceAllow=/dev/net/tun rw\n")
	b.WriteString("NoNewPrivileges=yes\n")
	b.WriteString("ProtectSystem=strict\n")
	b.WriteString("ProtectHome=yes\n")
	b.WriteString("ProtectKernelTunables=yes\n")
	b.WriteString("ProtectKernelModules=yes\n")
	b.WriteString("ProtectControlGroups=yes\n")
	b.WriteString("RestrictNamespaces=yes\n")
	b.WriteString("LockPersonality=yes\n")
	b.WriteString("PrivateTmp=yes\n\n")

	b.WriteString("[Install]\n")
	b.WriteString("WantedBy=multi-user.target\n")
	return b.String()
}

func RenderNFTService(nftBin, nftFilePath, tableName string) string {
	if strings.TrimSpace(nftBin) == "" {
		nftBin = "/usr/sbin/nft"
	}
	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=TsubasaX Node Persistent nftables Rules (Port Hopping and TUN NAT)\n")
	b.WriteString("After=network-online.target firewalld.service ufw.service docker.service\n")
	b.WriteString("Wants=network-online.target\n")
	b.WriteString("Before=tsubasax-node.service\n\n")

	b.WriteString("[Service]\n")
	b.WriteString("Type=oneshot\n")
	b.WriteString("RemainAfterExit=yes\n")
	fmt.Fprintf(&b, "ExecStart=%s -f %s\n", nftBin, nftFilePath)
	fmt.Fprintf(&b, "ExecStop=-%s delete table inet %s\n", nftBin, tableName)
	b.WriteString("NoNewPrivileges=yes\n")
	b.WriteString("ProtectSystem=strict\n")
	b.WriteString("ProtectHome=yes\n\n")

	b.WriteString("[Install]\n")
	b.WriteString("WantedBy=multi-user.target\n")
	return b.String()
}

func RenderRenewService(nodeBin, configDir, stateDir string) string {
	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=TsubasaX Node ACME Certificate Renewal\n")
	b.WriteString("After=network-online.target\n")
	b.WriteString("Wants=network-online.target\n\n")

	b.WriteString("[Service]\n")
	b.WriteString("Type=oneshot\n")
	fmt.Fprintf(&b, "ExecStart=%s cert renew --config-dir %s --state-dir %s --log-format json\n",
		nodeBin, configDir, stateDir)
	b.WriteString("NoNewPrivileges=yes\n")
	b.WriteString("PrivateTmp=yes\n")
	return b.String()
}

func RenderRenewTimer() string {
	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=TsubasaX Node ACME Certificate Renewal Timer\n\n")

	b.WriteString("[Timer]\n")
	b.WriteString("OnCalendar=*-*-* 03,15:00:00\n")
	b.WriteString("RandomizedDelaySec=1h\n")
	b.WriteString("Persistent=true\n\n")

	b.WriteString("[Install]\n")
	b.WriteString("WantedBy=timers.target\n")
	return b.String()
}

func UnitPath(systemdDir, unitName string) string {
	if strings.TrimSpace(systemdDir) == "" {
		systemdDir = DefaultSystemdDir
	}
	return filepath.Join(systemdDir, unitName)
}

func SystemctlDaemonReload(ctx context.Context, runner Runner) error {
	_, err := runner.Run(ctx, "systemctl", "daemon-reload")
	return err
}

func SystemctlEnableNow(ctx context.Context, runner Runner, unit string) error {
	_, err := runner.Run(ctx, "systemctl", "enable", "--now", unit)
	return err
}

func SystemctlDisableStop(ctx context.Context, runner Runner, unit string) error {
	_, err := runner.Run(ctx, "systemctl", "disable", "--now", unit)
	return err
}

func SystemctlRestart(ctx context.Context, runner Runner, unit string) error {
	_, err := runner.Run(ctx, "systemctl", "restart", unit)
	return err
}

func SystemctlStart(ctx context.Context, runner Runner, unit string) error {
	_, err := runner.Run(ctx, "systemctl", "start", unit)
	return err
}

func SystemctlStop(ctx context.Context, runner Runner, unit string) error {
	_, err := runner.Run(ctx, "systemctl", "stop", unit)
	return err
}

func SystemctlIsActive(ctx context.Context, runner Runner, unit string) (string, bool) {
	if runner == nil {
		return "unknown", false
	}
	res, err := runner.Run(ctx, "systemctl", "is-active", unit)
	state := strings.TrimSpace(res.Stdout)
	if state == "" {
		state = "unknown"
	}
	return state, err == nil && state == "active"
}

func SystemctlMainPID(ctx context.Context, runner Runner, unit string) int {
	if runner == nil {
		return 0
	}
	res, err := runner.Run(ctx, "systemctl", "show", "-p", "MainPID", "--value", unit)
	if err != nil {
		return 0
	}
	pid, err := strconv.Atoi(strings.TrimSpace(res.Stdout))
	if err != nil || pid <= 0 {
		return 0
	}
	return pid
}

func JournalRecentLines(ctx context.Context, runner Runner, unit string, lines int) string {
	if runner == nil || lines <= 0 {
		return ""
	}
	if _, err := runner.LookPath("journalctl"); err != nil {
		return ""
	}
	res, err := runner.Run(ctx, "journalctl", "-u", unit, "-n", strconv.Itoa(lines), "--no-pager", "--output=cat")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(res.Stdout)
}
