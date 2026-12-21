package group

import (
	"context"
	"errors"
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
	"github.com/sagernet/sing/common/x/list"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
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
	result := sgroup.URLTestOutbounds(ctx, p.outbound, p.history, p.logger, p.outbounds, p.link, p.interval, force)
	if p.onChecked != nil && p.onChecked() {
		p.history.NotifyUpdated()
	}
	return result, nil
}
