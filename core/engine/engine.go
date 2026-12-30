package engine

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/experimental/clashmode"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/internal/registry"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

var Version = "dev"

const (
	defaultPostStartReclaimDelay  = 350 * time.Millisecond
	defaultStartupPrewarmTimeout  = 8 * time.Second
	maxStartupPrewarmResolveDepth = 8
)

type (
	OutboundPlugin       = registry.OutboundPlugin
	ControlDeps          = registry.ControlDeps
	Capabilities         = registry.Capabilities
	ControlRouteProvider = controlapi.RouteProvider
	MemoryPressureLevel  = registry.MemoryPressureLevel
)

const (
	MemoryPressureNormal   = registry.MemoryPressureNormal
	MemoryPressureWarning  = registry.MemoryPressureWarning
	MemoryPressureCritical = registry.MemoryPressureCritical
)

type Options struct {
	ConfigJSON           []byte
	WorkingDir           string
	TempDir              string
	SetFileOwner         bool
	UserID               int
	GroupID              int
	PlatformInterface    adapter.PlatformInterface
	PlatformLogWriter    boxlog.PlatformWriter
	AttachLogWriter      boxlog.PlatformWriter
	LocalDNSTransport    dns.TransportConstructorFunc[option.LocalDNSServerOptions]
	ExtraOutboundPlugins []OutboundPlugin
	ExtraControlRoutes   []ControlRouteProvider
	dnsObserver          registry.DNSObserver
}

type instanceState uint8

const (
	stateInit instanceState = iota
	stateStarting
	stateStarted
	stateClosing
	stateClosed
)

type Instance struct {
	mu                    sync.Mutex
	opWG                  sync.WaitGroup
	box                   *box.Box
	runCtx                context.Context
	cancel                context.CancelFunc
	controlAPI            *controlapi.Runtime
	trafficHistory        *trafficHistoryRing
	trafficMgr            *trafficcontrol.Manager
	clashMode             *clashmode.Manager
	dnsDecisions          *dnsDecisionRing
	routeRef              *instanceRouteRef
	dnsRuleOpts           []option.DNSRule
	dnsFinalServer        string
	dnsTryMu              sync.Mutex
	dnsTryRules           []adapter.DNSRule
	dnsTryReady           bool
	dnsTryClosed          bool
	postStartReclaim      func()
	postStartReclaimDelay time.Duration
	startupPrewarmTimeout time.Duration
	extraPlugins          []OutboundPlugin
	state                 instanceState
	startDone             chan struct{}
	closeDone             chan struct{}
	closeErr              error
}

func RegisterPlugin(plugin OutboundPlugin) error {
	return registry.RegisterPlugin(plugin)
}

func BuildCapabilities(extraPlugins ...OutboundPlugin) Capabilities {
	return registry.InspectCapabilities(extraPlugins...)
}

func IsLowMemory() bool {
	return registry.IsLowMemory()
}

func NotifyPluginMemoryPressure(level MemoryPressureLevel, extraPlugins ...OutboundPlugin) {
	registry.NotifyMemoryPressure(level, extraPlugins...)
}

var (
	reclaimInFlight     atomic.Bool
	lastReclaimUnixNano atomic.Int64
)

// ReclaimOSMemory executes a two-cycle GC + OS page scavenge (draining sync.Pool
// victims before returning freed spans to the OS), serialized process-wide with an
// optional minimum cooldown since the last completed reclaim.
func ReclaimOSMemory(minCooldown time.Duration) bool {
	if minCooldown > 0 {
		if last := lastReclaimUnixNano.Load(); last > 0 && time.Since(time.Unix(0, last)) < minCooldown {
			return false
		}
	}
	if !reclaimInFlight.CompareAndSwap(false, true) {
		return false
	}
	defer func() {
		lastReclaimUnixNano.Store(time.Now().UnixNano())
		reclaimInFlight.Store(false)
	}()

	runtime.GC()
	debug.FreeOSMemory()
	return true
}

func RunProcessMemoryReclaim(level MemoryPressureLevel, extraPlugins ...OutboundPlugin) {
	if level < MemoryPressureWarning {
		return
	}
	NotifyPluginMemoryPressure(level, extraPlugins...)
	ReclaimOSMemory(0)
}

func SingBoxVersion() string {
	if C.Version != "" && C.Version != "unknown" {
		return C.Version
	}
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == "github.com/sagernet/sing-box" && dep.Version != "" {
				return strings.TrimPrefix(dep.Version, "v")
			}
		}
	}
	return C.Version
}

func FullVersion() string {
	caps := BuildCapabilities()
	tags := "none"
	if len(caps.BuildTags) > 0 {
		tags = strings.Join(caps.BuildTags, ",")
	}
	return fmt.Sprintf(
		"tsubasax-core %s (sing-box %s, %s %s/%s, tags: %s)",
		Version,
		SingBoxVersion(),
		runtime.Version(),
		runtime.GOOS,
		runtime.GOARCH,
		tags,
	)
}

func ApplyMemoryPolicy(limitBytes int64, gcPercent int) (prevLimit int64, prevGC int) {
	prevLimit, prevGC, _ = ApplyRuntimeMemoryPolicy(limitBytes, gcPercent, 0)
	return prevLimit, prevGC
}

func ApplyRuntimeMemoryPolicy(limitBytes int64, gcPercent int, maxProcs int) (prevLimit int64, prevGC int, prevProcs int) {
	prevLimit = debug.SetMemoryLimit(-1)
	if limitBytes > 0 {
		prevLimit = debug.SetMemoryLimit(limitBytes)
	}
	prevGC = -1
	if gcPercent > 0 {
		prevGC = debug.SetGCPercent(gcPercent)
	}
	prevProcs = runtime.GOMAXPROCS(0)
	if maxProcs > 0 {
		prevProcs = runtime.GOMAXPROCS(maxProcs)
	}
	return prevLimit, prevGC, prevProcs
}

func buildContext(ctx context.Context, opts Options) (context.Context, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if opts.WorkingDir != "" || opts.TempDir != "" {
		// Default to current process UID/GID so sing filemanager does not attempt Chown(0, 0) on non-root Unix or Windows.
		uid, gid := os.Getuid(), os.Getgid()
		if opts.SetFileOwner {
			uid, gid = opts.UserID, opts.GroupID
		}
		ctx = filemanager.WithDefault(ctx, opts.WorkingDir, opts.TempDir, uid, gid)
	}
	regCtx, err := registry.Context(ctx, registry.Options{
		ExtraOutboundPlugins: opts.ExtraOutboundPlugins,
		ExtraControlRoutes:   opts.ExtraControlRoutes,
		LocalDNSTransport:    opts.LocalDNSTransport,
		DNSObserver:          opts.dnsObserver,
	})
	if err != nil {
		return nil, fmt.Errorf("build core registry context: %w", err)
	}
	return regCtx, nil
}

func ParseConfig(ctx context.Context, configJSON []byte, extraPlugins ...OutboundPlugin) (option.Options, error) {
	if len(bytes.TrimSpace(configJSON)) == 0 {
		return option.Options{}, errors.New("config json must not be empty")
	}
	regCtx, err := buildContext(ctx, Options{ExtraOutboundPlugins: extraPlugins})
	if err != nil {
		return option.Options{}, err
	}
	parsed, err := json.UnmarshalExtendedContext[option.Options](regCtx, configJSON)
	if err != nil {
		return option.Options{}, fmt.Errorf("decode config: %w", err)
	}
	return parsed, nil
}

func CheckConfig(ctx context.Context, opts Options) error {
	if len(bytes.TrimSpace(opts.ConfigJSON)) == 0 {
		return errors.New("config json must not be empty")
	}
	regCtx, err := buildContext(ctx, opts)
	if err != nil {
		return err
	}
	parsed, err := json.UnmarshalExtendedContext[option.Options](regCtx, opts.ConfigJSON)
	if err != nil {
		return fmt.Errorf("decode config: %w", err)
	}

	checkCtx, cancel := context.WithCancel(regCtx)
	defer cancel()

	pif := opts.PlatformInterface
	if pif == nil {
		pif = (*platformInterfaceStub)(nil)
	}
	checkCtx = service.ContextWith[adapter.PlatformInterface](checkCtx, pif)

	instance, err := box.New(box.Options{
		Context: checkCtx,
		Options: parsed,
	})
	if err != nil {
		return fmt.Errorf("validate core config: %w", err)
	}
	if closeErr := instance.Close(); closeErr != nil {
		return fmt.Errorf("close validated instance: %w", closeErr)
	}
	return nil
}

func New(ctx context.Context, opts Options) (*Instance, error) {
	if len(bytes.TrimSpace(opts.ConfigJSON)) == 0 {
		return nil, errors.New("config json must not be empty")
	}
	trafficHistory := newTrafficHistoryRing()
	dnsDecisions := newDNSDecisionRing(IsLowMemory())
	routeRef := &instanceRouteRef{}
	optsCopy := opts
	optsCopy.dnsObserver = dnsDecisions.Observe
	optsCopy.ExtraControlRoutes = append(
		append([]controlapi.RouteProvider(nil), opts.ExtraControlRoutes...),
		trafficHistoryRouteProvider(trafficHistory),
		routeRef.provider(),
	)
	regCtx, err := buildContext(ctx, optsCopy)
	if err != nil {
		return nil, err
	}
	parsed, err := json.UnmarshalExtendedContext[option.Options](regCtx, opts.ConfigJSON)
	if err != nil {
		return nil, fmt.Errorf("decode config: %w", err)
	}
	if opts.PlatformLogWriter != nil {
		if parsed.Log == nil {
			parsed.Log = &option.LogOptions{}
		}
		parsed.Log.DisableColor = true
	}

	runCtx, cancel := context.WithCancel(regCtx)
	runCtx = service.ContextWithDefaultRegistry(runCtx)
	historyStorage := urltest.NewHistoryStorage()
	runCtx = service.ContextWithPtr(runCtx, historyStorage)
	controlRuntime := controlapi.NewRuntime()
	runCtx = controlapi.WithRuntime(runCtx, controlRuntime)
	var postStartReclaim func()
	if IsLowMemory() {
		var reclaimOnce sync.Once
		postStartReclaim = func() {
			reclaimOnce.Do(func() {
				ReclaimOSMemory(0)
			})
		}
		runCtx = tsubasaxgroup.WithPostStartReclaim(runCtx, postStartReclaim)
	}
	if opts.PlatformInterface != nil {
		runCtx = service.ContextWith[adapter.PlatformInterface](runCtx, opts.PlatformInterface)
	}

	b, err := box.New(box.Options{
		Context:           runCtx,
		Options:           parsed,
		PlatformLogWriter: opts.PlatformLogWriter,
	})
	if err != nil {
		cancel()
		return nil, fmt.Errorf("create sing-box instance: %w", err)
	}
	if opts.AttachLogWriter != nil {
		b.LogFactory().AttachPlatformWriter(opts.AttachLogWriter)
	}
	if controlRuntime.Handler() == nil {
		providers := append([]controlapi.RouteProvider{controlapi.CoreGroupsProvider(historyStorage)}, controlapi.RouteProvidersFromContext(regCtx)...)
		depProviders := controlapi.RouteProvidersWithDepsFromContext(regCtx)
		deps := controlapi.RouteDeps{Outbounds: b.Outbound(), Endpoints: b.Endpoint()}
		extMux, muxErr := controlapi.BuildExtensionMuxWithDeps(deps, providers, depProviders)
		if muxErr != nil {
			cancel()
			_ = b.Close()
			return nil, fmt.Errorf("build in-process control api routes: %w", muxErr)
		}
		metricsHandler := controlapi.MetricsHandler(runCtx, deps, controlapi.MetricsProvidersFromContext(regCtx))
		controlRuntime.SetHandler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == controlapi.MetricsRoutePath {
				metricsHandler.ServeHTTP(w, r)
				return
			}
			extMux.ServeHTTP(w, r)
		}))
	}

	trafficMgr := service.PtrFromContext[trafficcontrol.Manager](runCtx)
	clashMode := service.PtrFromContext[clashmode.Manager](runCtx)

	b.Router().AppendTracker(trafficHistory)
	dnsDecisions.attach(b, clashMode)

	var (
		dnsRuleOpts    []option.DNSRule
		dnsFinalServer string
	)
	if parsed.DNS != nil {
		dnsRuleOpts = parsed.DNS.Rules
		dnsFinalServer = parsed.DNS.Final
	}

	inst := &Instance{
		box:              b,
		runCtx:           runCtx,
		cancel:           cancel,
		controlAPI:       controlRuntime,
		trafficHistory:   trafficHistory,
		trafficMgr:       trafficMgr,
		clashMode:        clashMode,
		dnsDecisions:     dnsDecisions,
		routeRef:         routeRef,
		dnsRuleOpts:      dnsRuleOpts,
		dnsFinalServer:   dnsFinalServer,
		postStartReclaim: postStartReclaim,
		extraPlugins:     append([]OutboundPlugin(nil), opts.ExtraOutboundPlugins...),
		state:            stateInit,
	}
	routeRef.ptr.Store(inst)
	return inst, nil
}

func (i *Instance) Start() error {
	i.mu.Lock()
	switch i.state {
	case stateInit:
		i.state = stateStarting
		i.startDone = make(chan struct{})
		b := i.box
		startDone := i.startDone
		if i.trafficHistory != nil {
			i.trafficHistory.resetStart()
		}
		i.mu.Unlock()

		err := b.Start()

		i.mu.Lock()
		defer close(startDone)
		if err != nil {
			if i.state == stateStarting {
				i.state = stateClosed
				i.cancel()
			}
			i.mu.Unlock()
			return fmt.Errorf("start core instance: %w", err)
		}
		if i.state == stateStarting {
			i.state = stateStarted
			reclaim := i.postStartReclaim
			runCtx := i.runCtx
			startAsyncReclaim := IsLowMemory() && reclaim != nil
			if startAsyncReclaim {
				i.opWG.Add(1)
			}
			var prewarmTarget tsubasaxgroup.Prewarmer
			if b != nil && runCtx != nil && (i.clashMode == nil || !strings.EqualFold(strings.TrimSpace(i.clashMode.Mode()), "direct")) {
				prewarmTarget = resolveStartupPrewarmTarget(b.Outbound())
			}
			if prewarmTarget != nil {
				i.opWG.Add(1)
			}
			i.mu.Unlock()
			if startAsyncReclaim {
				go i.runAsyncPostStartReclaim(runCtx, reclaim)
			}
			if prewarmTarget != nil {
				go i.runAsyncStartupPrewarm(runCtx, prewarmTarget)
			}
			return nil
		}
		// Close was requested while Start was running; Close owns box.Close once startDone closes.
		i.mu.Unlock()
		return errors.New("core instance closed during start")
	case stateStarting:
		i.mu.Unlock()
		return errors.New("core instance start already in progress")
	case stateStarted:
		i.mu.Unlock()
		return errors.New("core instance already started")
	default:
		i.mu.Unlock()
		return errors.New("core instance already closed")
	}
}

func (i *Instance) runAsyncPostStartReclaim(runCtx context.Context, reclaim func()) {
	defer i.opWG.Done()
	delay := i.postStartReclaimDelay
	if delay <= 0 {
		delay = defaultPostStartReclaimDelay
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-runCtx.Done():
		return
	case <-timer.C:
	}
	if runCtx.Err() != nil {
		return
	}
	reclaim()
}

func (i *Instance) runAsyncStartupPrewarm(runCtx context.Context, target tsubasaxgroup.Prewarmer) {
	defer i.opWG.Done()
	if runCtx.Err() != nil || target == nil {
		return
	}
	timeout := i.startupPrewarmTimeout
	if timeout <= 0 {
		timeout = defaultStartupPrewarmTimeout
	}
	prewarmCtx, cancel := context.WithTimeout(runCtx, timeout)
	defer cancel()
	_ = target.Prewarm(prewarmCtx)
}

func resolveStartupPrewarmTarget(mgr adapter.OutboundManager) tsubasaxgroup.Prewarmer {
	if mgr == nil {
		return nil
	}
	cur := mgr.Default()
	if cur == nil {
		return nil
	}
	visited := make(map[string]struct{}, 4)
	for range maxStartupPrewarmResolveDepth {
		if cur == nil || cur.Type() == C.TypeDirect || cur.Type() == C.TypeBlock {
			return nil
		}
		if pw, ok := cur.(tsubasaxgroup.Prewarmer); ok {
			return pw
		}
		grp, isGrp := cur.(adapter.OutboundGroup)
		if !isGrp {
			return nil
		}
		tag := cur.Tag()
		if tag != "" {
			if _, seen := visited[tag]; seen {
				return nil
			}
			visited[tag] = struct{}{}
		}
		next := grp.Selected(N.NetworkTCP)
		if next == nil || next == cur {
			return nil
		}
		cur = next
	}
	return nil
}

func (i *Instance) Close() error {
	i.mu.Lock()
	switch i.state {
	case stateClosed:
		i.mu.Unlock()
		return nil
	case stateClosing:
		closeDone := i.closeDone
		i.mu.Unlock()
		<-closeDone
		i.mu.Lock()
		err := i.closeErr
		i.mu.Unlock()
		return err
	}

	prevState := i.state
	startDone := i.startDone
	closeDone := make(chan struct{})
	i.state = stateClosing
	i.closeDone = closeDone
	b := i.box
	if i.routeRef != nil {
		i.routeRef.ptr.Store(nil)
	}
	if i.dnsDecisions != nil {
		i.dnsDecisions.detach()
	}
	i.cancel()
	i.mu.Unlock()

	if prevState == stateStarting && startDone != nil {
		<-startDone
	}
	i.opWG.Wait()
	i.closeDNSDryRunRules()

	var closeErr error
	if err := b.Close(); err != nil {
		closeErr = fmt.Errorf("close core instance: %w", err)
	}

	i.mu.Lock()
	i.closeErr = closeErr
	i.state = stateClosed
	close(closeDone)
	i.mu.Unlock()
	return closeErr
}

func (i *Instance) Box() *box.Box {
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.state == stateClosing || i.state == stateClosed {
		return nil
	}
	return i.box
}

func (i *Instance) DNSRouter() adapter.DNSRouter {
	i.mu.Lock()
	if i.state == stateClosing || i.state == stateClosed || i.runCtx == nil {
		i.mu.Unlock()
		return nil
	}
	runCtx := i.runCtx
	i.mu.Unlock()
	return service.FromContext[adapter.DNSRouter](runCtx)
}

func (i *Instance) ReclaimMemory(level MemoryPressureLevel) []OutboundPlugin {
	i.mu.Lock()
	extra := i.extraPlugins
	if i.state != stateStarted || i.box == nil {
		i.mu.Unlock()
		return extra
	}
	b := i.box
	runCtx := i.runCtx
	i.opWG.Add(1)
	i.mu.Unlock()
	defer i.opWG.Done()

	b.CloseIdleConnections()
	if level == MemoryPressureNormal {
		return extra
	}

	if runCtx != nil {
		if dnsRouter := service.FromContext[adapter.DNSRouter](runCtx); dnsRouter != nil {
			dnsRouter.ClearCache()
		}
	}
	if i.dnsDecisions != nil {
		i.dnsDecisions.Clear()
	}
	if IsLowMemory() {
		i.releaseDNSDryRunRules()
	}
	// Keep memory pressure reclaim non-destructive so active streams survive transient spikes;
	// oom-killer owns the last-resort ResetNetwork near the hard Jetsam ceiling.
	return extra
}

func (i *Instance) HandleMemoryPressure(level MemoryPressureLevel) {
	extra := i.ReclaimMemory(level)
	RunProcessMemoryReclaim(level, extra...)
}

func (i *Instance) ControlAPIAddr() string {
	i.mu.Lock()
	rt := i.controlAPI
	closed := i.state == stateClosing || i.state == stateClosed
	i.mu.Unlock()
	if closed || rt == nil {
		return ""
	}
	return rt.Addr()
}

func (i *Instance) ControlAPISecret() string {
	i.mu.Lock()
	rt := i.controlAPI
	closed := i.state == stateClosing || i.state == stateClosed
	i.mu.Unlock()
	if closed || rt == nil {
		return ""
	}
	return rt.Secret()
}

func (i *Instance) ControlAPITransport() string {
	i.mu.Lock()
	rt := i.controlAPI
	closed := i.state == stateClosing || i.state == stateClosed
	i.mu.Unlock()
	if closed || rt == nil {
		return ""
	}
	return rt.Transport()
}

func (i *Instance) ControlAPIHandler() http.Handler {
	i.mu.Lock()
	rt := i.controlAPI
	closed := i.state == stateClosing || i.state == stateClosed
	i.mu.Unlock()
	if closed || rt == nil {
		return nil
	}
	return rt.Handler()
}

type slogPlatformWriter struct {
	logger *slog.Logger
}

func NewSlogPlatformWriter(logger *slog.Logger) boxlog.PlatformWriter {
	if logger == nil {
		return nil
	}
	return &slogPlatformWriter{logger: logger}
}

func (w *slogPlatformWriter) WriteMessage(level boxlog.Level, message string) {
	msg := strings.TrimSpace(message)
	if msg == "" {
		return
	}
	switch {
	case level <= boxlog.LevelError:
		w.logger.Error(msg, logging.KeyEvent, "core_log")
	case level == boxlog.LevelWarn:
		w.logger.Warn(msg, logging.KeyEvent, "core_log")
	case level == boxlog.LevelInfo:
		w.logger.Info(msg, logging.KeyEvent, "core_log")
	default:
		w.logger.Debug(msg, logging.KeyEvent, "core_log")
	}
}
