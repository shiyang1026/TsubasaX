package tsubasa

import (
	"sync/atomic"

	tsubasamemory "github.com/AFK-in-RL/tsubasa/memory"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

const lowMemAvailableLeastBytes int64 = 7 << 20

var lowMemSourceRegistered atomic.Bool

func init() {
	syncLowMemoryBackpressure()
}

// syncLowMemoryBackpressure wires engine.AvailableMemoryBytes into upstream tsubasa/memory.From
// exclusively under low-memory mode when the platform reports a positive available-memory figure.
// Calling tsubasamemory.Keep is intentionally avoided so libtsubasax's 32 MiB GOMEMLIMIT remains
// the single source of truth via runtime debug.SetMemoryLimit(-1).
func syncLowMemoryBackpressure() bool {
	if !isLowMemoryMode() || engine.AvailableMemoryBytes() <= 0 {
		if lowMemSourceRegistered.Swap(false) {
			tsubasamemory.From(nil, 0)
		}
		return false
	}
	if lowMemSourceRegistered.Load() {
		return true
	}
	tsubasamemory.From(engine.AvailableMemoryBytes, lowMemAvailableLeastBytes)
	lowMemSourceRegistered.Store(true)
	return true
}

func resetLowMemoryBackpressure() {
	lowMemSourceRegistered.Store(false)
	tsubasamemory.From(nil, 0)
}
