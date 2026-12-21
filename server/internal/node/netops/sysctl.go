package netops

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/allrealai/oro-proxy/server/internal/node/system"
)

const (
	DefaultSysctlPath = "/etc/sysctl.d/99-oro-node.conf"
	miB               = 1024 * 1024
)

type TuningProfile struct {
	TotalRAMMiB       uint64 `json:"total_ram_mib"`
	RmemMax           int    `json:"rmem_max"`
	WmemMax           int    `json:"wmem_max"`
	GoMemLimit        string `json:"go_mem_limit"`
	EnableBBR         bool   `json:"enable_bbr"`
	EnableIPv6        bool   `json:"enable_ipv6"`
	ExternalInterface string `json:"external_interface,omitempty"`
}

// ComputeTuningProfile selects bounded socket buffers and GOMEMLIMIT suited to
// small-memory VPS hosts (512 MiB - 1 GiB) without starving Argon2id's 64 MiB working set.
func ComputeTuningProfile(totalRAMBytes uint64, bbrAvailable, ipv6Enabled bool, extIface string) TuningProfile {
	ramMiB := totalRAMBytes / miB
	if ramMiB == 0 {
		ramMiB = 512
	}

	rmem, wmem := 4*miB, 4*miB
	if ramMiB > 1024 {
		rmem, wmem = 8*miB, 8*miB
	}

	// Keep ~60% of total RAM as Go soft limit, bounded within [192 MiB, 1024 MiB].
	limitMiB := min(max((ramMiB*60)/100, 192), 1024)

	return TuningProfile{
		TotalRAMMiB:       ramMiB,
		RmemMax:           rmem,
		WmemMax:           wmem,
		GoMemLimit:        fmt.Sprintf("%dMiB", limitMiB),
		EnableBBR:         bbrAvailable,
		EnableIPv6:        ipv6Enabled,
		ExternalInterface: strings.TrimSpace(extIface),
	}
}

func RenderSysctlConf(p TuningProfile) string {
	var b strings.Builder
	b.WriteString("# Managed by oro-node. Do not edit manually.\n")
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
