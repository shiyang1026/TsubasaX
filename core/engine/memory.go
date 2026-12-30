package engine

import (
	"math"
	"sync/atomic"

	singmemory "github.com/sagernet/sing/common/memory"
)

var availableMemoryProvider atomic.Pointer[func() int64]

// RegisterAvailableMemoryProvider overrides the process available-memory reader used
// by low-memory backpressure hooks. Pass nil to restore the default sing/common/memory reader.
func RegisterAvailableMemoryProvider(fn func() int64) {
	if fn == nil {
		availableMemoryProvider.Store(nil)
		return
	}
	availableMemoryProvider.Store(&fn)
}

// AvailableMemoryBytes returns the remaining memory available to the current process in bytes,
// or 0 when unavailable on the current platform.
func AvailableMemoryBytes() int64 {
	if ptr := availableMemoryProvider.Load(); ptr != nil && *ptr != nil {
		if v := (*ptr)(); v > 0 {
			return v
		}
		return 0
	}
	avail := singmemory.Available()
	if avail > math.MaxInt64 {
		return math.MaxInt64
	}
	return int64(avail)
}
