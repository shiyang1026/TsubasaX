package group

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/interrupt"
	"github.com/sagernet/sing-box/log"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

func RegisterFallback(registry *outbound.Registry) {
	outbound.Register[FallbackOutboundOptions](registry, TypeFallback, NewFallback)
}

var (
	_ adapter.OutboundGroup           = (*Fallback)(nil)
	_ adapter.URLTestGroup            = (*Fallback)(nil)
	_ adapter.InterfaceUpdateListener = (*Fallback)(nil)
	_ adapter.Referrer                = (*Fallback)(nil)
	_ FallbackStats                   = (*Fallback)(nil)
)

type Fallback struct {
	outbound.Adapter
	ctx             context.Context
	outbound        adapter.OutboundManager
	logger          log.ContextLogger
	tags            []string
	tagPriority     map[string]int
	link            string
	interval        time.Duration
	idleTimeout     time.Duration
	fallbackTimeout time.Duration
	interruptExt    bool

	probe         atomic.Pointer[probeScheduler]
	selectedTCP   common.TypedValue[adapter.Outbound]
	selectedUDP   common.TypedValue[adapter.Outbound]
	fallbackCount atomic.Uint64
	updateAccess  sync.Mutex
	checkAccess   sync.Mutex
}

func NewFallback(ctx context.Context, _ adapter.Router, logger log.ContextLogger, tag string, options FallbackOutboundOptions) (adapter.Outbound, error) {
	if err := validateGroupTags(options.Outbounds); err != nil {
		return nil, err
	}
	if options.FallbackTimeout < 0 {
		return nil, errors.New("fallback_timeout must not be negative")
	}
	tagPriority := make(map[string]int, len(options.Outbounds))
	for i, memberTag := range options.Outbounds {
		tagPriority[memberTag] = i
	}
	return &Fallback{
		Adapter:         outbound.NewAdapter(TypeFallback, tag, []string{N.NetworkTCP, N.NetworkUDP}, options.Outbounds),
		ctx:             ctx,
		outbound:        service.FromContext[adapter.OutboundManager](ctx),
		logger:          logger,
		tags:            slices.Clone(options.Outbounds),
		tagPriority:     tagPriority,
		link:            options.URL,
		interval:        time.Duration(options.Interval),
		idleTimeout:     time.Duration(options.IdleTimeout),
		fallbackTimeout: time.Duration(options.FallbackTimeout),
		interruptExt:    options.InterruptExistConnections,
	}, nil
}

func (f *Fallback) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateStart:
		members := make([]adapter.Outbound, 0, len(f.tags))
		for i, tag := range f.tags {
			detour, loaded := f.outbound.Outbound(tag)
			if !loaded {
				return fmt.Errorf("outbound %d not found: %s", i, tag)
			}
			members = append(members, detour)
		}
		probe, err := newProbeScheduler(
			f.ctx,
			f.outbound,
			f.logger,
			members,
			f.link,
			f.interval,
			f.idleTimeout,
			f.interruptExt,
			f.performUpdateCheck,
			f.isSelectedTag,
		)
		if err != nil {
			return err
		}
		f.probe.Store(probe)
		f.performUpdateCheck()
	case adapter.StartStateStarted:
		if probe := f.probe.Load(); probe != nil {
			probe.PostStart()
			scope.Add(probe.Close)
		}
	}
	return nil
}

func (f *Fallback) All() []string {
	return slices.Clone(f.tags)
}

func (f *Fallback) FallbackCount() uint64 {
	return f.fallbackCount.Load()
}

func (f *Fallback) memberPriority(tag string) int {
	if idx, ok := f.tagPriority[tag]; ok {
		return idx
	}
	return len(f.tags)
}

func (f *Fallback) isSelectedTag(tag string) bool {
	if tcpOut := f.selectedTCP.Load(); tcpOut != nil && tcpOut.Tag() == tag {
		return true
	}
	if udpOut := f.selectedUDP.Load(); udpOut != nil && udpOut.Tag() == tag {
		return true
	}
	return false
}

func (f *Fallback) Selected(network string) adapter.Outbound {
	probe := f.probe.Load()
	if probe == nil {
		return nil
	}
	var current adapter.Outbound
	if N.NetworkName(network) == N.NetworkUDP {
		current = f.selectedUDP.Load()
	} else {
		current = f.selectedTCP.Load()
	}
	if current != nil {
		return current
	}
	return f.selectByPriority(probe, N.NetworkName(network))
}

func (f *Fallback) AttachConnection(closer io.Closer) func() {
	probe := f.probe.Load()
	if probe == nil {
		return func() {}
	}
	probe.Touch()
	return probe.interruptGroup.Add(closer, true)
}

func (f *Fallback) References() ([]string, []string) {
	if f.probe.Load() == nil {
		return nil, nil
	}
	var refs []string
	tcpOut := f.selectedTCP.Load()
	udpOut := f.selectedUDP.Load()
	if tcpOut != nil {
		refs = append(refs, tcpOut.Tag())
	}
	if udpOut != nil && udpOut != tcpOut {
		refs = append(refs, udpOut.Tag())
	}
	return refs, nil
}

func (f *Fallback) URLTest(ctx context.Context) (map[string]uint16, error) {
	probe := f.probe.Load()
	if probe == nil {
		return nil, errors.New("fallback group not started")
	}
	return probe.URLTest(ctx)
}

func (f *Fallback) PerformUpdateCheck() {
	probe := f.probe.Load()
	if probe == nil {
		return
	}
	if f.performUpdateCheck() {
		probe.history.NotifyUpdated()
	}
}

func (f *Fallback) InterfaceUpdated(ctx context.Context) {
	probe := f.probe.Load()
	if probe == nil {
		return
	}
	if probe.pause != nil && (probe.pause.IsDevicePaused() || probe.pause.IsNetworkPaused()) {
		return
	}
	go func() {
		f.checkAccess.Lock()
		defer f.checkAccess.Unlock()
		if ctx.Err() != nil {
			return
		}
		probe.CheckOutbounds(ctx, true)
	}()
}

func (f *Fallback) dialCandidates(probe *probeScheduler, network string) []adapter.Outbound {
	selected := f.Selected(network)
	if selected == nil {
		return nil
	}
	selectedIdx := f.memberPriority(selected.Tag())
	candidates := make([]adapter.Outbound, 0, len(probe.outbounds))
	candidates = append(candidates, selected)

	var (
		afterUnprobed  []adapter.Outbound
		beforeHealthy  []adapter.Outbound
		beforeUnprobed []adapter.Outbound
	)
	for i, detour := range probe.outbounds {
		if i == selectedIdx || detour == selected {
			continue
		}
		if !slices.Contains(detour.Network(), network) {
			continue
		}
		healthy := probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network)) != nil
		if i > selectedIdx {
			if healthy {
				candidates = append(candidates, detour)
			} else {
				afterUnprobed = append(afterUnprobed, detour)
			}
			continue
		}
		if healthy {
			beforeHealthy = append(beforeHealthy, detour)
		} else {
			beforeUnprobed = append(beforeUnprobed, detour)
		}
	}
	candidates = append(candidates, afterUnprobed...)
	candidates = append(candidates, beforeHealthy...)
	return append(candidates, beforeUnprobed...)
}

func (f *Fallback) dialAttempt(ctx context.Context, detour adapter.Outbound, network string, destination M.Socksaddr, useTimeout bool) (net.Conn, bool, error) {
	attemptCtx := ctx
	var cancel context.CancelFunc
	if useTimeout && f.fallbackTimeout > 0 {
		attemptCtx, cancel = context.WithTimeout(ctx, f.fallbackTimeout)
		defer cancel()
	}
	conn, err := detour.DialContext(attemptCtx, network, destination)
	attemptTimedOut := err != nil && ctx.Err() == nil && attemptCtx.Err() != nil
	return conn, attemptTimedOut, err
}

func (f *Fallback) listenPacketAttempt(ctx context.Context, detour adapter.Outbound, destination M.Socksaddr, useTimeout bool) (net.PacketConn, bool, error) {
	attemptCtx := ctx
	var cancel context.CancelFunc
	if useTimeout && f.fallbackTimeout > 0 {
		attemptCtx, cancel = context.WithTimeout(ctx, f.fallbackTimeout)
		defer cancel()
	}
	conn, err := detour.ListenPacket(attemptCtx, destination)
	attemptTimedOut := err != nil && ctx.Err() == nil && attemptCtx.Err() != nil
	return conn, attemptTimedOut, err
}

func (f *Fallback) promoteAfterDialFallback(probe *probeScheduler, network string, failed []adapter.Outbound, succeeded adapter.Outbound) {
	failedSet := make(map[string]struct{}, len(failed))
	for _, detour := range failed {
		failedSet[detour.Tag()] = struct{}{}
	}
	for _, detour := range failed {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, network))
	}

	f.updateAccess.Lock()
	var (
		switched bool
		fellBack bool
		changed  bool
	)
	updateSlot := func(slot *common.TypedValue[adapter.Outbound], slotNet string) {
		if !slices.Contains(succeeded.Network(), slotNet) {
			return
		}
		prev := slot.Load()
		if prev == succeeded {
			return
		}
		if slotNet != network {
			if prev == nil {
				return
			}
			if _, prevFailed := failedSet[prev.Tag()]; !prevFailed {
				return
			}
		}
		if prev != nil {
			switched = true
			if f.memberPriority(succeeded.Tag()) > f.memberPriority(prev.Tag()) {
				fellBack = true
			}
		}
		slot.Store(succeeded)
		changed = true
	}
	if network == N.NetworkUDP {
		updateSlot(&f.selectedUDP, N.NetworkUDP)
		updateSlot(&f.selectedTCP, N.NetworkTCP)
	} else {
		updateSlot(&f.selectedTCP, N.NetworkTCP)
		updateSlot(&f.selectedUDP, N.NetworkUDP)
	}
	if fellBack {
		f.fallbackCount.Add(1)
	}
	if switched {
		probe.interruptGroup.Interrupt(probe.interruptExt)
	}
	f.updateAccess.Unlock()

	if changed {
		probe.history.NotifyUpdated()
	}
}

func (f *Fallback) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	probe := f.probe.Load()
	if probe == nil {
		return nil, errors.New("fallback group not started")
	}
	probe.Touch()
	netName := N.NetworkName(network)
	if netName != N.NetworkTCP && netName != N.NetworkUDP {
		return nil, E.Extend(N.ErrUnknownNetwork, network)
	}
	candidates := f.dialCandidates(probe, netName)
	if len(candidates) == 0 {
		return nil, errors.New("missing supported outbound")
	}

	var (
		failed  []adapter.Outbound
		lastErr error
	)
	for i, detour := range candidates {
		isLast := i == len(candidates)-1
		conn, attemptTimedOut, err := f.dialAttempt(ctx, detour, network, destination, !isLast)
		if err == nil {
			if len(failed) > 0 {
				f.promoteAfterDialFallback(probe, netName, failed, detour)
			}
			return probe.interruptGroup.NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
		}
		lastErr = err
		f.logger.ErrorContext(ctx, err)
		if ctx.Err() != nil {
			break
		}
		if !E.IsClosedOrCanceled(err) || attemptTimedOut {
			failed = append(failed, detour)
		}
	}

	if len(failed) > 0 {
		for _, detour := range failed {
			probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, netName))
		}
		f.PerformUpdateCheck()
	}
	return nil, lastErr
}

func (f *Fallback) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	probe := f.probe.Load()
	if probe == nil {
		return nil, errors.New("fallback group not started")
	}
	probe.Touch()
	candidates := f.dialCandidates(probe, N.NetworkUDP)
	if len(candidates) == 0 {
		return nil, errors.New("missing supported outbound")
	}

	var (
		failed  []adapter.Outbound
		lastErr error
	)
	for i, detour := range candidates {
		isLast := i == len(candidates)-1
		conn, attemptTimedOut, err := f.listenPacketAttempt(ctx, detour, destination, !isLast)
		if err == nil {
			if len(failed) > 0 {
				f.promoteAfterDialFallback(probe, N.NetworkUDP, failed, detour)
			}
			return probe.interruptGroup.NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
		}
		lastErr = err
		f.logger.ErrorContext(ctx, err)
		if ctx.Err() != nil {
			break
		}
		if !E.IsClosedOrCanceled(err) || attemptTimedOut {
			failed = append(failed, detour)
		}
	}

	if len(failed) > 0 {
		for _, detour := range failed {
			probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, N.NetworkUDP))
		}
		f.PerformUpdateCheck()
	}
	return nil, lastErr
}

func (f *Fallback) selectHealthyByPriority(probe *probeScheduler, network string) adapter.Outbound {
	for _, detour := range probe.outbounds {
		if !slices.Contains(detour.Network(), network) {
			continue
		}
		if probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network)) != nil {
			return detour
		}
	}
	return nil
}

func (f *Fallback) selectByPriority(probe *probeScheduler, network string) adapter.Outbound {
	if healthy := f.selectHealthyByPriority(probe, network); healthy != nil {
		return healthy
	}
	for _, detour := range probe.outbounds {
		if slices.Contains(detour.Network(), network) {
			return detour
		}
	}
	return nil
}

func (f *Fallback) performUpdateCheck() bool {
	probe := f.probe.Load()
	if probe == nil {
		return false
	}
	f.updateAccess.Lock()
	defer f.updateAccess.Unlock()

	var (
		switched bool
		fellBack bool
		changed  bool
	)
	updateSlot := func(slot *common.TypedValue[adapter.Outbound], network string) {
		prev := slot.Load()
		next := f.selectHealthyByPriority(probe, network)
		if next == nil {
			if prev != nil {
				// Keep the current selection until health probes populate history so a
				// runtime dial fallback does not immediately snap back to a dead primary.
				return
			}
			next = f.selectByPriority(probe, network)
		}
		if next == nil || next == prev {
			return
		}
		if prev != nil {
			switched = true
			if f.memberPriority(next.Tag()) > f.memberPriority(prev.Tag()) {
				fellBack = true
			}
		}
		slot.Store(next)
		changed = true
	}

	updateSlot(&f.selectedTCP, N.NetworkTCP)
	updateSlot(&f.selectedUDP, N.NetworkUDP)
	if fellBack {
		f.fallbackCount.Add(1)
	}
	if switched {
		probe.interruptGroup.Interrupt(probe.interruptExt)
	}
	return changed
}
