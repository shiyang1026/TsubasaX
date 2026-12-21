package group

import (
	"context"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"net"
	"slices"
	"strings"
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

func RegisterLoadBalance(registry *outbound.Registry) {
	outbound.Register[LoadBalanceOutboundOptions](registry, TypeLoadBalance, NewLoadBalance)
}

// LoadBalance intentionally implements ConnectionHandler / PacketConnectionHandler instead of
// adapter.OutboundGroup so sing-box's Router delivers full destination metadata (domain/IP) for
// consistent-hashing and atomic per-connection round-robin selection on the main routing path.
var (
	_ adapter.Outbound                = (*LoadBalance)(nil)
	_ adapter.ConnectionHandler       = (*LoadBalance)(nil)
	_ adapter.PacketConnectionHandler = (*LoadBalance)(nil)
	_ adapter.InterfaceUpdateListener = (*LoadBalance)(nil)
	_ adapter.Referrer                = (*LoadBalance)(nil)
	_ DelayTestable                   = (*LoadBalance)(nil)
)

type LoadBalance struct {
	outbound.Adapter
	ctx          context.Context
	outbound     adapter.OutboundManager
	connection   adapter.ConnectionManager
	logger       log.ContextLogger
	tags         []string
	link         string
	interval     time.Duration
	idleTimeout  time.Duration
	strategy     string
	interruptExt bool

	probe        atomic.Pointer[probeScheduler]
	rrCursor     atomic.Uint64
	lastSelected common.TypedValue[adapter.Outbound]
	poolMu       sync.RWMutex
	tcpPool      []adapter.Outbound
	udpPool      []adapter.Outbound
	checkAccess  sync.Mutex
	updateAccess sync.Mutex
}

func NewLoadBalance(ctx context.Context, _ adapter.Router, logger log.ContextLogger, tag string, options LoadBalanceOutboundOptions) (adapter.Outbound, error) {
	if err := validateGroupTags(options.Outbounds); err != nil {
		return nil, err
	}
	strategy := strings.ToLower(strings.TrimSpace(options.Strategy))
	if strategy == "" {
		strategy = StrategyRoundRobin
	}
	switch strategy {
	case StrategyRoundRobin, StrategyConsistentHashing:
	default:
		return nil, fmt.Errorf("unsupported loadbalance strategy: %s", options.Strategy)
	}
	return &LoadBalance{
		Adapter:      outbound.NewAdapter(TypeLoadBalance, tag, []string{N.NetworkTCP, N.NetworkUDP}, options.Outbounds),
		ctx:          ctx,
		outbound:     service.FromContext[adapter.OutboundManager](ctx),
		connection:   service.FromContext[adapter.ConnectionManager](ctx),
		logger:       logger,
		tags:         slices.Clone(options.Outbounds),
		link:         options.URL,
		interval:     time.Duration(options.Interval),
		idleTimeout:  time.Duration(options.IdleTimeout),
		strategy:     strategy,
		interruptExt: options.InterruptExistConnections,
	}, nil
}

func (l *LoadBalance) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateStart:
		members := make([]adapter.Outbound, 0, len(l.tags))
		for i, tag := range l.tags {
			detour, loaded := l.outbound.Outbound(tag)
			if !loaded {
				return fmt.Errorf("outbound %d not found: %s", i, tag)
			}
			members = append(members, detour)
		}
		probe, err := newProbeScheduler(
			l.ctx,
			l.outbound,
			l.logger,
			members,
			l.link,
			l.interval,
			l.idleTimeout,
			l.interruptExt,
			l.performUpdateCheck,
			l.isSelectedTag,
		)
		if err != nil {
			return err
		}
		l.probe.Store(probe)
		l.performUpdateCheck()
	case adapter.StartStateStarted:
		if probe := l.probe.Load(); probe != nil {
			probe.PostStart()
			scope.Add(probe.Close)
		}
	}
	return nil
}

func (l *LoadBalance) Strategy() string {
	return l.strategy
}

func (l *LoadBalance) All() []string {
	return slices.Clone(l.tags)
}

func (l *LoadBalance) isSelectedTag(tag string) bool {
	l.poolMu.RLock()
	defer l.poolMu.RUnlock()
	for _, ob := range l.tcpPool {
		if ob.Tag() == tag {
			return true
		}
	}
	for _, ob := range l.udpPool {
		if ob.Tag() == tag {
			return true
		}
	}
	return false
}

func (l *LoadBalance) Now(network string) string {
	if last := l.lastSelected.Load(); last != nil {
		return last.Tag()
	}
	pool := l.poolFor(N.NetworkName(network))
	if len(pool) == 0 {
		return ""
	}
	return pool[0].Tag()
}

func (l *LoadBalance) References() ([]string, []string) {
	if l.probe.Load() == nil {
		return nil, nil
	}
	l.poolMu.RLock()
	defer l.poolMu.RUnlock()

	seen := make(map[string]struct{}, len(l.tcpPool)+len(l.udpPool))
	refs := make([]string, 0, len(l.tcpPool)+len(l.udpPool))
	for _, ob := range l.tcpPool {
		if _, exists := seen[ob.Tag()]; !exists {
			seen[ob.Tag()] = struct{}{}
			refs = append(refs, ob.Tag())
		}
	}
	for _, ob := range l.udpPool {
		if _, exists := seen[ob.Tag()]; !exists {
			seen[ob.Tag()] = struct{}{}
			refs = append(refs, ob.Tag())
		}
	}
	return refs, nil
}

func (l *LoadBalance) URLTest(ctx context.Context) (map[string]uint16, error) {
	probe := l.probe.Load()
	if probe == nil {
		return nil, errors.New("loadbalance group not started")
	}
	return probe.URLTest(ctx)
}

func (l *LoadBalance) PerformUpdateCheck() {
	probe := l.probe.Load()
	if probe == nil {
		return
	}
	if l.performUpdateCheck() {
		probe.history.NotifyUpdated()
	}
}

func (l *LoadBalance) InterfaceUpdated(ctx context.Context) {
	probe := l.probe.Load()
	if probe == nil {
		return
	}
	if probe.pause != nil && (probe.pause.IsDevicePaused() || probe.pause.IsNetworkPaused()) {
		return
	}
	go func() {
		l.checkAccess.Lock()
		defer l.checkAccess.Unlock()
		if ctx.Err() != nil {
			return
		}
		probe.CheckOutbounds(ctx, true)
	}()
}

func (l *LoadBalance) NewConnection(ctx context.Context, conn net.Conn, metadata adapter.InboundContext, onClose N.CloseHandlerFunc) {
	probe := l.probe.Load()
	if probe == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("loadbalance group not started"))
		return
	}
	probe.Touch()

	key := hashKeyFromMetadata(metadata)
	chosen := l.pickMember(N.NetworkTCP, key)
	if chosen == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("missing supported outbound"))
		return
	}

	chain, leaf, err := resolveLeafOutbound(chosen, N.NetworkTCP)
	if err != nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, err)
		return
	}
	onClose = attachGroupInterrupts(probe, chain, conn, onClose)
	metadata.OutboundChain = append(metadata.OutboundChain, chain...)

	if handler, isHandler := leaf.(adapter.ConnectionHandler); isHandler {
		handler.NewConnection(ctx, conn, metadata, onClose)
		return
	}
	if l.connection == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("missing connection manager"))
		return
	}
	l.connection.NewConnection(ctx, leaf, conn, metadata, onClose)
}

func (l *LoadBalance) NewPacketConnection(ctx context.Context, conn N.PacketConn, metadata adapter.InboundContext, onClose N.CloseHandlerFunc) {
	probe := l.probe.Load()
	if probe == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("loadbalance group not started"))
		return
	}
	probe.Touch()

	key := hashKeyFromMetadata(metadata)
	chosen := l.pickMember(N.NetworkUDP, key)
	if chosen == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("missing supported outbound"))
		return
	}

	chain, leaf, err := resolveLeafOutbound(chosen, N.NetworkUDP)
	if err != nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, err)
		return
	}
	onClose = attachGroupInterrupts(probe, chain, conn, onClose)
	metadata.OutboundChain = append(metadata.OutboundChain, chain...)

	if handler, isHandler := leaf.(adapter.PacketConnectionHandler); isHandler {
		handler.NewPacketConnection(ctx, conn, metadata, onClose)
		return
	}
	if l.connection == nil {
		_ = N.CloseOnHandshakeFailure(conn, onClose, errors.New("missing connection manager"))
		return
	}
	l.connection.NewPacketConnection(ctx, leaf, conn, metadata, onClose)
}

func (l *LoadBalance) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	probe := l.probe.Load()
	if probe == nil {
		return nil, errors.New("loadbalance group not started")
	}
	probe.Touch()
	netName := N.NetworkName(network)
	if netName != N.NetworkTCP && netName != N.NetworkUDP {
		return nil, E.Extend(N.ErrUnknownNetwork, network)
	}
	detour := l.pickMember(netName, destination.AddrString())
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.DialContext(ctx, network, destination)
	if err == nil {
		return probe.interruptGroup.NewConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	l.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, netName))
		l.PerformUpdateCheck()
	}
	return nil, err
}

func (l *LoadBalance) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	probe := l.probe.Load()
	if probe == nil {
		return nil, errors.New("loadbalance group not started")
	}
	probe.Touch()
	detour := l.pickMember(N.NetworkUDP, destination.AddrString())
	if detour == nil {
		return nil, errors.New("missing supported outbound")
	}
	conn, err := detour.ListenPacket(ctx, destination)
	if err == nil {
		return probe.interruptGroup.NewPacketConn(conn, interrupt.IsExternalConnectionFromContext(ctx)), nil
	}
	l.logger.ErrorContext(ctx, err)
	if !E.IsClosedOrCanceled(err) {
		probe.history.DeleteURLTestHistory(sgroup.RealTag(detour, N.NetworkUDP))
		l.PerformUpdateCheck()
	}
	return nil, err
}

func (l *LoadBalance) pickMember(network, hashKey string) adapter.Outbound {
	pool := l.poolFor(network)
	if len(pool) == 0 {
		return nil
	}
	var chosen adapter.Outbound
	if l.strategy == StrategyConsistentHashing && hashKey != "" {
		h := fnv.New64a()
		_, _ = h.Write([]byte(strings.ToLower(hashKey)))
		chosen = pool[h.Sum64()%uint64(len(pool))]
	} else {
		idx := (l.rrCursor.Add(1) - 1) % uint64(len(pool))
		chosen = pool[idx]
	}
	l.lastSelected.Store(chosen)
	return chosen
}

func hashKeyFromMetadata(metadata adapter.InboundContext) string {
	if metadata.Domain != "" {
		return metadata.Domain
	}
	return metadata.Destination.AddrString()
}

func resolveLeafOutbound(detour adapter.Outbound, network string) ([]adapter.Outbound, adapter.Outbound, error) {
	chain := []adapter.Outbound{detour}
	current := detour
	for {
		grp, isGroup := current.(adapter.OutboundGroup)
		if !isGroup {
			break
		}
		next := grp.Selected(network)
		if next == nil {
			return nil, nil, fmt.Errorf("%s is not supported by outbound: %s", strings.ToUpper(network), grp.Tag())
		}
		chain = append(chain, next)
		current = next
	}
	if !slices.Contains(current.Network(), network) {
		return nil, nil, fmt.Errorf("%s is not supported by outbound: %s", strings.ToUpper(network), current.Tag())
	}
	return chain, current, nil
}

func attachGroupInterrupts(probe *probeScheduler, chain []adapter.Outbound, closer io.Closer, onClose N.CloseHandlerFunc) N.CloseHandlerFunc {
	removers := make([]func(), 0, len(chain)+1)
	removers = append(removers, probe.interruptGroup.Add(closer, true))
	for _, ob := range chain {
		if grp, isGroup := ob.(adapter.OutboundGroup); isGroup {
			removers = append(removers, grp.AttachConnection(closer))
		}
	}
	return N.AppendClose(onClose, func(error) {
		for _, remove := range removers {
			remove()
		}
	})
}

func (l *LoadBalance) poolFor(network string) []adapter.Outbound {
	l.poolMu.RLock()
	defer l.poolMu.RUnlock()
	if network == N.NetworkUDP {
		return l.udpPool
	}
	return l.tcpPool
}

func (l *LoadBalance) buildCandidatePool(probe *probeScheduler, network string) []adapter.Outbound {
	healthy := make([]adapter.Outbound, 0, len(probe.outbounds))
	compatible := make([]adapter.Outbound, 0, len(probe.outbounds))
	for _, detour := range probe.outbounds {
		if !slices.Contains(detour.Network(), network) {
			continue
		}
		compatible = append(compatible, detour)
		if probe.history.LoadURLTestHistory(sgroup.RealTag(detour, network)) != nil {
			healthy = append(healthy, detour)
		}
	}
	if len(healthy) > 0 {
		return healthy
	}
	return compatible
}

func (l *LoadBalance) performUpdateCheck() bool {
	probe := l.probe.Load()
	if probe == nil {
		return false
	}
	l.updateAccess.Lock()
	defer l.updateAccess.Unlock()

	nextTCP := l.buildCandidatePool(probe, N.NetworkTCP)
	nextUDP := l.buildCandidatePool(probe, N.NetworkUDP)

	l.poolMu.Lock()
	removedMember := hasRemovedMember(l.tcpPool, nextTCP) || hasRemovedMember(l.udpPool, nextUDP)
	changed := !slices.Equal(l.tcpPool, nextTCP) || !slices.Equal(l.udpPool, nextUDP)
	l.tcpPool = nextTCP
	l.udpPool = nextUDP
	l.poolMu.Unlock()

	// Interrupt existing connections only when an active member became unhealthy and dropped from the pool.
	if removedMember {
		probe.interruptGroup.Interrupt(probe.interruptExt)
	}
	return changed
}

func hasRemovedMember(prev, next []adapter.Outbound) bool {
	for _, ob := range prev {
		if !slices.Contains(next, ob) {
			return true
		}
	}
	return false
}
