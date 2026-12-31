package group

import (
	"context"
	"errors"
	"maps"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/interrupt"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/common"
	"github.com/sagernet/sing/common/batch"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/common/x/list"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
)

func IsLowMemory() bool {
	return isLowMemory()
}

func isLowMemory() bool {
	switch lowMemTestOverride.Load() {
	case 1:
		return true
	case -1:
		return false
	default:
		return lowMemoryBuild || C.IsIos
	}
}

const (
	defaultProbeConcurrency       = 10
	lowMemProbeConcurrency        = 1
	lowMemGlobalProbeLimit        = 1
	lowMemInterfaceThrottleWindow = 3 * time.Second
	defaultRecoveryInitialBackoff = 15 * time.Second
)

var (
	lowMemTestOverride   atomic.Int32
	lowMemGlobalProbeSem = make(chan struct{}, lowMemGlobalProbeLimit)
)

type postStartReclaimKey struct{}

func WithPostStartReclaim(ctx context.Context, fn func()) context.Context {
	if ctx == nil || fn == nil {
		return ctx
	}
	return context.WithValue(ctx, postStartReclaimKey{}, fn)
}

func runPostStartReclaim(ctx context.Context) {
	if ctx == nil {
		return
	}
	if fn, ok := ctx.Value(postStartReclaimKey{}).(func()); ok && fn != nil {
		fn()
	}
}

func acquireGlobalProbeSlot(ctx context.Context, stopCh <-chan struct{}) bool {
	select {
	case lowMemGlobalProbeSem <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	case <-stopCh:
		return false
	}
}

func releaseGlobalProbeSlot() {
	<-lowMemGlobalProbeSem
}

func isInternalFallbackGroupMembers(tag string, members []adapter.Outbound) bool {
	if tag == "" || len(members) != 2 || members[0] == nil || members[1] == nil {
		return false
	}
	return members[0].Tag() == tag+"::tsubasa" && members[1].Tag() == tag+"::anytls"
}

func isGroupReferencedFromActiveSelectors(mgr adapter.OutboundManager, targetTag string) bool {
	if mgr == nil || targetTag == "" {
		return true
	}
	outbounds := mgr.Outbounds()
	if len(outbounds) == 0 {
		return true
	}
	var roots []adapter.Outbound
	for _, ob := range outbounds {
		if ob != nil && ob.Type() == C.TypeSelector {
			roots = append(roots, ob)
		}
	}
	if len(roots) == 0 {
		return true
	}
	if def := mgr.Default(); def != nil {
		roots = append(roots, def)
	}
	return isTagReachableFromRoots(mgr, roots, targetTag)
}

func isTagReferencedByAnySelector(mgr adapter.OutboundManager, targetTag string) bool {
	if mgr == nil || targetTag == "" {
		return false
	}
	outbounds := mgr.Outbounds()
	if len(outbounds) == 0 {
		return false
	}
	var roots []adapter.Outbound
	for _, ob := range outbounds {
		if ob != nil && ob.Type() == C.TypeSelector {
			roots = append(roots, ob)
		}
	}
	if len(roots) == 0 {
		return false
	}
	return isTagReachableFromRoots(mgr, roots, targetTag)
}

func isTagReachableFromRoots(mgr adapter.OutboundManager, roots []adapter.Outbound, targetTag string) bool {
	visited := make(map[string]struct{}, len(roots)*2)
	queue := make([]adapter.Outbound, 0, len(roots)*2)
	for _, root := range roots {
		if root == nil {
			continue
		}
		if _, seen := visited[root.Tag()]; seen {
			continue
		}
		visited[root.Tag()] = struct{}{}
		queue = append(queue, root)
	}

	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		if cur.Tag() == targetTag {
			return true
		}
		if grp, isGrp := cur.(adapter.OutboundGroup); isGrp {
			for _, netName := range []string{N.NetworkTCP, N.NetworkUDP} {
				next := grp.Selected(netName)
				if next == nil {
					continue
				}
				if _, seen := visited[next.Tag()]; !seen {
					visited[next.Tag()] = struct{}{}
					queue = append(queue, next)
				}
			}
			continue
		}
		if ref, isRef := cur.(adapter.Referrer); isRef {
			refTags, _ := ref.References()
			for _, refTag := range refTags {
				if _, seen := visited[refTag]; seen {
					continue
				}
				if next, ok := mgr.Outbound(refTag); ok && next != nil {
					visited[refTag] = struct{}{}
					queue = append(queue, next)
				}
			}
		}
	}
	return false
}

type probeScheduler struct {
	ctx              context.Context
	outbound         adapter.OutboundManager
	pause            pause.Manager
	pauseCallback    *list.Element[pause.Callback]
	logger           log.Logger
	groupTag         string
	internalFallback bool
	outbounds        []adapter.Outbound
	link             string
	interval         time.Duration
	idleTimeout      time.Duration
	history          *urltest.HistoryStorage
	interruptGroup   *interrupt.Group
	interruptExt     bool
	onChecked        func() bool
	isSelected       func(tag string) bool
	recoveryInitial  time.Duration
	recoveryTargets  func() []adapter.Outbound

	checking           atomic.Bool
	started            atomic.Bool
	closed             atomic.Bool
	lastActive         common.TypedValue[time.Time]
	lastInterfaceProbe atomic.Int64
	access             sync.Mutex
	ticker             *time.Ticker
	closeCh            chan struct{}

	recoveryAccess sync.Mutex
	recoveryStop   chan struct{}
	recoveryDone   chan struct{}
	recoveryActive bool
	recoveryGen    uint64
}

func newProbeScheduler(
	ctx context.Context,
	outboundManager adapter.OutboundManager,
	logger log.Logger,
	groupTag string,
	outbounds []adapter.Outbound,
	link string,
	interval time.Duration,
	idleTimeout time.Duration,
	interruptExt bool,
	onChecked func() bool,
	isSelected func(tag string) bool,
) (*probeScheduler, error) {
	if interval == 0 {
		interval = C.DefaultURLTestInterval
	}
	if idleTimeout == 0 {
		idleTimeout = C.DefaultURLTestIdleTimeout
	}
	if interval > idleTimeout {
		return nil, errors.New("interval must be less or equal than idle_timeout")
	}
	history := service.PtrFromContext[urltest.HistoryStorage](ctx)
	if history == nil {
		return nil, errors.New("missing URL test history storage")
	}
	return &probeScheduler{
		ctx:              ctx,
		outbound:         outboundManager,
		pause:            service.FromContext[pause.Manager](ctx),
		logger:           logger,
		groupTag:         groupTag,
		internalFallback: isInternalFallbackGroupMembers(groupTag, outbounds),
		outbounds:        outbounds,
		link:             link,
		interval:         interval,
		idleTimeout:      idleTimeout,
		history:          history,
		interruptGroup:   interrupt.NewGroup(),
		interruptExt:     interruptExt,
		onChecked:        onChecked,
		isSelected:       isSelected,
		closeCh:          make(chan struct{}),
	}, nil
}

func (p *probeScheduler) PostStart() {
	p.access.Lock()
	defer p.access.Unlock()
	p.started.Store(true)
	p.lastActive.Store(time.Now())
	if isLowMemory() {
		// Suppress startup probe storms on internal ::tsubasa/::anytls wrappers and unreferenced
		// groups in low-memory mode; they probe lazily when traffic touches them or on explicit URLTest.
		if p.internalFallback || !isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag) {
			return
		}
		go func() {
			runPostStartReclaim(p.ctx)
			p.CheckOutbounds(p.ctx, false)
		}()
		return
	}
	go p.CheckOutbounds(p.ctx, false)
}

func (p *probeScheduler) scheduleInterfaceProbe(ctx context.Context, checkAccess *sync.Mutex) {
	if p.pause != nil && (p.pause.IsDevicePaused() || p.pause.IsNetworkPaused()) {
		return
	}
	if isLowMemory() {
		if p.internalFallback || !isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag) {
			return
		}
		nowNs := time.Now().UnixNano()
		prevNs := p.lastInterfaceProbe.Load()
		if prevNs > 0 && time.Duration(nowNs-prevNs) < lowMemInterfaceThrottleWindow {
			return
		}
		if !p.lastInterfaceProbe.CompareAndSwap(prevNs, nowNs) {
			return
		}
	}
	go func() {
		checkAccess.Lock()
		defer checkAccess.Unlock()
		if ctx.Err() != nil {
			return
		}
		p.CheckOutbounds(ctx, true)
	}()
}

func (p *probeScheduler) shouldKeepIdle(tag string) bool {
	if p.isSelected == nil || !p.isSelected(tag) {
		return false
	}
	if isLowMemory() && p.groupTag != "" {
		return isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag)
	}
	return true
}

func (p *probeScheduler) configureRecovery(initialBackoff time.Duration, targets func() []adapter.Outbound) {
	p.recoveryAccess.Lock()
	p.recoveryInitial = initialBackoff
	p.recoveryTargets = targets
	p.recoveryAccess.Unlock()
}

func (p *probeScheduler) initialRecoveryBackoff() time.Duration {
	initial := p.recoveryInitial
	if initial <= 0 {
		initial = defaultRecoveryInitialBackoff
	}
	if p.interval > 0 && initial > p.interval {
		return p.interval
	}
	return initial
}

func (p *probeScheduler) maxRecoveryBackoff() time.Duration {
	if p.interval > 0 {
		return p.interval
	}
	return C.DefaultURLTestInterval
}

func (p *probeScheduler) StartRecoveryProbe() {
	if !p.started.Load() || p.closed.Load() {
		return
	}
	p.recoveryAccess.Lock()
	targetsFn := p.recoveryTargets
	if p.closed.Load() || p.recoveryActive || targetsFn == nil {
		p.recoveryAccess.Unlock()
		return
	}
	if len(targetsFn()) == 0 {
		p.recoveryAccess.Unlock()
		return
	}
	if isLowMemory() && !isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag) {
		p.recoveryAccess.Unlock()
		return
	}
	stopCh := make(chan struct{})
	done := make(chan struct{})
	p.recoveryGen++
	gen := p.recoveryGen
	p.recoveryStop = stopCh
	p.recoveryDone = done
	p.recoveryActive = true
	p.recoveryAccess.Unlock()

	p.logger.Debug("fallback group ", p.groupTag, " started fast recovery probe (initial=", p.initialRecoveryBackoff(), ", cap=", p.maxRecoveryBackoff(), ")")
	go p.recoveryLoop(gen, stopCh, done, targetsFn)
}

func (p *probeScheduler) StopRecoveryProbe() {
	p.recoveryAccess.Lock()
	stopCh := p.recoveryStop
	p.recoveryStop = nil
	p.recoveryDone = nil
	p.recoveryActive = false
	p.recoveryAccess.Unlock()

	if stopCh != nil {
		close(stopCh)
	}
}

func (p *probeScheduler) Touch() {
	if !p.started.Load() {
		return
	}
	var startRecovery bool
	p.access.Lock()
	if p.closed.Load() {
		p.access.Unlock()
		return
	}
	p.lastActive.Store(time.Now())
	if p.ticker == nil {
		ticker := time.NewTicker(p.interval)
		p.ticker = ticker
		if p.pause != nil {
			p.pauseCallback = pause.RegisterTicker(p.pause, ticker, p.interval, nil)
		}
		go p.loopCheck(ticker, p.closeCh)
	}
	startRecovery = true
	p.access.Unlock()

	if startRecovery {
		p.StartRecoveryProbe()
	}
}

func (p *probeScheduler) Close() error {
	p.access.Lock()
	if p.closed.Swap(true) {
		p.access.Unlock()
		return nil
	}
	if p.ticker != nil {
		p.ticker.Stop()
		p.ticker = nil
		if p.pause != nil && p.pauseCallback != nil {
			p.pause.UnregisterCallback(p.pauseCallback)
			p.pauseCallback = nil
		}
	}
	close(p.closeCh)
	p.access.Unlock()

	p.recoveryAccess.Lock()
	stopCh := p.recoveryStop
	done := p.recoveryDone
	p.recoveryStop = nil
	p.recoveryDone = nil
	p.recoveryActive = false
	p.recoveryAccess.Unlock()

	if stopCh != nil {
		close(stopCh)
	}
	if done != nil {
		<-done
	}
	return nil
}

type recoveryWaitResult int

const (
	recoveryWaitElapsed recoveryWaitResult = iota
	recoveryWaitPaused
	recoveryWaitStopped
)

func (p *probeScheduler) waitForRecoveryDelay(delay time.Duration, stopCh, pauseCh <-chan struct{}) recoveryWaitResult {
	timer := time.NewTimer(delay)
	defer timer.Stop()
	for {
		select {
		case <-p.ctx.Done():
			return recoveryWaitStopped
		case <-stopCh:
			return recoveryWaitStopped
		case <-p.closeCh:
			return recoveryWaitStopped
		case <-pauseCh:
			if p.pause != nil && p.pause.IsPaused() {
				return recoveryWaitPaused
			}
		case <-timer.C:
			return recoveryWaitElapsed
		}
	}
}

func (p *probeScheduler) recoveryLoop(gen uint64, stopCh <-chan struct{}, done chan struct{}, targetsFn func() []adapter.Outbound) {
	defer func() {
		p.recoveryAccess.Lock()
		if p.recoveryGen == gen {
			p.recoveryStop = nil
			p.recoveryDone = nil
			p.recoveryActive = false
		}
		p.recoveryAccess.Unlock()
		close(done)
	}()

	pauseCh := make(chan struct{}, 1)
	if p.pause != nil {
		// Non-blocking notify avoids acquiring scheduler locks inside pause.Manager callbacks.
		cbElem := p.pause.RegisterCallback(func(int) {
			select {
			case pauseCh <- struct{}{}:
			default:
			}
		})
		defer p.pause.UnregisterCallback(cbElem)
	}

	backoff := p.initialRecoveryBackoff()
	maxBackoff := p.maxRecoveryBackoff()

	for {
		if p.ctx.Err() != nil {
			return
		}
		select {
		case <-stopCh:
			return
		case <-p.closeCh:
			return
		default:
		}
		if len(targetsFn()) == 0 {
			return
		}
		if last := p.lastActive.Load(); !last.IsZero() && time.Since(last) > p.idleTimeout {
			return
		}
		if isLowMemory() && !isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag) {
			return
		}
		if p.pause != nil && p.pause.IsPaused() {
			select {
			case <-p.ctx.Done():
				return
			case <-stopCh:
				return
			case <-p.closeCh:
				return
			case <-pauseCh:
				continue
			}
		}

		switch p.waitForRecoveryDelay(backoff, stopCh, pauseCh) {
		case recoveryWaitStopped:
			return
		case recoveryWaitPaused:
			continue
		case recoveryWaitElapsed:
		}

		if p.ctx.Err() != nil || (p.pause != nil && p.pause.IsPaused()) {
			continue
		}
		select {
		case <-stopCh:
			return
		case <-p.closeCh:
			return
		default:
		}
		if last := p.lastActive.Load(); !last.IsZero() && time.Since(last) > p.idleTimeout {
			return
		}
		if isLowMemory() && !isGroupReferencedFromActiveSelectors(p.outbound, p.groupTag) {
			return
		}
		targets := targetsFn()
		if len(targets) == 0 {
			return
		}

		ran, recovered := p.probeRecoveryTargets(p.ctx, stopCh, targets)
		if recovered || len(targetsFn()) == 0 {
			return
		}
		if ran && backoff < maxBackoff {
			backoff = min(backoff*2, maxBackoff)
		}
	}
}

func (p *probeScheduler) probeRecoveryTargets(ctx context.Context, stopCh <-chan struct{}, targets []adapter.Outbound) (ran bool, recovered bool) {
	if p.checking.Swap(true) {
		return false, false
	}
	defer p.checking.Store(false)

	var (
		result map[string]uint16
		probed []adapter.Outbound
	)
	if isLowMemory() {
		result, probed = p.urlTestTargets(ctx, stopCh, targets, lowMemProbeConcurrency, true, true, false)
	} else {
		result, probed = p.urlTestTargets(ctx, stopCh, targets, defaultProbeConcurrency, true, false, false)
	}
	changed := p.onChecked != nil && p.onChecked()
	if changed || len(result) > 0 {
		p.history.NotifyUpdated()
	}
	if isLowMemory() && len(probed) > 0 {
		p.reclaimUnselectedIdle(probed)
	}
	return true, changed
}

func (p *probeScheduler) loopCheck(ticker *time.Ticker, closeCh <-chan struct{}) {
	if time.Since(p.lastActive.Load()) > p.interval {
		p.lastActive.Store(time.Now())
		p.CheckOutbounds(p.ctx, false)
	}
	for {
		select {
		case <-closeCh:
			return
		case <-ticker.C:
		}
		if time.Since(p.lastActive.Load()) > p.idleTimeout {
			p.access.Lock()
			if p.ticker == ticker {
				p.ticker.Stop()
				p.ticker = nil
				if p.pause != nil && p.pauseCallback != nil {
					p.pause.UnregisterCallback(p.pauseCallback)
					p.pauseCallback = nil
				}
			}
			p.access.Unlock()
			return
		}
		p.CheckOutbounds(p.ctx, false)
	}
}

func (p *probeScheduler) CheckOutbounds(ctx context.Context, force bool) {
	_, _ = p.urlTest(ctx, force)
}

func (p *probeScheduler) URLTest(ctx context.Context) (map[string]uint16, error) {
	return p.urlTest(ctx, true)
}

func (p *probeScheduler) urlTest(ctx context.Context, force bool) (map[string]uint16, error) {
	if p.checking.Swap(true) {
		return make(map[string]uint16), nil
	}
	defer p.checking.Store(false)

	var (
		result map[string]uint16
		probed []adapter.Outbound
	)
	if isLowMemory() {
		result, probed = p.urlTestBounded(ctx, lowMemProbeConcurrency, force, true)
	} else {
		result, probed = p.urlTestBounded(ctx, defaultProbeConcurrency, force, false)
	}
	if p.onChecked != nil && p.onChecked() {
		p.history.NotifyUpdated()
	}
	if isLowMemory() && len(probed) > 0 {
		// Reclaim newly deselected members (e.g. nodes removed from a pool or superseded after selection update).
		p.reclaimUnselectedIdle(probed)
	}
	return result, nil
}

func (p *probeScheduler) reclaimUnselectedIdle(targets []adapter.Outbound) {
	for _, target := range targets {
		keeper, isKeeper := target.(adapter.IdleConnectionKeeper)
		if !isKeeper {
			continue
		}
		if !p.shouldKeepIdle(target.Tag()) {
			keeper.CloseIdleConnections()
		}
	}
}

type probeOutcome struct {
	delay uint16
	err   error
}

// urlTestBounded caps concurrent probes and reclaims idle probe sessions on
// unselected outbounds so multi-node subscriptions never spike memory simultaneously.
func (p *probeScheduler) urlTestBounded(ctx context.Context, concurrency int, force bool, closeIdleAfterProbe bool) (map[string]uint16, []adapter.Outbound) {
	return p.urlTestTargets(ctx, nil, p.outbounds, concurrency, force, closeIdleAfterProbe, true)
}

func (p *probeScheduler) urlTestTargets(ctx context.Context, stopCh <-chan struct{}, targets []adapter.Outbound, concurrency int, force bool, closeIdleAfterProbe bool, notifyAlways bool) (map[string]uint16, []adapter.Outbound) {
	if concurrency <= 0 {
		concurrency = defaultProbeConcurrency
	}
	b, _ := batch.New(ctx, batch.WithConcurrencyNum[any](concurrency))
	var (
		mu      sync.Mutex
		checked = make(map[string]bool)
		groups  []adapter.OutboundGroup
		probed  []adapter.Outbound
		result  = make(map[string]uint16)
		stored  = make(map[string]*adapter.URLTestHistory)
		deleted []string
	)

	var enqueue func(list []adapter.Outbound)
	enqueue = func(list []adapter.Outbound) {
		for _, detour := range list {
			if detour == nil {
				continue
			}
			tag := detour.Tag()
			if checked[tag] {
				continue
			}
			if nested, isGroup := detour.(adapter.OutboundGroup); isGroup {
				checked[tag] = true
				groups = append(groups, nested)
				if urlTestGroup, isURLTest := detour.(adapter.URLTestGroup); isURLTest {
					b.Go(tag, func() (any, error) {
						nestedResult, _ := urlTestGroup.URLTest(ctx)
						mu.Lock()
						maps.Copy(result, nestedResult)
						mu.Unlock()
						return nil, nil
					})
					continue
				}
				members := make([]adapter.Outbound, 0, len(nested.All()))
				for _, memberTag := range nested.All() {
					if member, ok := p.outbound.Outbound(memberTag); ok {
						members = append(members, member)
					}
				}
				enqueue(members)
				continue
			}

			history := p.history.LoadURLTestHistory(tag)
			if !force && history != nil && time.Since(history.Time) < p.interval {
				continue
			}
			checked[tag] = true
			target := detour
			probed = append(probed, target)
			b.Go(tag, func() (any, error) {
				if isLowMemory() {
					if !acquireGlobalProbeSlot(ctx, stopCh) {
						return nil, nil
					}
					defer releaseGlobalProbeSlot()
				}
				testCtx, cancel := context.WithTimeout(ctx, C.TCPTimeout)
				defer cancel()
				resCh := make(chan probeOutcome, 1)
				go func() {
					defer func() {
						if closeIdleAfterProbe {
							if keeper, isKeeper := target.(adapter.IdleConnectionKeeper); isKeeper {
								if !p.shouldKeepIdle(tag) {
									keeper.CloseIdleConnections()
								}
							}
						}
					}()
					delay, testErr := UnifiedURLTest(testCtx, p.link, target)
					resCh <- probeOutcome{delay: delay, err: testErr}
				}()
				var outcome probeOutcome
				select {
				case outcome = <-resCh:
				case <-stopCh:
					return nil, nil
				case <-testCtx.Done():
					outcome.err = testCtx.Err()
				}
				if outcome.err != nil {
					if ctx.Err() != nil {
						return nil, nil
					}
					p.logger.Debug("outbound ", tag, " unavailable: ", outcome.err)
					mu.Lock()
					deleted = append(deleted, tag)
					mu.Unlock()
					return nil, nil
				}
				p.logger.Debug("outbound ", tag, " available: ", outcome.delay, "ms")
				mu.Lock()
				stored[tag] = &adapter.URLTestHistory{
					Time:  time.Now(),
					Delay: outcome.delay,
				}
				result[tag] = outcome.delay
				mu.Unlock()
				return nil, nil
			})
		}
	}

	enqueue(targets)
	_ = b.Wait()
	p.history.UpdateURLTestHistory(stored, deleted)
	for _, grp := range groups {
		if grpHistory := p.history.LoadURLTestHistory(sgroup.RealTag(grp, N.NetworkTCP)); grpHistory != nil {
			result[grp.Tag()] = grpHistory.Delay
		}
	}
	if notifyAlways {
		p.history.NotifyUpdated()
	}
	return result, probed
}
