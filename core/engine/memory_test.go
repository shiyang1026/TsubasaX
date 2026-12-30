package engine_test

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

func TestAvailableMemoryProviderOverrideAndReset(t *testing.T) {
	t.Cleanup(func() {
		engine.RegisterAvailableMemoryProvider(nil)
	})

	engine.RegisterAvailableMemoryProvider(func() int64 { return 24 << 20 })
	assert.Equal(t, int64(24<<20), engine.AvailableMemoryBytes())

	engine.RegisterAvailableMemoryProvider(func() int64 { return -128 })
	assert.Equal(t, int64(0), engine.AvailableMemoryBytes())

	engine.RegisterAvailableMemoryProvider(nil)
	assert.GreaterOrEqual(t, engine.AvailableMemoryBytes(), int64(0))
}
