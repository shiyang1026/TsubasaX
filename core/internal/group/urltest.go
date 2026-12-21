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
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const defaultURLTestTolerance uint16 = 50

func RegisterURLTest(registry *outbound.Registry) {
	outbound.Register[option.URLTestOutboundOptions](registry, C.TypeURLTest, NewURLTest)
}

var (
	_ adapter.OutboundGroup           = (*URLTest)(nil)
	_ adapter.URLTestGroup            = (*URLTest)(nil)
	_ adapter.InterfaceUpdateListener = (*URLTest)(nil)
	_ adapter.Referrer                = (*URLTest)(nil)
)

type URLTest struct {
	outbound.Adapter
	ctx          context.Context
	outbound     adapter.OutboundManager
	logger       log.ContextLogger
	tags         []string
	link         string
	interval     time.Duration
	tolerance    uint16
	idleTimeout  time.Duration
	interruptExt bool

	probe        atomic.Pointer[probeScheduler]
	selectedTCP  common.TypedValue[adapter.Outbound]
	selectedUDP  common.TypedValue[adapter.Outbound]
	updateAccess sync.Mutex
	checkAccess  sync.Mutex
}

func NewURLTest(ctx context.Context, _ adapter.Router, logger log.ContextLogger, tag string, options option.URLTestOutboundOptions) (adapter.Outbound, error) {
	if err := validateGroupTags(options.Outbounds); err != nil {
		return nil, err
	}
	tolerance := options.Tolerance
	if tolerance == 0 {
		tolerance = defaultURLTestTolerance
	}
	return &URLTest{
		Adapter:      outbound.NewAdapter(C.TypeURLTest, tag, []string{N.NetworkTCP, N.NetworkUDP}, options.Outbounds),
		ctx:          ctx,
		outbound:     service.FromContext[adapter.OutboundManager](ctx),
		logger:       logger,
		tags:         slices.Clone(options.Outbounds),
		link:         options.URL,
		interval:     time.Duration(options.Interval),
		tolerance:    tolerance,
		idleTimeout:  time.Duration(options.IdleTimeout),
		interruptExt: options.InterruptExistConnections,
	}, nil
}

func (u *URLTest) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateStart:
		members := make([]adapter.Outbound, 0, len(u.tags))
		for i, tag := range u.tags {
			detour, loaded := u.outbound.Outbound(tag)
			if !loaded {
				return fmt.Errorf("outbound %d not found: %s", i, tag)
			}
			members = append(members, detour)
		}
		probe, err := newProbeScheduler(
			u.ctx,
			u.outbound,
			u.logger,
			members,
			u.link,
			u.interval,
			u.idleTimeout,
			u.interruptExt,
			u.performUpdateCheck,
			u.isSelectedTag,
		)
		if err != nil {
			return err
		}
		u.probe.Store(probe)
		u.performUpdateCheck()
	case adapter.StartStateStarted:
		if probe := u.probe.Load(); probe != nil {
			probe.PostStart()
			scope.Add(probe.Close)
		}
	}
	return nil
}

func (u *URLTest) All() []string {
	return slices.Clone(u.tags)
}

func (u *URLTest) isSelectedTag(tag string) bool {
	if tcpOut := u.selectedTCP.Load(); tcpOut != nil && tcpOut.Tag() == tag {
		return true
	}
	if udpOut := u.selectedUDP.Load(); udpOut != nil && udpOut.Tag() == tag {
		return true
	}
	return false
}

func (u *URLTest) Selected(network string) adapter.Outbound {
	probe := u.probe.Load()
	if probe == nil {
		return nil
	}
	var current adapter.Outbound
	if N.NetworkName(network) == N.NetworkUDP {
		current = u.selectedUDP.Load()
	} else {
		current = u.selectedTCP.Load()
	}
	if current != nil {
		return current
	}
	return u.selectBest(probe, N.NetworkName(network))
}

func (u *URLTest) AttachConnection(closer io.Closer) func() {
	probe := u.probe.Load()
	if probe == nil {
		return func() {}
	}
	probe.Touch()
	return probe.interruptGroup.Add(closer, true)
}

func (u *URLTest) References() ([]string, []string) {
	if u.probe.Load() == nil {
		return nil, nil
	}
	var refs []string
	tcpOut := u.selectedTCP.Load()
	udpOut := u.selectedUDP.Load()
	if tcpOut != nil {
		refs = append(refs, tcpOut.Tag())
	}
	if udpOut != nil && udpOut != tcpOut {
		refs = append(refs, udpOut.Tag())
	}
	return refs, nil
}

func (u *URLTest) URLTest(ctx context.Context) (map[string]uint16, error) {
	probe := u.probe.Load()
	if probe == nil {
		return nil, errors.New("urltest group not started")
	}
	return probe.URLTest(ctx)
}

func (u *URLTest) CheckOutbounds() {
	if probe := u.probe.Load(); probe != nil {
		probe.CheckOutbounds(u.ctx, true)
	}
}

func (u *URLTest) PerformUpdateCheck() {
	probe := u.probe.Load()
	if probe == nil {
		return
	}
	if u.performUpdateCheck() {
		probe.history.NotifyUpdated()
	}
}

func (u *URLTest) InterfaceUpdated(ctx context.Context) {
	probe := u.probe.Load()
	if probe == nil {
		return
	}
	if probe.pause != nil && (probe.pause.IsDevicePaused() || probe.pause.IsNetworkPaused()) {
		return
	}
	go func() {
		u.checkAccess.Lock()
		defer u.checkAccess.Unlock()
		if ctx.Err() != nil {
			return
		}
		probe.CheckOutbounds(ctx, true)
	}()
}

func (u *URLTest) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	probe := u.probe.Load()
	if probe == nil {
		return nil, errors.New("urltest group not started")
	}
	probe.Touch()
	netName := N.NetworkName(network)
	if netName != N.NetworkTCP && netName != N.NetworkUDP {
		return nil, E.Extend(N.ErrUnknownNetwork, network)
	}
	detour := u.Selected(netName)
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.DialContext(ctx, network, destination)
	if err == nil {
		return probe.interruptGroup.NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	u.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, netName))
		u.PerformUpdateCheck()
	}
	return nil, err
}

func (u *URLTest) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	probe := u.probe.Load()
	if probe == nil {
		return nil, errors.New("urltest group not started")
	}
	probe.Touch()
	detour := u.Selected(N.NetworkUDP)
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.ListenPacket(ctx, destination)
	if err == nil {
		return probe.interruptGroup.NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	u.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, N.NetworkUDP))
		u.PerformUpdateCheck()
	}
	return nil, err
}

func (u *URLTest) selectBest(probe *probeScheduler, network string) adapter.Outbound {
	var minDelay uint16
	var minOutbound adapter.Outbound
	var current adapter.Outbound
	if network == N.NetworkUDP {
		current = u.selectedUDP.Load()
	} else {
		current = u.selectedTCP.Load()
	}
	if current != nil {
		if h := probe.history.LoadURLTestHistory(sgroup.RealTag(current, network)); h != nil {
			minOutbound = current
			minDelay = h.Delay
		}
	}
	var firstCompatible adapter.Outbound
	for _, detour := range probe.outbounds {
		if !slices.Contains(detour.Network(), network) {
			continue
		}
		if firstCompatible == nil {
			firstCompatible = detour
		}
		h := probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network))
		if h == nil {
			continue
		}
		if minDelay == 0 || minDelay > h.Delay+u.tolerance {
			minDelay = h.Delay
			minOutbound = detour
		}
	}
	if minOutbound == nil {
		return firstCompatible
	}
	return minOutbound
}

func (u *URLTest) performUpdateCheck() bool {
	probe := u.probe.Load()
	if probe == nil {
		return false
	}
	u.updateAccess.Lock()
	defer u.updateAccess.Unlock()

	var (
		switched bool
		changed  bool
	)
	prevTCP := u.selectedTCP.Load()
	if nextTCP := u.selectBest(probe, N.NetworkTCP); nextTCP != nil && nextTCP != prevTCP {
		if prevTCP != nil {
			switched = true
		}
		u.selectedTCP.Store(nextTCP)
		changed = true
	}
	prevUDP := u.selectedUDP.Load()
	if nextUDP := u.selectBest(probe, N.NetworkUDP); nextUDP != nil && nextUDP != prevUDP {
		if prevUDP != nil {
			switched = true
		}
		u.selectedUDP.Store(nextUDP)
		changed = true
	}
	if switched {
		probe.interruptGroup.Interrupt(probe.interruptExt)
	}
	return changed
}
