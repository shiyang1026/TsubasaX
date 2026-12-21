package liboro

import (
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"sync/atomic"
	"testing"

	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/allrealai/oro-proxy/core/engine"
)

func saveAndRestoreFullRuntime(t *testing.T) {
	t.Helper()
	saveAndRestoreRuntime(t)
	prevProcs := runtime.GOMAXPROCS(0)
	t.Cleanup(func() {
		runtime.GOMAXPROCS(prevProcs)
	})
}

func TestComputeSoftMemoryLimitBoundaries(t *testing.T) {
	assert.Equal(t, int64(0), computeSoftMemoryLimit(0, true))
	assert.Equal(t, int64(32<<20), computeSoftMemoryLimit(50<<20, true))
	assert.Equal(t, int64(40<<20), computeSoftMemoryLimit(50<<20, false))
	assert.Equal(t, int64(10<<20), computeSoftMemoryLimit(20<<20, true))
	assert.Equal(t, int64(12<<20), computeSoftMemoryLimit(24<<20, true))

	// Verify monotonic non-decreasing soft limits across increasing hard budgets.
	var prev int64
	for mb := int64(1); mb <= 128; mb++ {
		cur := computeSoftMemoryLimit(mb<<20, true)
		assert.GreaterOrEqual(t, cur, prev, "soft limit must be monotonic at %d MiB", mb)
		prev = cur
	}
}

func TestSetupAppliesLowMemoryDefaultsAndExplicitOverrides(t *testing.T) {
	saveAndRestoreFullRuntime(t)
	base := t.TempDir()

	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: filepath.Join(base, "work"),
		TempPath:    filepath.Join(base, "tmp"),
	}))

	if engine.IsLowMemory() {
		assert.Equal(t, int64(32<<20), debug.SetMemoryLimit(-1))
		assert.Equal(t, defaultLowMemMaxProcs, runtime.GOMAXPROCS(0))
		prevGC := debug.SetGCPercent(defaultLowMemGCPercent)
		assert.Equal(t, defaultLowMemGCPercent, prevGC)
	}

	require.NoError(t, Setup(&SetupOptions{
		BasePath:         base,
		WorkingPath:      filepath.Join(base, "work"),
		TempPath:         filepath.Join(base, "tmp"),
		MemoryLimitBytes: 40 << 20,
		GCPercent:        25,
		MaxProcs:         1,
	}))
	expectedSoft := computeSoftMemoryLimit(40<<20, engine.IsLowMemory())
	assert.Equal(t, expectedSoft, debug.SetMemoryLimit(-1))
	assert.Equal(t, 1, runtime.GOMAXPROCS(0))
	prevGC := debug.SetGCPercent(25)
	assert.Equal(t, 25, prevGC)
}

func TestDeriveTsubasaPSKContract(t *testing.T) {
	caps := engine.BuildCapabilities()
	hasTsubasa := slices.Contains(caps.Plugins, "tsubasa")

	if !hasTsubasa {
		_, err := DeriveTsubasaPSK("any-password")
		require.Error(t, err)
		return
	}

	_, err := DeriveTsubasaPSK("")
	require.Error(t, err)

	psk1, err := DeriveTsubasaPSK("oro-mobile-host-app-kdf")
	require.NoError(t, err)
	assert.Len(t, psk1, 64)

	psk2, err := DeriveTsubasaPSK("oro-mobile-host-app-kdf")
	require.NoError(t, err)
	assert.Equal(t, psk1, psk2)
}

func TestHandleMemoryPressureAndReadMemoryStats(t *testing.T) {
	saveAndRestoreFullRuntime(t)
	base := t.TempDir()
	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: filepath.Join(base, "work"),
		TempPath:    filepath.Join(base, "tmp"),
	}))

	// Calling package-level handlers before any service starts must not panic.
	HandleMemoryPressure(MemoryPressureNormal)
	HandleMemoryPressure(MemoryPressureWarning)
	HandleMemoryPressure(MemoryPressureCritical)
	FreeOSMemory()

	cfg := `{
		"log": {"disabled": true},
		"inbounds": [
			{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}
		],
		"outbounds": [
			{"type": "direct", "tag": "direct"}
		],
		"route": {"final": "direct"}
	}`

	svc, err := NewService(cfg, nil)
	require.NoError(t, err)
	require.NoError(t, svc.Start())

	svc.HandleMemoryPressure(MemoryPressureNormal)
	svc.HandleMemoryPressure(MemoryPressureWarning)
	HandleMemoryPressure(MemoryPressureCritical)

	stats := ReadMemoryStats()
	require.NotNil(t, stats)
	assert.Positive(t, stats.HeapSys)
	assert.Positive(t, stats.NumGoroutine)
	assert.Positive(t, stats.GoMaxProcs)

	require.NoError(t, svc.Close())
	// Post-close pressure call must remain safe.
	svc.HandleMemoryPressure(MemoryPressureCritical)
}

func TestEngineInstanceMemoryPressureNotifiesPluginHook(t *testing.T) {
	var lastLevel atomic.Int32
	var calls atomic.Int32

	plugin := engine.OutboundPlugin{
		Name: "pressure-probe",
		Register: func(_ *outbound.Registry) {
		},
		OnMemoryPressure: func(level engine.MemoryPressureLevel) {
			lastLevel.Store(int32(level))
			calls.Add(1)
		},
	}

	cfg := `{
		"log": {"disabled": true},
		"outbounds": [{"type": "direct", "tag": "direct"}],
		"route": {"final": "direct"}
	}`
	inst, err := engine.New(t.Context(), engine.Options{
		ConfigJSON:           []byte(cfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	inst.HandleMemoryPressure(engine.MemoryPressureNormal)
	assert.Equal(t, int32(0), calls.Load())

	inst.HandleMemoryPressure(engine.MemoryPressureWarning)
	assert.Equal(t, int32(1), calls.Load())
	assert.Equal(t, int32(engine.MemoryPressureWarning), lastLevel.Load())

	inst.HandleMemoryPressure(engine.MemoryPressureCritical)
	assert.Equal(t, int32(2), calls.Load())
	assert.Equal(t, int32(engine.MemoryPressureCritical), lastLevel.Load())
}

func BenchmarkMemoryPressureRecovery(b *testing.B) {
	prevLimit := debug.SetMemoryLimit(32 << 20)
	prevGC := debug.SetGCPercent(30)
	b.Cleanup(func() {
		debug.SetMemoryLimit(prevLimit)
		debug.SetGCPercent(prevGC)
	})

	var releasedSum uint64
	b.ResetTimer()
	for b.Loop() {
		// Allocate transient 8 MiB burst then drop references before pressure callback.
		burst := make([][]byte, 64)
		for i := range burst {
			buf := make([]byte, 128<<10)
			buf[0] = byte(i)
			burst[i] = buf
		}
		clear(burst)
		runtime.KeepAlive(burst)

		HandleMemoryPressure(MemoryPressureWarning)
		var ms runtime.MemStats
		runtime.ReadMemStats(&ms)
		releasedSum += ms.HeapReleased
	}
	b.StopTimer()
	b.ReportMetric(float64(releasedSum)/float64(max(b.N, 1))/(1024*1024), "avg_heap_released_MiB")
}
