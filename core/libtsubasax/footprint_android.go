//go:build android

package libtsubasax

import (
	"os"

	"github.com/sagernet/sing/common/memory"
)

// processFootprintBytes returns real process PSS from /proc/self/smaps_rollup on Android
// (matching dumpsys meminfo TOTAL PSS without inflating by shared ART/Zygote VmRSS),
// falling back to /proc/self/status RssAnon and Go memory.Inuse().
func processFootprintBytes() uint64 {
	if data, err := os.ReadFile("/proc/self/smaps_rollup"); err == nil {
		if pss, ok := parseProcMemoryKiB(data, "Pss:"); ok && pss > 0 {
			return pss
		}
	}
	if data, err := os.ReadFile("/proc/self/status"); err == nil {
		if anon, ok := parseProcMemoryKiB(data, "RssAnon:"); ok && anon > 0 {
			return anon
		}
	}
	return memory.Inuse()
}
