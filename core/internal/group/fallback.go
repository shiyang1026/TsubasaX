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
)

type Fallback struct {
	outbound.Adapter
	ctx          context.Context
	outbound     adapter.OutboundManager
	logger       log.ContextLogger
	tags         []string
	link         string
	interval     time.Duration
	idleTimeout  time.Duration
	interruptExt bool

	probe        atomic.Pointer[probeScheduler]
	selectedTCP  common.TypedValue[adapter.Outbound]
	selectedUDP  common.TypedValue[adapter.Outbound]
	updateAccess sync.Mutex
	checkAccess  sync.Mutex
}

func NewFallback(ctx context.Context, _ adapter.Router, logger log.ContextLogger, tag string, options FallbackOutboundOptions) (adapter.Outbound, error) {
	if err := validateGroupTags(options.Outbounds); err != nil {
		return nil, err
	}
	return &Fallback{
		Adapter:      outbound.NewAdapter(TypeFallback, tag, []string{N.NetworkTCP, N.NetworkUDP}, options.Outbounds),
		ctx:          ctx,
		outbound:     service.FromContext[adapter.OutboundManager](ctx),
		logger:       logger,
		tags:         slices.Clone(options.Outbounds),
		link:         options.URL,
		interval:     time.Duration(options.Interval),
		idleTimeout:  time.Duration(options.IdleTimeout),
		interruptExt: options.InterruptExistConnections,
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
	detour := f.Selected(netName)
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.DialContext(ctx, network, destination)
	if err == nil {
		return probe.interruptGroup.NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	f.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, netName))
		f.PerformUpdateCheck()
	}
	return nil, err
}

func (f *Fallback) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	probe := f.probe.Load()
	if probe == nil {
		return nil, errors.New("fallback group not started")
	}
	probe.Touch()
	detour := f.Selected(N.NetworkUDP)
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.ListenPacket(ctx, destination)
	if err == nil {
		return probe.interruptGroup.NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	f.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, N.NetworkUDP))
		f.PerformUpdateCheck()
	}
	return nil, err
}

func (f *Fallback) selectByPriority(probe *probeScheduler, network string) adapter.Outbound {
	var firstCompatible adapter.Outbound
	for _, detour := range probe.outbounds {
		if !slices.Contains(detour.Network(), network) {
			continue
		}
		if firstCompatible == nil {
			firstCompatible = detour
		}
		if probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network)) != nil {
			return detour
		}
	}
	return firstCompatible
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
		changed  bool
	)
	prevTCP := f.selectedTCP.Load()
	if nextTCP := f.selectByPriority(probe, N.NetworkTCP); nextTCP != nil && nextTCP != prevTCP {
		if prevTCP != nil {
			switched = true
		}
		f.selectedTCP.Store(nextTCP)
		changed = true
	}
	prevUDP := f.selectedUDP.Load()
	if nextUDP := f.selectByPriority(probe, N.NetworkUDP); nextUDP != nil && nextUDP != prevUDP {
		if prevUDP != nil {
			switched = true
		}
		f.selectedUDP.Store(nextUDP)
		changed = true
	}
	if switched {
		probe.interruptGroup.Interrupt(probe.interruptExt)
	}
	return changed
}
