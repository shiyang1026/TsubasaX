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

func isLowMemory() bool {
	return lowMemoryBuild || C.IsIos
}

const (
	defaultProbeConcurrency = 10
	lowMemProbeConcurrency  = 2
)

type probeScheduler struct {
	ctx            context.Context
	outbound       adapter.OutboundManager
	pause          pause.Manager
	pauseCallback  *list.Element[pause.Callback]
	logger         log.Logger
	outbounds      []adapter.Outbound
	link           string
	interval       time.Duration
	idleTimeout    time.Duration
	history        *urltest.HistoryStorage
	interruptGroup *interrupt.Group
	interruptExt   bool
	onChecked      func() bool
	isSelected     func(tag string) bool

	checking   atomic.Bool
	started    atomic.Bool
	closed     atomic.Bool
	lastActive common.TypedValue[time.Time]
	access     sync.Mutex
	ticker     *time.Ticker
	closeCh    chan struct{}
}

func newProbeScheduler(
	ctx context.Context,
	outboundManager adapter.OutboundManager,
	logger log.Logger,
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
		ctx:            ctx,
		outbound:       outboundManager,
		pause:          service.FromContext[pause.Manager](ctx),
		logger:         logger,
		outbounds:      outbounds,
		link:           link,
		interval:       interval,
		idleTimeout:    idleTimeout,
		history:        history,
		interruptGroup: interrupt.NewGroup(),
		interruptExt:   interruptExt,
		onChecked:      onChecked,
		isSelected:     isSelected,
		closeCh:        make(chan struct{}),
	}, nil
}

func (p *probeScheduler) PostStart() {
	p.access.Lock()
	defer p.access.Unlock()
	p.started.Store(true)
	p.lastActive.Store(time.Now())
	go p.CheckOutbounds(p.ctx, false)
}

func (p *probeScheduler) Touch() {
	if !p.started.Load() {
		return
	}
	p.access.Lock()
	defer p.access.Unlock()
	if p.closed.Load() {
		return
	}
	if p.ticker != nil {
		p.lastActive.Store(time.Now())
		return
	}
	ticker := time.NewTicker(p.interval)
	p.ticker = ticker
	if p.pause != nil {
		p.pauseCallback = pause.RegisterTicker(p.pause, ticker, p.interval, nil)
	}
	go p.loopCheck(ticker, p.closeCh)
}

func (p *probeScheduler) Close() error {
	p.access.Lock()
	defer p.access.Unlock()
	if p.closed.Swap(true) {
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
	return nil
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
		result = sgroup.URLTestOutbounds(ctx, p.outbound, p.history, p.logger, p.outbounds, p.link, p.interval, force)
	}
	if p.onChecked != nil && p.onChecked() {
		p.history.NotifyUpdated()
	}
	if len(probed) > 0 {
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
		if p.isSelected == nil || !p.isSelected(target.Tag()) {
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

	var enqueue func(targets []adapter.Outbound)
	enqueue = func(targets []adapter.Outbound) {
		for _, detour := range targets {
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
				testCtx, cancel := context.WithTimeout(ctx, C.TCPTimeout)
				defer cancel()
				resCh := make(chan probeOutcome, 1)
				go func() {
					defer func() {
						if closeIdleAfterProbe {
							if keeper, isKeeper := target.(adapter.IdleConnectionKeeper); isKeeper {
								if p.isSelected == nil || !p.isSelected(tag) {
									keeper.CloseIdleConnections()
								}
							}
						}
					}()
					delay, testErr := urltest.URLTest(testCtx, p.link, target)
					resCh <- probeOutcome{delay: delay, err: testErr}
				}()
				var outcome probeOutcome
				select {
				case outcome = <-resCh:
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

	enqueue(p.outbounds)
	_ = b.Wait()
	p.history.UpdateURLTestHistory(stored, deleted)
	for _, grp := range groups {
		if grpHistory := p.history.LoadURLTestHistory(sgroup.RealTag(grp, N.NetworkTCP)); grpHistory != nil {
			result[grp.Tag()] = grpHistory.Delay
		}
	}
	p.history.NotifyUpdated()
	return result, probed
}
