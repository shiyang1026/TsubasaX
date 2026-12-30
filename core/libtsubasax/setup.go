package libtsubasax

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"runtime/metrics"
	"strconv"
	"strings"
	"sync"

	"github.com/sagernet/sing-box/service/oomkiller"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

const (
	defaultGCPercent          = 100
	defaultLowMemLimitBytes   = int64(oomkiller.DefaultAppleNetworkExtensionMemoryLimit)
	defaultLowMemReserveBytes = 18 << 20
	// GOGC=50 paired with GOMEMLIMIT=32 MiB (50 MiB - 18 MiB reserve) matches sing-box SFI's
	// NetworkExtension tuning once TCP moves off userspace gVisor onto the XNU system stack.
	defaultLowMemGCPercent = 50
	// Two Go Ps let tsubasa stream.Conn enable parallel framing/crypto and Go GC mark concurrently
	// with packet forwarding while bounding worker M threads inside the iOS NE sandbox.
	defaultLowMemMaxProcs = 2

	MemoryPressureNormal   int32 = 0
	MemoryPressureWarning  int32 = 1
	MemoryPressureCritical int32 = 2
)

type SetupOptions struct {
	BasePath         string
	WorkingPath      string
	TempPath         string
	CrashLogPath     string
	FixAndroidStack  bool
	MemoryLimitBytes int64
	GCPercent        int32
	MaxProcs         int32
}

type MemoryStats struct {
	HeapAlloc        int64
	HeapInuse        int64
	HeapIdle         int64
	HeapReleased     int64
	HeapSys          int64
	ProcessFootprint int64
	AvailableMemory  int64
	NumGoroutine     int32
	GoMaxProcs       int32
}

type runtimeSetup struct {
	basePath        string
	workingPath     string
	tempPath        string
	userID          int
	groupID         int
	fixAndroidStack bool
}

var (
	setupMu    sync.RWMutex
	setupState runtimeSetup

	activeServicesMu sync.Mutex
	activeServices   = make(map[*BoxService]struct{})
)

func init() {
	debug.SetPanicOnFault(true)
	debug.SetTraceback("all")
}

func computeSoftMemoryLimit(limitBytes int64, lowMem bool) int64 {
	if limitBytes <= 0 {
		return 0
	}
	softLimit := (limitBytes / 5) * 4
	if lowMem {
		reserved := max(limitBytes-defaultLowMemReserveBytes, (limitBytes*2)/5)
		if reserved < softLimit {
			softLimit = reserved
		}
	}
	if softLimit == 0 {
		softLimit = limitBytes
	}
	return softLimit
}

func Setup(options *SetupOptions) error {
	if options == nil {
		return errors.New("setup options must not be nil")
	}

	if options.WorkingPath != "" {
		if err := os.MkdirAll(options.WorkingPath, 0o750); err != nil {
			return fmt.Errorf("create working path: %w", err)
		}
	}
	if options.TempPath != "" {
		if err := os.MkdirAll(options.TempPath, 0o750); err != nil {
			return fmt.Errorf("create temp path: %w", err)
		}
	}
	if crashLogPath := strings.TrimSpace(options.CrashLogPath); crashLogPath != "" {
		if err := configureCrashOutput(crashLogPath); err != nil {
			return err
		}
	}

	setupMu.Lock()
	setupState = runtimeSetup{
		basePath:        options.BasePath,
		workingPath:     options.WorkingPath,
		tempPath:        options.TempPath,
		userID:          os.Getuid(),
		groupID:         os.Getgid(),
		fixAndroidStack: options.FixAndroidStack,
	}
	setupMu.Unlock()

	lowMem := engine.IsLowMemory()
	limitBytes := options.MemoryLimitBytes
	gcPercent := int(options.GCPercent)
	maxProcs := int(options.MaxProcs)

	if lowMem {
		if limitBytes == 0 {
			limitBytes = defaultLowMemLimitBytes
		}
		if gcPercent == 0 {
			gcPercent = defaultLowMemGCPercent
		}
		if maxProcs == 0 {
			maxProcs = defaultLowMemMaxProcs
		}
	}

	if limitBytes > 0 {
		softLimit := computeSoftMemoryLimit(limitBytes, lowMem)
		if gcPercent <= 0 {
			gcPercent = defaultGCPercent
		}
		engine.ApplyRuntimeMemoryPolicy(softLimit, gcPercent, maxProcs)
	} else {
		debug.SetMemoryLimit(math.MaxInt64)
		if gcPercent <= 0 {
			gcPercent = defaultGCPercent
		}
		engine.ApplyRuntimeMemoryPolicy(0, gcPercent, maxProcs)
	}
	return nil
}

func configureCrashOutput(path string) error {
	cleanPath := filepath.Clean(path)
	if dir := filepath.Dir(cleanPath); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o750); err != nil {
			return fmt.Errorf("create crash log dir: %w", err)
		}
	}
	f, err := os.OpenFile(cleanPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return fmt.Errorf("open crash log file: %w", err)
	}
	setErr := debug.SetCrashOutput(f, debug.CrashOptions{})
	// debug.SetCrashOutput duplicates the file descriptor internally, so closing f immediately avoids fd leaks.
	closeErr := f.Close()
	if setErr != nil {
		return fmt.Errorf("set crash output: %w", setErr)
	}
	if closeErr != nil {
		return fmt.Errorf("close crash log file: %w", closeErr)
	}
	return nil
}

func ClearCrashOutput() {
	_ = debug.SetCrashOutput(nil, debug.CrashOptions{})
}

func currentSetup() runtimeSetup {
	setupMu.RLock()
	defer setupMu.RUnlock()
	return setupState
}

func registerService(s *BoxService) {
	if s == nil {
		return
	}
	activeServicesMu.Lock()
	activeServices[s] = struct{}{}
	activeServicesMu.Unlock()
}

func unregisterService(s *BoxService) {
	if s == nil {
		return
	}
	activeServicesMu.Lock()
	delete(activeServices, s)
	activeServicesMu.Unlock()
}

func toEnginePressureLevel(level int32) engine.MemoryPressureLevel {
	switch {
	case level >= MemoryPressureCritical:
		return engine.MemoryPressureCritical
	case level >= MemoryPressureWarning:
		return engine.MemoryPressureWarning
	default:
		return engine.MemoryPressureNormal
	}
}

func FreeOSMemory() {
	engine.ReclaimOSMemory(0)
}

func HandleMemoryPressure(level int32) {
	activeServicesMu.Lock()
	services := make([]*BoxService, 0, len(activeServices))
	for s := range activeServices {
		services = append(services, s)
	}
	activeServicesMu.Unlock()

	engineLevel := toEnginePressureLevel(level)
	extraPlugins := make([]engine.OutboundPlugin, 0, len(services))
	for _, s := range services {
		extraPlugins = append(extraPlugins, s.reclaimMemory(engineLevel)...)
	}
	engine.RunProcessMemoryReclaim(engineLevel, extraPlugins...)
}

func ReadProcessFootprint() int64 {
	return clampUint64ToInt64(processFootprintBytes())
}

func ReadMemoryStats() *MemoryStats {
	samples := [4]metrics.Sample{
		{Name: "/memory/classes/heap/objects:bytes"},
		{Name: "/memory/classes/heap/unused:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
	}
	// runtime/metrics reads heap counters without the STW pause of runtime.ReadMemStats.
	metrics.Read(samples[:])

	metricUint64 := func(s metrics.Sample) uint64 {
		if s.Value.Kind() == metrics.KindUint64 {
			return s.Value.Uint64()
		}
		return 0
	}

	heapObjects := metricUint64(samples[0])
	heapUnused := metricUint64(samples[1])
	heapFree := metricUint64(samples[2])
	heapReleased := metricUint64(samples[3])
	heapInuse := heapObjects + heapUnused
	heapIdle := heapFree + heapReleased
	heapSys := heapInuse + heapIdle

	return &MemoryStats{
		HeapAlloc:        clampUint64ToInt64(heapObjects),
		HeapInuse:        clampUint64ToInt64(heapInuse),
		HeapIdle:         clampUint64ToInt64(heapIdle),
		HeapReleased:     clampUint64ToInt64(heapReleased),
		HeapSys:          clampUint64ToInt64(heapSys),
		ProcessFootprint: clampUint64ToInt64(processFootprintBytes()),
		AvailableMemory:  engine.AvailableMemoryBytes(),
		NumGoroutine:     clampInt32(runtime.NumGoroutine()),
		GoMaxProcs:       clampInt32(runtime.GOMAXPROCS(0)),
	}
}

func parseProcMemoryKiB(content []byte, field string) (uint64, bool) {
	for line := range strings.SplitSeq(string(content), "\n") {
		rest, ok := strings.CutPrefix(line, field)
		if !ok {
			continue
		}
		fields := strings.Fields(rest)
		if len(fields) == 0 {
			return 0, false
		}
		kb, err := strconv.ParseUint(fields[0], 10, 64)
		if err != nil {
			return 0, false
		}
		return kb * 1024, true
	}
	return 0, false
}

func clampUint64ToInt64(v uint64) int64 {
	if v > math.MaxInt64 {
		return math.MaxInt64
	}
	return int64(v)
}

func Version() string {
	return engine.FullVersion()
}

func CoreVersion() string {
	return engine.Version
}

func SingBoxVersion() string {
	return engine.SingBoxVersion()
}

func GoVersion() string {
	return runtime.Version() + ", " + runtime.GOOS + "/" + runtime.GOARCH
}
