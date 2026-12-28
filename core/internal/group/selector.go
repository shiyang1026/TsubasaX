package group

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/interrupt"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	defaultSelectorPrewarmTimeout = 5 * time.Second
	defaultSelectorPrewarmURL     = "https://www.gstatic.com/generate_204"
	desktopStartupRaceConcurrency = 4
	lowMemStartupRaceConcurrency  = 2
	lowMemMBBDrainTimeout         = 5 * time.Second
	maxPrewarmUnwrapDepth         = 4
)

var (
	selectorSwitchesCommitted     atomic.Uint64
	selectorSwitchesPrewarmFailed atomic.Uint64
	selectorSwitchesForced        atomic.Uint64
)

func SelectorSwitchMetrics() (committed, prewarmFailed, forced uint64) {
	return selectorSwitchesCommitted.Load(), selectorSwitchesPrewarmFailed.Load(), selectorSwitchesForced.Load()
}

func RegisterSelector(registry *outbound.Registry) {
	outbound.Register[option.SelectorOutboundOptions](registry, C.TypeSelector, NewSelector)
}

var (
	_ adapter.OutboundGroup = (*Selector)(nil)
	_ adapter.Referrer      = (*Selector)(nil)
	_ Selectable            = (*Selector)(nil)
	_ PrewarmSelectable     = (*Selector)(nil)
)

type Selector struct {
	outbound.Adapter
	ctx                          context.Context
	outbound                     adapter.OutboundManager
	logger                       logger.ContextLogger
	slogLogger                   *slog.Logger
	tags                         []string
	defaultTag                   string
	outbounds                    map[string]adapter.Outbound
	selected                     common.TypedValue[adapter.Outbound]
	history                      *urltest.HistoryStorage
	interruptGroup               atomic.Pointer[interrupt.Group]
	interruptExternalConnections bool
	lowMemDrainTimeout           time.Duration

	selectMu       sync.Mutex
	manualSelected atomic.Bool
	lifecycleCtx   context.Context
	raceCancel     context.CancelFunc
	raceWG         sync.WaitGroup
}

func NewSelector(ctx context.Context, _ adapter.Router, boxLogger log.ContextLogger, tag string, options option.SelectorOutboundOptions) (adapter.Outbound, error) {
	if err := validateGroupTags(options.Outbounds); err != nil {
		return nil, err
	}
	sel := &Selector{
		Adapter:                      outbound.NewAdapter(C.TypeSelector, tag, nil, options.Outbounds),
		ctx:                          ctx,
		outbound:                     service.FromContext[adapter.OutboundManager](ctx),
		logger:                       boxLogger,
		slogLogger:                   slog.Default().With(logging.KeyComponent, "group/selector", "group", tag),
		tags:                         slices.Clone(options.Outbounds),
		defaultTag:                   options.Default,
		outbounds:                    make(map[string]adapter.Outbound, len(options.Outbounds)),
		history:                      service.PtrFromContext[urltest.HistoryStorage](ctx),
		interruptExternalConnections: options.InterruptExistConnections,
		lowMemDrainTimeout:           lowMemMBBDrainTimeout,
	}
	sel.interruptGroup.Store(interrupt.NewGroup())
	return sel, nil
}

func (s *Selector) Network() []string {
	selected := s.selected.Load()
	if selected == nil {
		return []string{N.NetworkTCP, N.NetworkUDP}
	}
	return selected.Network()
}

func (s *Selector) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateStart:
		for i, tag := range s.tags {
			detour, loaded := s.outbound.Outbound(tag)
			if !loaded {
				return E.New("outbound ", i, " not found: ", tag)
			}
			s.outbounds[tag] = detour
		}

		if s.Tag() != "" {
			cacheFile := service.FromContext[adapter.CacheFile](s.ctx)
			if cacheFile != nil {
				selected := cacheFile.LoadSelected(s.Tag())
				if selected != "" {
					if detour, loaded := s.outbounds[selected]; loaded {
						s.selected.Store(detour)
						s.manualSelected.Store(true)
						return nil
					}
				}
			}
		}

		if s.defaultTag != "" {
			detour, loaded := s.outbounds[s.defaultTag]
			if !loaded {
				return E.New("default outbound not found: ", s.defaultTag)
			}
			s.selected.Store(detour)
			s.manualSelected.Store(true)
			return nil
		}

		s.selected.Store(s.outbounds[s.tags[0]])
		return nil
	case adapter.StartStateStarted:
		lifecycleCtx, cancel := context.WithCancel(scope.Context())
		s.selectMu.Lock()
		s.lifecycleCtx = lifecycleCtx
		s.raceCancel = cancel
		s.selectMu.Unlock()
		scope.Add(func() error {
			cancel()
			s.raceWG.Wait()
			return nil
		})
		if !s.manualSelected.Load() && len(s.startupRaceCandidates()) >= 2 {
			s.raceWG.Go(func() {
				ctx, timeoutCancel := context.WithTimeout(lifecycleCtx, defaultSelectorPrewarmTimeout)
				defer timeoutCancel()
				_, _ = s.RaceStartup(ctx)
			})
		}
		return nil
	default:
		return nil
	}
}

func (s *Selector) All() []string {
	return slices.Clone(s.tags)
}

func (s *Selector) Selected(_ string) adapter.Outbound {
	return s.selected.Load()
}

func (s *Selector) AttachConnection(closer io.Closer) func() {
	return s.interruptGroup.Load().Add(closer, true)
}

func (s *Selector) References() ([]string, []string) {
	selected := s.selected.Load()
	if selected == nil {
		return s.tags[:1], nil
	}
	return []string{selected.Tag()}, nil
}

func (s *Selector) SelectOutbound(tag string) bool {
	res, err := s.SelectOutboundWithPrewarm(context.Background(), tag, false, true)
	return err == nil && res.Switched
}

func (s *Selector) SelectOutboundWithPrewarm(ctx context.Context, tag string, prewarm bool, force bool) (SwitchResult, error) {
	trimmedTag := strings.TrimSpace(tag)
	target, loaded := s.outbounds[trimmedTag]
	if !loaded {
		return SwitchResult{}, fmt.Errorf("outbound %q not found in group %q", tag, s.Tag())
	}

	var prevTag string
	s.selectMu.Lock()
	if prev := s.selected.Load(); prev != nil {
		prevTag = prev.Tag()
	}
	if prevTag == trimmedTag {
		s.manualSelected.Store(true)
		s.selectMu.Unlock()
		return SwitchResult{
			Group:    s.Tag(),
			Previous: prevTag,
			Target:   trimmedTag,
			Switched: true,
		}, nil
	}
	s.selectMu.Unlock()

	result := SwitchResult{
		Group:    s.Tag(),
		Previous: prevTag,
		Target:   trimmedTag,
	}

	startedAt := time.Now()
	var prewarmErr error
	if prewarm {
		s.slogLogger.Info("starting make-before-break prewarm",
			logging.KeyEvent, "selector_switch_prewarm_started",
			"previous", prevTag,
			"target", trimmedTag,
			"force", force,
		)
		prewarmCtx := ctx
		var cancel context.CancelFunc
		if _, hasDeadline := prewarmCtx.Deadline(); !hasDeadline {
			prewarmCtx, cancel = context.WithTimeout(prewarmCtx, defaultSelectorPrewarmTimeout)
		}
		prewarmErr = prewarmOutbound(prewarmCtx, target, 0)
		if cancel != nil {
			cancel()
		}
		result.DurationMS = time.Since(startedAt).Milliseconds()
		if prewarmErr != nil {
			redactedReason := logging.RedactURI(prewarmErr.Error())
			s.slogLogger.Warn("selector prewarm failed",
				logging.KeyEvent, "selector_switch_prewarm_failed",
				"previous", prevTag,
				"target", trimmedTag,
				"force", force,
				"duration_ms", result.DurationMS,
				logging.KeyErr, redactedReason,
			)
			result.Reason = redactedReason
			if !force {
				selectorSwitchesPrewarmFailed.Add(1)
				return result, nil
			}
			result.Forced = true
		} else {
			result.Prewarmed = true
		}
	}

	s.selectMu.Lock()
	s.manualSelected.Store(true)
	prev := s.selected.Swap(target)
	changed := prev != target
	if prev != nil {
		prevTag = prev.Tag()
		result.Previous = prevTag
	}
	var drainGroup *interrupt.Group
	if changed {
		s.persistSelected(trimmedTag)
		if !s.interruptExternalConnections && isLowMemory() && prev != nil {
			drainGroup = s.interruptGroup.Swap(interrupt.NewGroup())
		}
	}
	s.selectMu.Unlock()

	if changed {
		setKeepIdleRecursive(target, true, 0)
		// Preserve in-flight connections for Make-Before-Break drain unless explicit interruption is enabled.
		if s.interruptExternalConnections {
			s.interruptGroup.Load().Interrupt(true)
			if prev != nil && !s.isOutboundStillActive(prev) {
				closeIdleRecursive(prev, 0)
			}
		} else if prev != nil {
			if isLowMemory() {
				if !s.isOutboundStillActive(prev) {
					setKeepIdleRecursive(prev, false, 0)
				}
				if drainGroup != nil {
					//nolint:contextcheck // drain timer is bound to selector lifecycleCtx, not the switch request ctx
					s.scheduleLowMemDrain(drainGroup, prev)
				}
			}
		}
		if s.history != nil {
			s.history.NotifyUpdated()
		}
	}

	result.Switched = true
	if result.DurationMS == 0 {
		result.DurationMS = time.Since(startedAt).Milliseconds()
	}
	if result.Forced {
		selectorSwitchesForced.Add(1)
	}
	selectorSwitchesCommitted.Add(1)
	s.slogLogger.Info("selector switched outbound",
		logging.KeyEvent, "selector_switch_committed",
		"previous", prevTag,
		"target", trimmedTag,
		"prewarmed", result.Prewarmed,
		"forced", result.Forced,
		"duration_ms", result.DurationMS,
	)
	return result, nil
}

func (s *Selector) RaceStartup(ctx context.Context) (string, error) {
	candidates := s.startupRaceCandidates()
	if len(candidates) == 0 {
		if sel := s.selected.Load(); sel != nil {
			return sel.Tag(), nil
		}
		return "", errors.New("no startup race candidates available")
	}

	raceCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	concurrency := desktopStartupRaceConcurrency
	if isLowMemory() {
		concurrency = lowMemStartupRaceConcurrency
	}
	concurrency = min(concurrency, len(candidates))

	startedAt := time.Now()
	jobs := make(chan adapter.Outbound, len(candidates))
	for _, c := range candidates {
		jobs <- c
	}
	close(jobs)

	var (
		winnerOnce sync.Once
		winner     adapter.Outbound
		wg         sync.WaitGroup
	)
	for range concurrency {
		wg.Go(func() {
			for cand := range jobs {
				if raceCtx.Err() != nil {
					return
				}
				if err := prewarmOutbound(raceCtx, cand, 0); err == nil {
					winnerOnce.Do(func() {
						winner = cand
						// Apply winner immediately without waiting for slower probes to wind down.
						var applied bool
						s.selectMu.Lock()
						if !s.manualSelected.Load() {
							s.selected.Store(winner)
							s.persistSelected(winner.Tag())
							applied = true
						}
						s.selectMu.Unlock()
						if applied && s.history != nil {
							s.history.NotifyUpdated()
						}
						cancel()
					})
					return
				}
			}
		})
	}
	wg.Wait()

	if winner == nil {
		return "", errors.New("startup race found no reachable outbound")
	}

	// Reclaim idle connections opened by non-winning candidates during startup racing.
	for _, cand := range candidates {
		if cand == winner {
			continue
		}
		if keeper, ok := cand.(adapter.IdleConnectionKeeper); ok {
			keeper.CloseIdleConnections()
		}
	}

	s.slogLogger.Info("selector startup race completed",
		logging.KeyEvent, "selector_startup_race_completed",
		"winner", winner.Tag(),
		"candidates", len(candidates),
		"concurrency", concurrency,
		"duration_ms", time.Since(startedAt).Milliseconds(),
	)
	return winner.Tag(), nil
}

func (s *Selector) startupRaceCandidates() []adapter.Outbound {
	out := make([]adapter.Outbound, 0, len(s.tags))
	for _, tag := range s.tags {
		ob, loaded := s.outbounds[tag]
		if !loaded || ob == nil {
			continue
		}
		if ob.Type() == C.TypeDirect || ob.Type() == C.TypeBlock {
			continue
		}
		out = append(out, ob)
	}
	return out
}

func (s *Selector) persistSelected(tag string) {
	if s.Tag() == "" {
		return
	}
	cacheFile := service.FromContext[adapter.CacheFile](s.ctx)
	if cacheFile == nil {
		return
	}
	if err := cacheFile.StoreSelected(s.Tag(), tag); err != nil && s.logger != nil {
		s.logger.Error("store selected: ", err)
	}
}

func (s *Selector) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	conn, err := s.selected.Load().DialContext(ctx, network, destination)
	if err != nil {
		return nil, err
	}
	return s.interruptGroup.Load().NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
}

func (s *Selector) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	conn, err := s.selected.Load().ListenPacket(ctx, destination)
	if err != nil {
		return nil, err
	}
	return s.interruptGroup.Load().NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
}

func (s *Selector) isOutboundStillActive(ob adapter.Outbound) bool {
	if ob == nil {
		return false
	}
	if s.selected.Load() == ob {
		return true
	}
	return isTagReferencedByAnySelector(s.outbound, ob.Tag())
}

func (s *Selector) scheduleLowMemDrain(oldGroup *interrupt.Group, prev adapter.Outbound) {
	timeout := s.lowMemDrainTimeout
	if timeout <= 0 {
		timeout = lowMemMBBDrainTimeout
	}
	s.selectMu.Lock()
	ctx := s.lifecycleCtx
	s.selectMu.Unlock()
	if ctx == nil {
		ctx = s.ctx
	}
	s.raceWG.Go(func() {
		timer := time.NewTimer(timeout)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			oldGroup.Interrupt(true)
			closeIdleRecursive(prev, 0)
		case <-timer.C:
			oldGroup.Interrupt(true)
			if !s.isOutboundStillActive(prev) {
				closeIdleRecursive(prev, 0)
			}
		}
	})
}

func setKeepIdleRecursive(ob adapter.Outbound, keep bool, depth int) {
	if ob == nil || depth > maxPrewarmUnwrapDepth {
		return
	}
	if keeper, ok := ob.(adapter.IdleConnectionKeeper); ok {
		keeper.SetKeepIdleConnections(keep)
	}
	if grp, ok := ob.(adapter.OutboundGroup); ok {
		if sel := grp.Selected(N.NetworkTCP); sel != nil && sel != ob {
			setKeepIdleRecursive(sel, keep, depth+1)
		}
		if selUDP := grp.Selected(N.NetworkUDP); selUDP != nil && selUDP != ob {
			setKeepIdleRecursive(selUDP, keep, depth+1)
		}
	}
}

func closeIdleRecursive(ob adapter.Outbound, depth int) {
	if ob == nil || depth > maxPrewarmUnwrapDepth {
		return
	}
	if keeper, ok := ob.(adapter.IdleConnectionKeeper); ok {
		keeper.CloseIdleConnections()
	}
	if grp, ok := ob.(adapter.OutboundGroup); ok {
		if sel := grp.Selected(N.NetworkTCP); sel != nil && sel != ob {
			closeIdleRecursive(sel, depth+1)
		}
		if selUDP := grp.Selected(N.NetworkUDP); selUDP != nil && selUDP != ob {
			closeIdleRecursive(selUDP, depth+1)
		}
	}
}

func prewarmOutbound(ctx context.Context, target adapter.Outbound, depth int) error {
	if target == nil {
		return errors.New("target outbound is nil")
	}
	if target.Type() == C.TypeDirect || target.Type() == C.TypeBlock {
		return nil
	}
	if pw, ok := target.(Prewarmer); ok {
		return pw.Prewarm(ctx)
	}
	if depth < maxPrewarmUnwrapDepth {
		if grp, ok := target.(adapter.OutboundGroup); ok {
			if sel := grp.Selected(N.NetworkTCP); sel != nil && sel != target {
				return prewarmOutbound(ctx, sel, depth+1)
			}
		}
	}
	_, err := urltest.URLTest(ctx, defaultSelectorPrewarmURL, target)
	return err
}
