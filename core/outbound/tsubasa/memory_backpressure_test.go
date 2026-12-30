package tsubasa

import (
	"runtime/debug"
	"sync/atomic"
	"testing"

	tsubasamemory "github.com/AFK-in-RL/tsubasa/memory"
	"github.com/stretchr/testify/assert"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

func TestLowMemoryBackpressureRegistrationAndGating(t *testing.T) {
	t.Cleanup(func() {
		engine.RegisterAvailableMemoryProvider(nil)
		resetLowMemoryBackpressure()
		syncLowMemoryBackpressure()
	})
	resetLowMemoryBackpressure()

	var avail atomic.Int64
	engine.RegisterAvailableMemoryProvider(avail.Load)

	// Zero available memory must never enable tsubasa/memory.From (would trip the 7 MiB wall permanently).
	avail.Store(0)
	assert.False(t, syncLowMemoryBackpressure())
	assert.True(t, tsubasamemory.Take(4096))

	if !isLowMemoryMode() {
		// Desktop builds must keep tsubasa/memory.From disabled regardless of available memory.
		avail.Store(4 << 20)
		assert.False(t, syncLowMemoryBackpressure())
		assert.True(t, tsubasamemory.Take(4096))
		return
	}

	// Low-memory build enables From when available memory > 0 without overwriting GOMEMLIMIT.
	prevLimit := debug.SetMemoryLimit(-1)
	avail.Store(20 << 20)
	assert.True(t, syncLowMemoryBackpressure())
	assert.Equal(t, prevLimit, tsubasamemory.Limit())
	assert.True(t, tsubasamemory.Take(4096))

	// When available memory drops below the 7 MiB wall and credit drains, Take rejects and Room reports full.
	avail.Store(4 << 20)
	resetLowMemoryBackpressure()
	assert.True(t, syncLowMemoryBackpressure())
	assert.False(t, tsubasamemory.Take(4096))
	_, full := tsubasamemory.Room()
	assert.True(t, full)

	// Restoring available memory above wall recovers admission.
	avail.Store(20 << 20)
	assert.True(t, tsubasamemory.Take(4096))
}
