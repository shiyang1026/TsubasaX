package liboro

import (
	"errors"
	"fmt"
	"math"
	"os"
	"runtime"
	"runtime/debug"
	"sync"

	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/service/oomkiller"

	"github.com/allrealai/oro-proxy/core/engine"
)

const defaultGCPercent = 100

type SetupOptions struct {
	BasePath         string
	WorkingPath      string
	TempPath         string
	FixAndroidStack  bool
	MemoryLimitBytes int64
	GCPercent        int32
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
)

func init() {
	debug.SetPanicOnFault(true)
	debug.SetTraceback("all")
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

	limitBytes := options.MemoryLimitBytes
	gcPercent := int(options.GCPercent)
	if limitBytes == 0 && C.IsIos {
		limitBytes = oomkiller.DefaultAppleNetworkExtensionMemoryLimit
		if gcPercent == 0 {
			gcPercent = oomkiller.DefaultAppleNetworkExtensionGCPercent
		}
	}
	if limitBytes > 0 {
		softLimit := (limitBytes / 5) * 4
		if softLimit == 0 {
			softLimit = limitBytes
		}
		if gcPercent <= 0 {
			gcPercent = defaultGCPercent
		}
		engine.ApplyMemoryPolicy(softLimit, gcPercent)
	} else {
		debug.SetMemoryLimit(math.MaxInt64)
		if gcPercent <= 0 {
			gcPercent = defaultGCPercent
		}
		engine.ApplyMemoryPolicy(0, gcPercent)
	}
	return nil
}

func currentSetup() runtimeSetup {
	setupMu.RLock()
	defer setupMu.RUnlock()
	return setupState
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
