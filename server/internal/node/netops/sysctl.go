package netops

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	DefaultSysctlPath      = "/etc/sysctl.d/99-tsubasax-node.conf"
	DefaultModulesLoadPath = "/etc/modules-load.d/tsubasax-node.conf"
	kiB                    = 1024
	miB                    = 1024 * 1024
)

type SysctlSnapshot struct {
	RmemMax            int
	WmemMax            int
	RmemDefault        int
	WmemDefault        int
	NetdevMaxBacklog   int
	TCPRmem            [3]int
	TCPWmem            [3]int
	ConntrackMax       int
	ConntrackAvailable bool
}

type TuningProfile struct {
	TotalRAMMiB       uint64 `json:"total_ram_mib"`
	RmemMax           int    `json:"rmem_max"`
	WmemMax           int    `json:"wmem_max"`
	RmemDefault       int    `json:"rmem_default"`
	WmemDefault       int    `json:"wmem_default"`
	NetdevMaxBacklog  int    `json:"netdev_max_backlog"`
	TCPRmem           string `json:"tcp_rmem"`
	TCPWmem           string `json:"tcp_wmem"`
	TCPMTUProbing     bool   `json:"tcp_mtu_probing"`
	ConntrackMax      int    `json:"conntrack_max,omitempty"`
	ConnWindow        string `json:"conn_window,omitempty"`
	GoGC              int    `json:"go_gc"`
	GoMemLimit        string `json:"go_mem_limit"`
	EnableBBR         bool   `json:"enable_bbr"`
	EnableIPv6        bool   `json:"enable_ipv6"`
	ExternalInterface string `json:"external_interface,omitempty"`
}

// ComputeTuningProfile selects socket buffers, TCP autotuning ranges, conntrack,
// and Go memory limits scaled to host RAM (supporting both 512 MiB VPS and multi-GiB nodes).
func ComputeTuningProfile(totalRAMBytes uint64, bbrAvailable, ipv6Enabled bool, extIface string) TuningProfile {
	ramMiB := totalRAMBytes / miB
	if ramMiB == 0 {
		ramMiB = 512
	}

	var (
		rmemMax, wmemMax   int
		rmemDef, wmemDef   int
		backlog            int
		tcpMaxBuf          int
		connWindow         string
		conntrackTargetMax int
		goGC               int
		limitMiB           uint64
	)
	switch {
	case ramMiB <= 600:
		rmemMax, wmemMax = 8*miB, 8*miB
		rmemDef, wmemDef = 512*kiB, 512*kiB
		backlog = 4096
		tcpMaxBuf = 8 * miB
		connWindow = "16M"
		conntrackTargetMax = 65536
		goGC = 50
		limitMiB = min(max((ramMiB*50)/100, 140), 256)
	case ramMiB <= 1536:
		rmemMax, wmemMax = 16*miB, 16*miB
		rmemDef, wmemDef = 1*miB, 1*miB
		backlog = 16384
		tcpMaxBuf = 16 * miB
		conntrackTargetMax = 65536
		goGC = 75
		limitMiB = min(max((ramMiB*60)/100, 384), 768)
	default:
		rmemMax, wmemMax = 64*miB, 64*miB
		rmemDef, wmemDef = 1*miB, 1*miB
		backlog = 16384
		tcpMaxBuf = 32 * miB
		connWindow = "64M"
		conntrackTargetMax = 65536
		goGC = 100
		limitMiB = min(max((ramMiB*60)/100, 768), 2048)
	}
	tcpBufSpec := fmt.Sprintf("4096 131072 %d", tcpMaxBuf)

	return TuningProfile{
		TotalRAMMiB:       ramMiB,
		RmemMax:           rmemMax,
		WmemMax:           wmemMax,
		RmemDefault:       rmemDef,
		WmemDefault:       wmemDef,
		NetdevMaxBacklog:  backlog,
		TCPRmem:           tcpBufSpec,
		TCPWmem:           tcpBufSpec,
		TCPMTUProbing:     true,
		ConntrackMax:      conntrackTargetMax,
		ConnWindow:        connWindow,
		GoGC:              goGC,
		GoMemLimit:        fmt.Sprintf("%dMiB", limitMiB),
		EnableBBR:         bbrAvailable,
		EnableIPv6:        ipv6Enabled,
		ExternalInterface: strings.TrimSpace(extIface),
	}
}

// ApplyNonDowngradingBounds preserves any higher kernel limits already configured on the host
// and omits nf_conntrack_max when the conntrack procfs knob is unavailable.
func (p TuningProfile) ApplyNonDowngradingBounds(cur SysctlSnapshot) TuningProfile {
	out := p
	out.RmemMax = max(out.RmemMax, cur.RmemMax)
	out.WmemMax = max(out.WmemMax, cur.WmemMax)
	out.RmemDefault = max(out.RmemDefault, cur.RmemDefault)
	out.WmemDefault = max(out.WmemDefault, cur.WmemDefault)
	out.NetdevMaxBacklog = max(out.NetdevMaxBacklog, cur.NetdevMaxBacklog)
	out.TCPRmem = mergeTCPMemTuple(out.TCPRmem, cur.TCPRmem)
	out.TCPWmem = mergeTCPMemTuple(out.TCPWmem, cur.TCPWmem)
	if !cur.ConntrackAvailable {
		out.ConntrackMax = 0
	} else {
		out.ConntrackMax = max(out.ConntrackMax, cur.ConntrackMax)
	}
	return out
}

func mergeTCPMemTuple(desired string, current [3]int) string {
	d, ok := parseIntTuple3(desired)
	if !ok {
		return desired
	}
	if current[0] <= 0 && current[1] <= 0 && current[2] <= 0 {
		return desired
	}
	return fmt.Sprintf("%d %d %d",
		max(d[0], current[0]),
		max(d[1], current[1]),
		max(d[2], current[2]),
	)
}

func parseIntTuple3(raw string) ([3]int, bool) {
	fields := strings.Fields(raw)
	if len(fields) != 3 {
		return [3]int{}, false
	}
	var out [3]int
	for i := range 3 {
		v, err := strconv.Atoi(fields[i])
		if err != nil || v < 0 {
			return [3]int{}, false
		}
		out[i] = v
	}
	return out, true
}

func RenderModulesLoadConf(p TuningProfile) string {
	var mods []string
	if p.EnableBBR {
		mods = append(mods, "tcp_bbr")
	}
	if p.ConntrackMax > 0 {
		mods = append(mods, "nf_conntrack")
	}
	if len(mods) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("# Managed by tsubasax-node. Ensure kernel modules load before systemd-sysctl.\n")
	for _, m := range mods {
		b.WriteString(m)
		b.WriteByte('\n')
	}
	return b.String()
}

func RenderSysctlConf(p TuningProfile) string {
	var b strings.Builder
	b.WriteString("# Managed by tsubasax-node. Do not edit manually.\n")
	b.WriteString("net.ipv4.ip_forward = 1\n")
	if p.EnableIPv6 {
		b.WriteString("net.ipv6.conf.all.forwarding = 1\n")
		if p.ExternalInterface != "" {
			if strings.Contains(p.ExternalInterface, ".") {
				fmt.Fprintf(&b, "net/ipv6/conf/%s/accept_ra = 2\n", p.ExternalInterface)
			} else {
				fmt.Fprintf(&b, "net.ipv6.conf.%s.accept_ra = 2\n", p.ExternalInterface)
			}
		}
	}
	fmt.Fprintf(&b, "net.core.rmem_max = %d\n", p.RmemMax)
	fmt.Fprintf(&b, "net.core.wmem_max = %d\n", p.WmemMax)
	if p.RmemDefault > 0 {
		fmt.Fprintf(&b, "net.core.rmem_default = %d\n", p.RmemDefault)
	}
	if p.WmemDefault > 0 {
		fmt.Fprintf(&b, "net.core.wmem_default = %d\n", p.WmemDefault)
	}
	if p.NetdevMaxBacklog > 0 {
		fmt.Fprintf(&b, "net.core.netdev_max_backlog = %d\n", p.NetdevMaxBacklog)
	}
	if p.TCPRmem != "" {
		fmt.Fprintf(&b, "net.ipv4.tcp_rmem = %s\n", p.TCPRmem)
	}
	if p.TCPWmem != "" {
		fmt.Fprintf(&b, "net.ipv4.tcp_wmem = %s\n", p.TCPWmem)
	}
	if p.TCPMTUProbing {
		b.WriteString("net.ipv4.tcp_mtu_probing = 1\n")
	}
	b.WriteString("net.ipv4.tcp_slow_start_after_idle = 0\n")
	if p.ConntrackMax > 0 {
		fmt.Fprintf(&b, "net.netfilter.nf_conntrack_max = %d\n", p.ConntrackMax)
	}
	if p.EnableBBR {
		b.WriteString("net.core.default_qdisc = fq\n")
		b.WriteString("net.ipv4.tcp_congestion_control = bbr\n")
	}
	return b.String()
}

func ApplySysctlFile(ctx context.Context, runner system.Runner, path string) error {
	if _, err := runner.Run(ctx, "sysctl", "-p", path); err != nil {
		return fmt.Errorf("apply sysctl %s: %w", path, err)
	}
	return nil
}

// ApplyLiveFQ activates fq pacing on the active external NIC immediately so BBR does not
// wait for a reboot after net.core.default_qdisc = fq is written.
func ApplyLiveFQ(ctx context.Context, runner system.Runner, iface string) (applied bool, err error) {
	iface = strings.TrimSpace(iface)
	if runner == nil || iface == "" {
		return false, nil
	}
	tcPath, _ := runner.LookPath("tc")
	if tcPath == "" {
		return false, nil
	}
	if _, runErr := runner.Run(ctx, "tc", "qdisc", "replace", "dev", iface, "root", "fq"); runErr != nil {
		return false, fmt.Errorf("apply live fq qdisc on %s: %w", iface, runErr)
	}
	return true, nil
}

func LoadBBRModule(ctx context.Context, runner system.Runner) bool {
	if runner == nil {
		return false
	}
	if _, err := runner.LookPath("modprobe"); err != nil {
		return false
	}
	_, err := runner.Run(ctx, "modprobe", "tcp_bbr")
	return err == nil
}

func LoadConntrackModule(ctx context.Context, runner system.Runner) bool {
	if runner == nil {
		return false
	}
	if _, err := runner.LookPath("modprobe"); err != nil {
		return false
	}
	_, err := runner.Run(ctx, "modprobe", "nf_conntrack")
	return err == nil
}

func ReadCurrentSysctl() SysctlSnapshot {
	snap := SysctlSnapshot{
		RmemMax:          readProcInt("/proc/sys/net/core/rmem_max"),
		WmemMax:          readProcInt("/proc/sys/net/core/wmem_max"),
		RmemDefault:      readProcInt("/proc/sys/net/core/rmem_default"),
		WmemDefault:      readProcInt("/proc/sys/net/core/wmem_default"),
		NetdevMaxBacklog: readProcInt("/proc/sys/net/core/netdev_max_backlog"),
		TCPRmem:          readProcTuple3("/proc/sys/net/ipv4/tcp_rmem"),
		TCPWmem:          readProcTuple3("/proc/sys/net/ipv4/tcp_wmem"),
	}
	if v, ok := readProcIntOK("/proc/sys/net/netfilter/nf_conntrack_max"); ok {
		snap.ConntrackAvailable = true
		snap.ConntrackMax = v
	}
	return snap
}

func readProcTuple3(path string) [3]int {
	data, err := os.ReadFile(path)
	if err != nil {
		return [3]int{}
	}
	tuple, _ := parseIntTuple3(string(data))
	return tuple
}

func readProcInt(path string) int {
	v, _ := readProcIntOK(path)
	return v
}

func readProcIntOK(path string) (int, bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	v, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil || v < 0 {
		return 0, false
	}
	return v, true
}

func ParseProcMemInfoTotalBytes(content string) uint64 {
	for line := range strings.SplitSeq(content, "\n") {
		if !strings.HasPrefix(line, "MemTotal:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		kb, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			return 0
		}
		return kb * 1024
	}
	return 0
}

func ReadHostTotalMemoryBytes() uint64 {
	data, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0
	}
	return ParseProcMemInfoTotalBytes(string(data))
}

func DetectBBRAvailable() bool {
	data, err := os.ReadFile("/proc/sys/net/ipv4/tcp_available_congestion_control")
	if err != nil {
		return false
	}
	for field := range strings.FieldsSeq(string(data)) {
		if field == "bbr" {
			return true
		}
	}
	return false
}

func ReadIPForwardEnabled() (bool, error) {
	data, err := os.ReadFile("/proc/sys/net/ipv4/ip_forward")
	if err != nil {
		return false, err
	}
	return strings.TrimSpace(string(data)) == "1", nil
}

func ReadRmemMax() (int, error) {
	data, err := os.ReadFile("/proc/sys/net/core/rmem_max")
	if err != nil {
		return 0, err
	}
	v, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil {
		return 0, fmt.Errorf("parse /proc/sys/net/core/rmem_max: %w", err)
	}
	return v, nil
}
