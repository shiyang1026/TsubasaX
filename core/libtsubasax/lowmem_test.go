package libtsubasax

import (
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"sync/atomic"
	"testing"

	"github.com/sagernet/sing-box/adapter/outbound"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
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
	assert.Equal(t, int64(30<<20), computeSoftMemoryLimit(48<<20, true))
	assert.Equal(t, int64(46<<20), computeSoftMemoryLimit(64<<20, true))
	assert.Equal(t, int64(40<<20), computeSoftMemoryLimit(50<<20, false))
	assert.Equal(t, int64(8<<20), computeSoftMemoryLimit(20<<20, true))
	assert.Equal(t, int64((24<<20)*2/5), computeSoftMemoryLimit(24<<20, true))

	// Verify monotonic non-decreasing soft limits across increasing hard budgets.
	var prev int64
	for mb := int64(1); mb <= 128; mb++ {
		cur := computeSoftMemoryLimit(mb<<20, true)
		assert.GreaterOrEqual(t, cur, prev, "soft limit must be monotonic at %d MiB", mb)
		prev = cur
	}
}

func TestParseProcMemoryKiB(t *testing.T) {
	smapsRollup := []byte("00400000-7fff0000 ---p 00000000 00:00 0 [rollup]\n" +
		"Rss:              142800 kB\n" +
		"Pss:               38400 kB\n" +
		"Pss_Anon:          24576 kB\n")
	pss, ok := parseProcMemoryKiB(smapsRollup, "Pss:")
	require.True(t, ok)
	assert.Equal(t, uint64(38400*1024), pss)

	procStatus := []byte("Name:\ttsubasax:vpn\nVmRSS:\t  142800 kB\nRssAnon:\t   24576 kB\n")
	anon, ok := parseProcMemoryKiB(procStatus, "RssAnon:")
	require.True(t, ok)
	assert.Equal(t, uint64(24576*1024), anon)

	_, ok = parseProcMemoryKiB(procStatus, "Pss:")
	assert.False(t, ok)

	_, ok = parseProcMemoryKiB([]byte("Pss: not-a-number kB\n"), "Pss:")
	assert.False(t, ok)

	_, ok = parseProcMemoryKiB(nil, "Pss:")
	assert.False(t, ok)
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
		assert.Equal(t, 2, runtime.GOMAXPROCS(0))
		prevGC := debug.SetGCPercent(defaultLowMemGCPercent)
		assert.Equal(t, defaultLowMemGCPercent, prevGC)
		assert.Equal(t, 50, prevGC)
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

	psk1, err := DeriveTsubasaPSK("tsubasax-mobile-host-app-kdf")
	require.NoError(t, err)
	assert.Len(t, psk1, 64)

	psk2, err := DeriveTsubasaPSK("tsubasax-mobile-host-app-kdf")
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
	assert.Equal(t, stats.HeapInuse+stats.HeapIdle, stats.HeapSys)
	assert.Positive(t, stats.NumGoroutine)
	assert.Positive(t, stats.GoMaxProcs)
	assert.GreaterOrEqual(t, ReadProcessFootprint(), int64(0))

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

type recordingLogPlatform struct {
	fakePlatformInterface
	levels   []int32
	messages []string
}

func (r *recordingLogPlatform) WriteLog(level int32, message string) {
	r.levels = append(r.levels, level)
	r.messages = append(r.messages, message)
}

func TestPlatformLogWriterFiltersByConfiguredLevel(t *testing.T) {
	rec := &recordingLogPlatform{}
	w := newPlatformLogWriter(rec, `{"log":{"level":"info"}}`)
	w.WriteMessage(boxlog.LevelError, "\x1b[31mERROR\x1b[0m err")
	w.WriteMessage(boxlog.LevelWarn, "warn")
	w.WriteMessage(boxlog.LevelInfo, "\x1b[36mINFO\x1b[0m[\x1b[38;5;123m0001\x1b[0m] info")
	w.WriteMessage(boxlog.LevelDebug, "debug-filtered")
	w.WriteMessage(boxlog.LevelTrace, "trace-filtered")
	assert.Equal(t, []int32{
		int32(boxlog.LevelError),
		int32(boxlog.LevelWarn),
		int32(boxlog.LevelInfo),
	}, rec.levels)
	assert.Equal(t, []string{
		"ERROR err",
		"warn",
		"INFO[0001] info",
	}, rec.messages)

	recDisabled := &recordingLogPlatform{}
	wDisabled := newPlatformLogWriter(recDisabled, `{"log":{"disabled":true,"level":"debug"}}`)
	wDisabled.WriteMessage(boxlog.LevelError, "suppressed")
	assert.Empty(t, recDisabled.levels)

	// JSONC comments and trailing commas must parse consistently with engine.New.
	lvl, dis := parseConfigLogPolicy(`{
		// sing-box extended json comment
		"log": { "level": "warn", },
	}`)
	assert.Equal(t, boxlog.LevelWarn, lvl)
	assert.False(t, dis)

	// Empty, invalid level, or malformed JSON falls back safely to LevelInfo enabled.
	lvlEmpty, disEmpty := parseConfigLogPolicy(`{"log":{"level":""}}`)
	assert.Equal(t, boxlog.LevelInfo, lvlEmpty)
	assert.False(t, disEmpty)

	lvlInvalid, disInvalid := parseConfigLogPolicy(`{"log":{"level":"bogus"}}`)
	assert.Equal(t, boxlog.LevelInfo, lvlInvalid)
	assert.False(t, disInvalid)

	lvlMalformed, disMalformed := parseConfigLogPolicy(`not-json`)
	assert.Equal(t, boxlog.LevelInfo, lvlMalformed)
	assert.False(t, disMalformed)
}

func TestPlatformConnectionOwnerFinderAndroidContract(t *testing.T) {
	assert.True(t, platformConnectionOwnerFinderEnabled(true))
	owner, err := platformConnectionOwner(true)
	require.NoError(t, err)
	require.NotNil(t, owner)
	assert.Equal(t, int32(-1), owner.UserId)

	assert.False(t, platformConnectionOwnerFinderEnabled(false))
	ownerNonAndroid, err := platformConnectionOwner(false)
	assert.Nil(t, ownerNonAndroid)
	require.ErrorIs(t, err, os.ErrInvalid)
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
