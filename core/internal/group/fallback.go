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

const (
	defaultInternalFallbackFailureThreshold = 3
	defaultFallbackFailureWindow            = 30 * time.Second
)

type Fallback struct {
	outbound.Adapter
	ctx              context.Context
	outbound         adapter.OutboundManager
	logger           log.ContextLogger
	tags             []string
	tagPriority      map[string]int
	link             string
	interval         time.Duration
	idleTimeout      time.Duration
	fallbackTimeout  time.Duration
	failureThreshold int
	failureWindow    time.Duration
	recoveryInitial  time.Duration
	interruptExt     bool

	probe           atomic.Pointer[probeScheduler]
	selectedTCP     common.TypedValue[adapter.Outbound]
	selectedUDP     common.TypedValue[adapter.Outbound]
	fallbackCount   atomic.Uint64
	updateAccess    sync.Mutex
	checkAccess     sync.Mutex
	circuitMu       sync.Mutex
	failureTimes    map[string][]time.Time
	verifiedMembers map[string]bool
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
		failureTimes:    make(map[string][]time.Time),
		verifiedMembers: make(map[string]bool),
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
			f.Tag(),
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
		probe.configureRecovery(f.recoveryInitial, func() []adapter.Outbound {
			return f.recoveryProbeTargets(probe)
		})
		f.probe.Store(probe)
		f.performUpdateCheck()
	case adapter.StartStateStarted:
		if probe := f.probe.Load(); probe != nil {
			probe.PostStart()
			f.syncRecoveryProbe(probe)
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
	probe.scheduleInterfaceProbe(ctx, &f.checkAccess)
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

func (f *Fallback) effectiveFailureThreshold(probe *probeScheduler) int {
	if f.failureThreshold > 0 {
		return f.failureThreshold
	}
	if probe != nil && probe.internalFallback {
		return defaultInternalFallbackFailureThreshold
	}
	return 1
}

func (f *Fallback) effectiveFailureWindow() time.Duration {
	if f.failureWindow > 0 {
		return f.failureWindow
	}
	return defaultFallbackFailureWindow
}

func (f *Fallback) isMemberEstablishedLocked(probe *probeScheduler, network string, detour adapter.Outbound) bool {
	if f.verifiedMembers[detour.Tag()] {
		return true
	}
	if probe != nil && probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network)) != nil {
		return true
	}
	if sp, ok := detour.(SessionStateProvider); ok && sp.HasActiveSession() {
		return true
	}
	return false
}

func (f *Fallback) recordDialSuccess(detour adapter.Outbound) {
	if detour == nil {
		return
	}
	tag := detour.Tag()
	f.circuitMu.Lock()
	f.verifiedMembers[tag] = true
	delete(f.failureTimes, tag)
	f.circuitMu.Unlock()
}

func (f *Fallback) recordTunnelFailure(probe *probeScheduler, network string, detour adapter.Outbound, now time.Time) (demote bool, count int, threshold int) {
	threshold = f.effectiveFailureThreshold(probe)
	tag := detour.Tag()

	f.circuitMu.Lock()
	defer f.circuitMu.Unlock()

	// Cold-start/blackholed primary with no prior health or active session fails over
	// immediately instead of stalling the first several connections on a blocked transport.
	if threshold <= 1 || !f.isMemberEstablishedLocked(probe, network, detour) {
		delete(f.failureTimes, tag)
		return true, 1, 1
	}

	window := f.effectiveFailureWindow()
	cutoff := now.Add(-window)
	prev := f.failureTimes[tag]
	kept := prev[:0]
	for _, ts := range prev {
		if !ts.Before(cutoff) {
			kept = append(kept, ts)
		}
	}
	kept = append(kept, now)
	if len(kept) >= threshold {
		delete(f.failureTimes, tag)
		return true, len(kept), threshold
	}
	f.failureTimes[tag] = kept
	return false, len(kept), threshold
}

func (f *Fallback) clearMemberHealthState(detour adapter.Outbound) {
	if detour == nil {
		return
	}
	tag := detour.Tag()
	f.circuitMu.Lock()
	delete(f.verifiedMembers, tag)
	delete(f.failureTimes, tag)
	f.circuitMu.Unlock()
}

func (f *Fallback) resetFailureStreak(detour adapter.Outbound) {
	if detour == nil {
		return
	}
	tag := detour.Tag()
	f.circuitMu.Lock()
	delete(f.failureTimes, tag)
	f.circuitMu.Unlock()
}

func (f *Fallback) recoveryProbeTargets(probe *probeScheduler) []adapter.Outbound {
	if probe == nil || len(probe.outbounds) < 2 {
		return nil
	}
	targetPriority := -1
	for _, slot := range []struct {
		selected adapter.Outbound
		network  string
	}{
		{selected: f.selectedTCP.Load(), network: N.NetworkTCP},
		{selected: f.selectedUDP.Load(), network: N.NetworkUDP},
	} {
		if slot.selected == nil {
			continue
		}
		primary := f.primaryMemberForNetwork(probe, slot.network)
		if primary == nil {
			continue
		}
		selIdx := f.memberPriority(slot.selected.Tag())
		if selIdx > f.memberPriority(primary.Tag()) && selIdx > targetPriority {
			targetPriority = selIdx
		}
	}
	if targetPriority <= 0 {
		return nil
	}
	targets := make([]adapter.Outbound, 0, targetPriority)
	for i := range min(targetPriority, len(probe.outbounds)) {
		targets = append(targets, probe.outbounds[i])
	}
	return targets
}

func (f *Fallback) primaryMemberForNetwork(probe *probeScheduler, network string) adapter.Outbound {
	for _, detour := range probe.outbounds {
		if slices.Contains(detour.Network(), network) {
			return detour
		}
	}
	return nil
}

func (f *Fallback) syncRecoveryProbe(probe *probeScheduler) {
	if probe == nil {
		return
	}
	if len(f.recoveryProbeTargets(probe)) > 0 {
		probe.StartRecoveryProbe()
		return
	}
	probe.StopRecoveryProbe()
}

func (f *Fallback) promoteAfterDialFallback(probe *probeScheduler, network string, failed []adapter.Outbound, succeeded adapter.Outbound) {
	failedSet := make(map[string]struct{}, len(failed))
	for _, detour := range failed {
		failedSet[detour.Tag()] = struct{}{}
	}
	for _, detour := range failed {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, network))
		f.clearMemberHealthState(detour)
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
			_, prevFailed := failedSet[prev.Tag()]
			recovering := f.memberPriority(succeeded.Tag()) < f.memberPriority(prev.Tag())
			if !prevFailed && !recovering {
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
		f.syncRecoveryProbe(probe)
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
	initialSelected := candidates[0]

	var (
		demoteFailed []adapter.Outbound
		lastErr      error
	)
	for i, detour := range candidates {
		isLast := i == len(candidates)-1
		conn, attemptTimedOut, err := f.dialAttempt(ctx, detour, network, destination, !isLast)
		if err == nil {
			f.recordDialSuccess(detour)
			recoveredHigher := f.memberPriority(detour.Tag()) < f.memberPriority(initialSelected.Tag())
			if len(demoteFailed) > 0 || recoveredHigher {
				f.promoteAfterDialFallback(probe, netName, demoteFailed, detour)
			}
			return probe.interruptGroup.NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
		}
		lastErr = err
		if ctx.Err() != nil {
			f.logger.ErrorContext(ctx, err)
			break
		}
		if IsTargetDialError(err) {
			f.logger.DebugContext(ctx, "fallback outbound ", detour.Tag(), " target dial error (circuit preserved): ", err)
			return nil, err
		}
		f.logger.ErrorContext(ctx, err)
		if !E.IsClosedOrCanceled(err) || attemptTimedOut {
			demote, count, threshold := f.recordTunnelFailure(probe, netName, detour, time.Now())
			if demote {
				demoteFailed = append(demoteFailed, detour)
			} else {
				f.logger.DebugContext(ctx, "fallback outbound ", detour.Tag(), " transient tunnel failure ", count, "/", threshold, ": single-flow retry without global downgrade")
			}
		}
	}

	if len(demoteFailed) > 0 {
		for _, detour := range demoteFailed {
			probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, netName))
			f.clearMemberHealthState(detour)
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
	initialSelected := candidates[0]

	var (
		demoteFailed []adapter.Outbound
		lastErr      error
	)
	for i, detour := range candidates {
		isLast := i == len(candidates)-1
		conn, attemptTimedOut, err := f.listenPacketAttempt(ctx, detour, destination, !isLast)
		if err == nil {
			f.recordDialSuccess(detour)
			recoveredHigher := f.memberPriority(detour.Tag()) < f.memberPriority(initialSelected.Tag())
			if len(demoteFailed) > 0 || recoveredHigher {
				f.promoteAfterDialFallback(probe, N.NetworkUDP, demoteFailed, detour)
			}
			return probe.interruptGroup.NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
		}
		lastErr = err
		if ctx.Err() != nil {
			f.logger.ErrorContext(ctx, err)
			break
		}
		if IsTargetDialError(err) {
			f.logger.DebugContext(ctx, "fallback outbound ", detour.Tag(), " target udp error (circuit preserved): ", err)
			return nil, err
		}
		f.logger.ErrorContext(ctx, err)
		if !E.IsClosedOrCanceled(err) || attemptTimedOut {
			demote, count, threshold := f.recordTunnelFailure(probe, N.NetworkUDP, detour, time.Now())
			if demote {
				demoteFailed = append(demoteFailed, detour)
			} else {
				f.logger.DebugContext(ctx, "fallback outbound ", detour.Tag(), " transient udp failure ", count, "/", threshold, ": single-flow retry without global downgrade")
			}
		}
	}

	if len(demoteFailed) > 0 {
		for _, detour := range demoteFailed {
			probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, N.NetworkUDP))
			f.clearMemberHealthState(detour)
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

	var (
		switched bool
		fellBack bool
		changed  bool
		promoted []adapter.Outbound
		demoted  []adapter.Outbound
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
				demoted = append(demoted, prev)
			} else {
				promoted = append(promoted, next)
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
	f.updateAccess.Unlock()

	for _, ob := range demoted {
		f.clearMemberHealthState(ob)
	}
	for _, ob := range promoted {
		f.resetFailureStreak(ob)
	}
	f.syncRecoveryProbe(probe)
	return changed
}
