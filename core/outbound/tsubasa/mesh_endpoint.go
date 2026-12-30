package tsubasa

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/AFK-in-RL/tsubasa/crypto"
	tsubasamemory "github.com/AFK-in-RL/tsubasa/memory"
	"github.com/AFK-in-RL/tsubasa/mesh"
	"github.com/AFK-in-RL/tsubasa/netstack"
	"github.com/AFK-in-RL/tsubasa/procmatch"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/AFK-in-RL/tsubasa/sizing"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental/clashmode"
	boxlog "github.com/sagernet/sing-box/log"
	tun "github.com/sagernet/sing-tun"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"
	"go4.org/netipx"
	"golang.org/x/sync/singleflight"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	MeshEndpointType  = "tsubasa-mesh"
	MeshDNSType       = "tsubasa-mesh"
	MeshExitType      = "tsubasa-mesh-exit"
	MeshControlPrefix = "/tsubasax/mesh/"

	meshInternalSuffix                = ".internal"
	meshPrimaryDirName                = "primary"
	meshSharesDirName                 = "shares"
	defaultMeshAdapterAddr            = "10.9.0.2"
	defaultMeshAdapterMTU             = 1380
	listenerCacheTTL                  = 1500 * time.Millisecond
	lsofCommandTimeout                = 2 * time.Second
	maxPooledAdapterPkt               = 64 << 10
	lowMemMeshDefaultStreamWindow     = 512 << 10
	lowMemMeshMaxStreamWindow         = 512 << 10
	lowMemMeshDefaultConnWindow       = 1 << 20
	lowMemMeshMaxConnWindow           = 1 << 20
	lowMemMeshDefaultStreamSendBuffer = 32 << 10
	lowMemMeshMaxStreamSendBuffer     = 32 << 10
	finderAttemptMaxTimeout           = 2500 * time.Millisecond
	finderAttemptMinTimeout           = 500 * time.Millisecond
)

var (
	defaultFakeIPv4Prefix = netip.MustParsePrefix("198.18.0.0/15")
	defaultFakeIPv6Prefix = netip.MustParsePrefix("fc00::/18")
)

var (
	_ adapter.Endpoint                    = (*MeshEndpoint)(nil)
	_ adapter.OutboundWithPreferredRoutes = (*MeshEndpoint)(nil)
	_ adapter.InterfaceUpdateListener     = (*MeshEndpoint)(nil)
	_ adapter.FlowOutbound                = (*MeshEndpoint)(nil)
)

var (
	meshEndpointsMu sync.Mutex
	meshEndpoints   = make(map[*MeshEndpoint]struct{})
)

func registerActiveMeshEndpoint(ep *MeshEndpoint) {
	meshEndpointsMu.Lock()
	meshEndpoints[ep] = struct{}{}
	meshEndpointsMu.Unlock()
}

func unregisterActiveMeshEndpoint(ep *MeshEndpoint) {
	meshEndpointsMu.Lock()
	delete(meshEndpoints, ep)
	meshEndpointsMu.Unlock()
}

func notifyMeshEndpointsMemoryPressure(level engine.MemoryPressureLevel) {
	meshEndpointsMu.Lock()
	active := make([]*MeshEndpoint, 0, len(meshEndpoints))
	for ep := range meshEndpoints {
		active = append(active, ep)
	}
	meshEndpointsMu.Unlock()

	for _, ep := range active {
		ep.OnMemoryPressure(level)
	}
}

func RegisterMeshEndpoint(r *endpoint.Registry) {
	endpoint.Register[MeshEndpointOptions](r, MeshEndpointType, NewMeshEndpoint)
}

type MeshEndpointOptions struct {
	StateDir          string `json:"state_dir,omitempty"`
	Transport         string `json:"transport,omitempty"`
	EnableDHT         *bool  `json:"enable_dht,omitempty"`
	ExposeLocalPorts  bool   `json:"expose_local_ports,omitempty"`
	AllowRemoteManage bool   `json:"allow_remote_manage,omitempty"`
	AdapterAddr       string `json:"adapter_addr,omitempty"`
	AdapterMTU        int    `json:"adapter_mtu,omitempty"`
	Paths             int    `json:"paths,omitempty"`
	ConnWindow        uint64 `json:"conn_window,omitempty"`
	StreamWindow      uint64 `json:"stream_window,omitempty"`
	StreamSendBuffer  int    `json:"stream_send_buffer,omitempty"`
	MTU               int    `json:"mtu,omitempty"`
}

type meshReturnState struct {
	returnPath tun.Return
	headroom   int
}

type meshInstance struct {
	id      string
	isShare bool
	dir     mesh.Dir
	mesh    *relay.Mesh
	cancel  context.CancelFunc
	done    chan struct{}
}

type meshRouteTarget struct {
	inst   *meshInstance
	nodeID mesh.ID
	name   string
	ip     netip.Addr
	isSelf bool
}

type meshBehindRoute struct {
	inst   *meshInstance
	nodeID mesh.ID
	prefix netip.Prefix
	rtt    time.Duration
}

type meshRouteSnapshot struct {
	instances      []*meshInstance
	byDomain       map[string]meshRouteTarget
	byNodeIP       map[netip.Addr]meshRouteTarget
	byNodeLookup   map[string]meshRouteTarget
	byInstanceNode map[string]map[string]meshRouteTarget
	behindPrefixes []meshBehindRoute
	behindIPSet    *netipx.IPSet
}

type localListenerSnapshot struct {
	byPort    map[uint16][]procmatch.Flow
	updatedAt time.Time
}

type localListenerCache struct {
	mu           sync.RWMutex
	tcp          localListenerSnapshot
	udp          localListenerSnapshot
	sf           singleflight.Group
	udpMatcherMu sync.Mutex
	udpMatcher   procmatch.Matcher
}

type MeshEndpoint struct {
	endpoint.Adapter
	ctx            context.Context
	router         adapter.Router
	outbounds      adapter.OutboundManager
	dnsRouter      adapter.DNSRouter
	dnsTransports  adapter.DNSTransportManager
	systemResolver func(ctx context.Context, network, host string) ([]netip.Addr, error)
	history        *urltest.HistoryStorage
	trafficMgr     *trafficcontrol.Manager
	clashMode      *clashmode.Manager
	boxLogger      boxlog.ContextLogger
	slogLogger     *slog.Logger
	networkMgr     adapter.NetworkManager

	stateDir          string
	transport         string
	enableDHT         bool
	exposeLocalPorts  bool
	allowRemoteManage bool
	lowMemory         bool
	adapterAddr       netip.Addr
	adapterMTU        uint32
	mtu               int
	paths             int
	streamWindow      uint64
	connWindow        uint64
	streamSendBuffer  int

	primaryOpMu   sync.Mutex
	mu            sync.Mutex
	lifecycleCtx  context.Context
	lifecycleStop context.CancelFunc
	closed        bool
	closedFlag    atomic.Bool
	primary       *meshInstance
	shares        map[string]*meshInstance
	exits         map[*MeshExitOutbound]struct{}
	bgWG          sync.WaitGroup

	providerMu     sync.Mutex
	providerEngine *netstack.Engine
	providerCancel context.CancelFunc
	providerDone   chan struct{}

	remote        *meshRemoteState
	listeners     localListenerCache
	adapterBufPol sync.Pool

	routeSnap   atomic.Pointer[meshRouteSnapshot]
	returnState atomic.Pointer[meshReturnState]
}

func NewMeshEndpoint(ctx context.Context, router adapter.Router, logger boxlog.ContextLogger, tag string, opts MeshEndpointOptions) (adapter.Endpoint, error) {
	lowMem := isLowMemoryMode()

	transport := strings.ToLower(strings.TrimSpace(opts.Transport))
	if transport == "" {
		transport = TransportUDP
	}
	switch transport {
	case TransportUDP, TransportAuto:
	default:
		return nil, fmt.Errorf("tsubasa-mesh[%s]: unsupported transport %q (expected %q or %q)", tag, opts.Transport, TransportUDP, TransportAuto)
	}

	adapterAddrRaw := strings.TrimSpace(opts.AdapterAddr)
	if adapterAddrRaw == "" {
		adapterAddrRaw = defaultMeshAdapterAddr
	}
	adapterAddr, err := parseIPOrPrefixAddr(adapterAddrRaw)
	if err != nil || !adapterAddr.Is4() || adapterAddr.IsUnspecified() || adapterAddr.IsMulticast() {
		return nil, fmt.Errorf("tsubasa-mesh[%s]: invalid adapter_addr %q: must be a usable IPv4 address", tag, adapterAddrRaw)
	}

	adapterMTU := opts.AdapterMTU
	if adapterMTU == 0 {
		adapterMTU = defaultMeshAdapterMTU
	}
	if adapterMTU < 576 || adapterMTU > 65535 {
		return nil, fmt.Errorf("tsubasa-mesh[%s]: adapter_mtu %d out of range 576..65535", tag, adapterMTU)
	}

	mtu := opts.MTU
	if mtu < 0 {
		return nil, fmt.Errorf("tsubasa-mesh[%s]: mtu %d must not be negative", tag, mtu)
	}
	if mtu == 0 {
		mtu = defaultMTU
	}

	if opts.Paths < 0 || opts.Paths > crypto.MaxPaths {
		return nil, fmt.Errorf("tsubasa-mesh[%s]: paths %d out of range 1..%d", tag, opts.Paths, crypto.MaxPaths)
	}
	paths := opts.Paths
	if paths == 0 {
		if lowMem {
			paths = defaultPaths
		} else {
			paths = 2
		}
	}
	if lowMem && paths > lowMemMaxPaths {
		paths = lowMemMaxPaths
	}

	if opts.StreamSendBuffer < 0 {
		return nil, fmt.Errorf("tsubasa-mesh[%s]: stream_send_buffer %d must not be negative", tag, opts.StreamSendBuffer)
	}
	streamWin := opts.StreamWindow
	connWin := opts.ConnWindow
	sendBuf := opts.StreamSendBuffer
	if lowMem {
		if streamWin == 0 {
			streamWin = lowMemMeshDefaultStreamWindow
		} else if streamWin > lowMemMeshMaxStreamWindow {
			streamWin = lowMemMeshMaxStreamWindow
		}
		if connWin == 0 {
			connWin = lowMemMeshDefaultConnWindow
		} else if connWin > lowMemMeshMaxConnWindow {
			connWin = lowMemMeshMaxConnWindow
		}
		if streamWin > connWin {
			streamWin = connWin
		}
		if sendBuf == 0 {
			sendBuf = lowMemMeshDefaultStreamSendBuffer
		} else if sendBuf > lowMemMeshMaxStreamSendBuffer {
			sendBuf = lowMemMeshMaxStreamSendBuffer
		}
	}

	stateDir := strings.TrimSpace(opts.StateDir)
	if stateDir == "" {
		stateDir = "mesh"
	}
	stateDir = filemanager.BasePath(ctx, os.ExpandEnv(stateDir))
	if abs, absErr := filepath.Abs(stateDir); absErr == nil {
		stateDir = abs
	}

	// Default DHT finder to disabled on low-memory builds to stay under iOS 50 MiB Jetsam,
	// while still honoring explicit user opt-in; enforce Consumer mode on mobile/low-memory builds.
	var enableDHT bool
	if opts.EnableDHT != nil {
		enableDHT = *opts.EnableDHT
	} else {
		enableDHT = !lowMem
	}
	exposeLocalPorts := opts.ExposeLocalPorts && !lowMem
	syncLowMemoryBackpressure()

	ep := &MeshEndpoint{
		Adapter:           endpoint.NewAdapter(MeshEndpointType, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
		ctx:               ctx,
		router:            router,
		outbounds:         service.FromContext[adapter.OutboundManager](ctx),
		dnsRouter:         service.FromContext[adapter.DNSRouter](ctx),
		dnsTransports:     service.FromContext[adapter.DNSTransportManager](ctx),
		history:           service.PtrFromContext[urltest.HistoryStorage](ctx),
		trafficMgr:        service.PtrFromContext[trafficcontrol.Manager](ctx),
		clashMode:         service.PtrFromContext[clashmode.Manager](ctx),
		boxLogger:         logger,
		slogLogger:        slog.Default().With(logging.KeyComponent, "endpoint/tsubasa-mesh", "tag", tag),
		networkMgr:        service.FromContext[adapter.NetworkManager](ctx),
		stateDir:          stateDir,
		transport:         transport,
		enableDHT:         enableDHT,
		exposeLocalPorts:  exposeLocalPorts,
		allowRemoteManage: opts.AllowRemoteManage,
		lowMemory:         lowMem,
		adapterAddr:       adapterAddr,
		adapterMTU:        uint32(adapterMTU),
		mtu:               mtu,
		paths:             paths,
		streamWindow:      streamWin,
		connWindow:        connWin,
		streamSendBuffer:  sendBuf,
		shares:            make(map[string]*meshInstance),
		exits:             make(map[*MeshExitOutbound]struct{}),
		remote:            newMeshRemoteState(),
	}
	ep.routeSnap.Store(&meshRouteSnapshot{})
	return ep, nil
}

func (e *MeshEndpoint) providerEnabled() bool {
	return !e.lowMemory && e.exposeLocalPorts
}

func (e *MeshEndpoint) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	switch stage {
	case adapter.StartStateInitialize:
		e.mu.Lock()
		e.lifecycleCtx, e.lifecycleStop = context.WithCancel(scope.Context())
		e.closed = false
		e.closedFlag.Store(false)
		e.mu.Unlock()
		registerActiveMeshEndpoint(e)
		scope.Add(e.Close)
		return nil
	case adapter.StartStateStart:
		return e.startPersistedNetworks()
	default:
		return nil
	}
}

func (e *MeshEndpoint) Close() error {
	unregisterActiveMeshEndpoint(e)

	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		return nil
	}
	e.closed = true
	e.closedFlag.Store(true)
	if e.lifecycleStop != nil {
		e.lifecycleStop()
	}
	instances := make([]*meshInstance, 0, len(e.shares)+1)
	if e.primary != nil {
		instances = append(instances, e.primary)
		e.primary = nil
	}
	for id, inst := range e.shares {
		instances = append(instances, inst)
		delete(e.shares, id)
	}
	e.mu.Unlock()

	e.closeProviderBridge()
	e.remote.closeAll()

	for _, inst := range instances {
		inst.cancel()
	}
	for _, inst := range instances {
		<-inst.done
	}
	e.bgWG.Wait()
	e.routeSnap.Store(&meshRouteSnapshot{})
	return nil
}

func (e *MeshEndpoint) InterfaceUpdated(_ context.Context) {
	snap := e.routeSnap.Load()
	if snap == nil {
		return
	}
	for _, inst := range snap.instances {
		inst.mesh.News().Tell()
	}
}

func (e *MeshEndpoint) registerExitOutbound(exitOb *MeshExitOutbound) {
	if exitOb == nil {
		return
	}
	e.mu.Lock()
	if e.exits == nil {
		e.exits = make(map[*MeshExitOutbound]struct{})
	}
	e.exits[exitOb] = struct{}{}
	e.mu.Unlock()
}

func (e *MeshEndpoint) unregisterExitOutbound(exitOb *MeshExitOutbound) {
	if exitOb == nil {
		return
	}
	e.mu.Lock()
	delete(e.exits, exitOb)
	e.mu.Unlock()
}

func (e *MeshEndpoint) OnMemoryPressure(level engine.MemoryPressureLevel) {
	if level < engine.MemoryPressureWarning {
		return
	}
	// Release idle remote-management HTTP pools and idle mesh exit sessions immediately.
	e.remote.closeAll()

	// Prune guest share instances whose invitation/grant has expired or been revoked.
	e.mu.Lock()
	var stale []*meshInstance
	for id, inst := range e.shares {
		st := inst.mesh.State()
		if st.Late {
			stale = append(stale, inst)
			delete(e.shares, id)
		}
	}
	exitList := make([]*MeshExitOutbound, 0, len(e.exits))
	for exitOb := range e.exits {
		exitList = append(exitList, exitOb)
	}
	e.mu.Unlock()

	for _, exitOb := range exitList {
		exitOb.CloseIdleConnections()
	}

	for _, inst := range stale {
		inst.cancel()
		<-inst.done
	}
	if len(stale) > 0 {
		e.refreshRouteSnapshot()
	}
}

func (e *MeshEndpoint) startPersistedNetworks() error {
	e.primaryOpMu.Lock()
	primaryDir := mesh.Dir(filepath.Join(e.stateDir, meshPrimaryDirName))
	if primaryDir.In() {
		if _, err := e.startInstance(meshPrimaryDirName, false, primaryDir); err != nil {
			e.primaryOpMu.Unlock()
			return fmt.Errorf("tsubasa-mesh[%s]: start primary mesh: %w", e.Tag(), err)
		}
	}
	e.primaryOpMu.Unlock()

	sharesRoot := filepath.Join(e.stateDir, meshSharesDirName)
	entries, err := os.ReadDir(sharesRoot)
	if err == nil {
		for _, entry := range entries {
			if !entry.IsDir() {
				continue
			}
			shareID := entry.Name()
			dir := mesh.Dir(filepath.Join(sharesRoot, shareID))
			if !dir.In() {
				continue
			}
			if _, startErr := e.startInstance(shareID, true, dir); startErr != nil {
				e.logWarn("skipping failed persisted mesh share",
					logging.KeyEvent, "mesh_share_start_failed",
					"share_id", shareID,
					logging.KeyErr, startErr,
				)
			}
		}
	}
	e.refreshRouteSnapshot()
	return nil
}

func (e *MeshEndpoint) startInstance(id string, isShare bool, dir mesh.Dir) (*meshInstance, error) {
	m, err := dir.Open(time.Now())
	if err != nil {
		return nil, err
	}

	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		return nil, net.ErrClosed
	}
	parentCtx := e.lifecycleCtx
	if parentCtx == nil {
		parentCtx = e.ctx
	}
	if parentCtx == nil {
		parentCtx = context.Background()
	}
	e.mu.Unlock()

	fecMaxGen := defaultFECMaxGen
	if e.lowMemory {
		fecMaxGen = lowMemDefaultFECMaxGen
	}
	ctrl := e.socketControl()
	var hop time.Duration
	if e.lowMemory {
		hop = -1
	}
	relayCfg := relay.Config{
		PSK:          relay.NoClients(),
		Win:          sizing.Window{Lo: 0, Hi: 0},
		MaxWire:      e.mtu,
		Policy:       sizing.Auto,
		FEC:          relay.FECConfig{Enabled: !e.lowMemory, MaxGen: fecMaxGen},
		Measure:      !e.lowMemory,
		Paths:        e.paths,
		Hop:          hop,
		Transport:    e.transport,
		Control:      ctrl,
		Users:        relay.NewUsers(),
		Streams:      true,
		StreamWindow: e.streamWindow,
		ConnWindow:   e.connWindow,
		Logger:       log.New(io.Discard, "", 0),
	}
	if e.lowMemory {
		relayCfg.StreamRoom = tsubasamemory.Room
	}

	x := relay.NewMesh(m, dir.Keep, relayCfg)
	x.Runs = "tsubasax-core " + engine.Version
	x.Outside = ctrl
	x.Taken = e.addressTakenChecker(id)
	x.Keeper = e.newRemoteKeeperHandler(id)
	if e.enableDHT {
		x.Find = &relay.Finder{
			Known: dir.Table(),
			Keep:  dir.KeepTable,
			Names: e.resolveFinderHost,
		}
	}
	if e.providerEnabled() {
		x.Adapter = relay.Adapter{
			Addr:  e.adapterAddr,
			MTU:   int(e.adapterMTU),
			Write: e.writeAdapterPacket,
		}
	} else {
		// Prevent upstream things.Finder.On from scanning local 0.0.0.0/:: ports in Consumer/low-memory mode.
		x.Things.Table = func() ([]procmatch.Flow, error) { return nil, nil }
	}

	instCtx, cancel := context.WithCancel(parentCtx)
	inst := &meshInstance{
		id:      id,
		isShare: isShare,
		dir:     dir,
		mesh:    x,
		cancel:  cancel,
		done:    make(chan struct{}),
	}

	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		cancel()
		close(inst.done)
		return nil, net.ErrClosed
	}
	if !isShare && e.primary != nil {
		e.mu.Unlock()
		cancel()
		close(inst.done)
		return nil, errMeshAlreadyJoined
	}
	if isShare {
		e.shares[id] = inst
	} else {
		e.primary = inst
	}
	e.bgWG.Add(1)
	e.mu.Unlock()

	go func() {
		defer close(inst.done)
		if runErr := x.RunAlone(instCtx); runErr != nil && instCtx.Err() == nil {
			e.logWarn("mesh instance exited unexpectedly",
				logging.KeyEvent, "mesh_instance_stopped",
				"network", id,
				logging.KeyErr, runErr,
			)
		}
	}()

	go func() {
		defer e.bgWG.Done()
		for {
			told := x.News().Next()
			e.refreshRouteSnapshot()
			select {
			case <-instCtx.Done():
				return
			case <-inst.done:
				return
			case <-told:
			}
		}
	}()

	e.refreshRouteSnapshot()
	e.logInfo("mesh instance started",
		logging.KeyEvent, "mesh_instance_started",
		"network", id,
		"is_share", isShare,
		"provider_mode", e.providerEnabled(),
		"enable_dht", e.enableDHT,
		"adapter_addr", e.adapterAddr.String(),
	)
	return inst, nil
}

func (e *MeshEndpoint) addressTakenChecker(selfID string) func(a netip.Addr, by mesh.ID) bool {
	return func(a netip.Addr, by mesh.ID) bool {
		snap := e.routeSnap.Load()
		if snap == nil {
			return false
		}
		if target, ok := snap.byNodeIP[a]; ok && target.inst.id != selfID && target.nodeID != by {
			return true
		}
		return false
	}
}

func (e *MeshEndpoint) refreshRouteSnapshot() {
	e.mu.Lock()
	instances := make([]*meshInstance, 0, len(e.shares)+1)
	if e.primary != nil {
		instances = append(instances, e.primary)
	}
	shareIDs := make([]string, 0, len(e.shares))
	for id := range e.shares {
		shareIDs = append(shareIDs, id)
	}
	slices.Sort(shareIDs)
	for _, id := range shareIDs {
		instances = append(instances, e.shares[id])
	}
	e.mu.Unlock()

	snap := &meshRouteSnapshot{
		instances:      instances,
		byDomain:       make(map[string]meshRouteTarget),
		byNodeIP:       make(map[netip.Addr]meshRouteTarget),
		byNodeLookup:   make(map[string]meshRouteTarget),
		byInstanceNode: make(map[string]map[string]meshRouteTarget, len(instances)),
	}
	var behindBuilder netipx.IPSetBuilder
	activeRemoteKeys := make(map[remoteClientKey]struct{})

	for _, inst := range instances {
		st := inst.mesh.State()
		instNodes := make(map[string]meshRouteTarget, len(st.Nodes)*2)
		snap.byInstanceNode[inst.id] = instNodes

		allowedBehind := make(map[netip.Prefix]struct{}, len(st.Inside))
		for _, pfx := range st.Inside {
			if pfx.Bits() != pfx.Addr().BitLen() {
				allowedBehind[pfx] = struct{}{}
			} else if _, isNode := inst.mesh.Inside(pfx.Addr()); !isNode {
				allowedBehind[pfx] = struct{}{}
			}
		}

		// Index active link RTTs from self for choosing fastest node when multiple advertise a prefix.
		rttByNode := make(map[mesh.ID]time.Duration)
		for _, n := range st.Nodes {
			if n.ID == st.Self {
				for _, l := range n.Said.Links {
					rttByNode[l.To] = l.RTT
				}
				break
			}
		}

		for _, n := range st.Nodes {
			if n.Cert.Can&(mesh.Revoked|mesh.Invited) != 0 {
				continue
			}
			isSelf := n.ID == st.Self
			nameLower := strings.ToLower(n.Cert.Name)
			idLower := strings.ToLower(n.ID.String())
			target := meshRouteTarget{
				inst:   inst,
				nodeID: n.ID,
				name:   nameLower,
				ip:     n.In,
				isSelf: isSelf,
			}
			activeRemoteKeys[remoteClientKey{networkID: inst.id, nodeID: n.ID}] = struct{}{}
			if nameLower != "" {
				if _, exists := instNodes[nameLower]; !exists {
					instNodes[nameLower] = target
				}
				if _, exists := snap.byNodeLookup[nameLower]; !exists {
					snap.byNodeLookup[nameLower] = target
				}
			}
			if idLower != "" {
				if _, exists := instNodes[idLower]; !exists {
					instNodes[idLower] = target
				}
				if _, exists := snap.byNodeLookup[idLower]; !exists {
					snap.byNodeLookup[idLower] = target
				}
			}
			if !n.In.IsValid() {
				continue
			}
			if _, exists := snap.byDomain[nameLower]; !exists {
				snap.byDomain[nameLower] = target
			}
			if _, exists := snap.byNodeIP[n.In]; !exists {
				snap.byNodeIP[n.In] = target
			}
			if !isSelf {
				for _, pfx := range n.Cert.Behind {
					if _, allowed := allowedBehind[pfx]; !allowed {
						continue
					}
					behindBuilder.AddPrefix(pfx)
					snap.behindPrefixes = append(snap.behindPrefixes, meshBehindRoute{
						inst:   inst,
						nodeID: n.ID,
						prefix: pfx,
						rtt:    rttByNode[n.ID],
					})
				}
			}
		}
	}

	// Prefer longest prefix match first, then lowest measured RTT.
	slices.SortFunc(snap.behindPrefixes, func(a, b meshBehindRoute) int {
		if c := cmp.Compare(b.prefix.Bits(), a.prefix.Bits()); c != 0 {
			return c
		}
		aRTT, bRTT := a.rtt, b.rtt
		if aRTT <= 0 {
			aRTT = time.Hour
		}
		if bRTT <= 0 {
			bRTT = time.Hour
		}
		return cmp.Compare(aRTT, bRTT)
	})
	if len(snap.behindPrefixes) > 0 {
		if ipSet, err := behindBuilder.IPSet(); err == nil {
			snap.behindIPSet = ipSet
		}
	}

	e.routeSnap.Store(snap)
	if e.remote != nil {
		e.remote.pruneStaleClients(activeRemoteKeys)
	}
}

func normalizeMeshInternalLabel(domain string) (string, bool) {
	d := strings.TrimSuffix(strings.TrimSpace(domain), ".")
	if len(d) <= len(meshInternalSuffix) || !strings.EqualFold(d[len(d)-len(meshInternalSuffix):], meshInternalSuffix) {
		return "", false
	}
	rawLabel := d[:len(d)-len(meshInternalSuffix)]
	if rawLabel == "" || strings.Contains(rawLabel, ".") {
		return "", false
	}
	return strings.ToLower(rawLabel), true
}

func (e *MeshEndpoint) LookupDomainIP(domain string) (netip.Addr, bool) {
	label, ok := normalizeMeshInternalLabel(domain)
	if !ok {
		return netip.Addr{}, false
	}
	snap := e.routeSnap.Load()
	if snap == nil {
		return netip.Addr{}, false
	}
	target, found := snap.byDomain[label]
	if !found || !target.ip.IsValid() {
		return netip.Addr{}, false
	}
	return target.ip, true
}

func (e *MeshEndpoint) HasDNSDomain(domain string) bool {
	d := strings.TrimSuffix(strings.TrimSpace(domain), ".")
	return len(d) >= len(meshInternalSuffix) && strings.EqualFold(d[len(d)-len(meshInternalSuffix):], meshInternalSuffix)
}

func (e *MeshEndpoint) PreferredDomain(_ *adapter.InboundContext, domain string) bool {
	label, ok := normalizeMeshInternalLabel(domain)
	if !ok {
		return false
	}
	snap := e.routeSnap.Load()
	if snap == nil {
		return false
	}
	_, found := snap.byDomain[label]
	return found
}

func (e *MeshEndpoint) PreferredAddress(_ *adapter.InboundContext, address netip.Addr) bool {
	return e.matchesPreferredAddr(address)
}

func (e *MeshEndpoint) matchesPreferredAddr(address netip.Addr) bool {
	if !address.IsValid() {
		return false
	}
	addr := address.Unmap()
	snap := e.routeSnap.Load()
	if snap == nil {
		return false
	}
	if _, ok := snap.byNodeIP[addr]; ok {
		return true
	}
	return snap.behindIPSet != nil && snap.behindIPSet.Contains(addr)
}

func (e *MeshEndpoint) matchesRemotePreferredAddr(address netip.Addr) bool {
	if !address.IsValid() {
		return false
	}
	addr := address.Unmap()
	snap := e.routeSnap.Load()
	if snap == nil {
		return false
	}
	if target, ok := snap.byNodeIP[addr]; ok {
		return !target.isSelf
	}
	return snap.behindIPSet != nil && snap.behindIPSet.Contains(addr)
}

func (e *MeshEndpoint) resolveDestination(destination M.Socksaddr) (meshRouteTarget, string, error) {
	snap := e.routeSnap.Load()
	if snap == nil || len(snap.instances) == 0 {
		return meshRouteTarget{}, "", errors.New("tsubasa-mesh: no active mesh network")
	}

	if destination.IsDomain() {
		label, ok := normalizeMeshInternalLabel(destination.Fqdn)
		if !ok {
			return meshRouteTarget{}, "", fmt.Errorf("tsubasa-mesh: unsupported domain %q", destination.Fqdn)
		}
		target, found := snap.byDomain[label]
		if !found {
			return meshRouteTarget{}, "", fmt.Errorf("tsubasa-mesh: unknown mesh node %q", label)
		}
		return target, ":" + strconv.Itoa(int(destination.Port)), nil
	}

	addr := destination.Addr.Unmap()
	if target, ok := snap.byNodeIP[addr]; ok {
		return target, ":" + strconv.Itoa(int(destination.Port)), nil
	}
	for _, behind := range snap.behindPrefixes {
		if behind.prefix.Contains(addr) {
			return meshRouteTarget{
				inst:   behind.inst,
				nodeID: behind.nodeID,
			}, netip.AddrPortFrom(addr, destination.Port).String(), nil
		}
	}
	return meshRouteTarget{}, "", fmt.Errorf("tsubasa-mesh: destination %s is not in any active mesh", destination.AddrString())
}

func (e *MeshEndpoint) dialSelfLocal(ctx context.Context, network string, port uint16) (net.Conn, error) {
	if !e.providerEnabled() {
		return nil, errMeshSelfServiceDisabled
	}
	localTarget, err := e.resolveExposedLocalTarget(ctx, network, port)
	if err != nil {
		return nil, err
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, network, localTarget.String())
}

func (e *MeshEndpoint) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	target, what, err := e.resolveDestination(destination)
	if err != nil {
		return nil, err
	}
	netName := N.NetworkName(network)
	if target.isSelf {
		return e.dialSelfLocal(ctx, netName, destination.Port)
	}
	switch netName {
	case N.NetworkTCP:
		return target.inst.mesh.Dial(ctx, target.nodeID, "tcp", what)
	case N.NetworkUDP:
		return target.inst.mesh.Dial(ctx, target.nodeID, "udp", what)
	default:
		return nil, fmt.Errorf("tsubasa-mesh: unsupported network %q", network)
	}
}

func (e *MeshEndpoint) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	target, what, err := e.resolveDestination(destination)
	if err != nil {
		return nil, err
	}
	var conn net.Conn
	if target.isSelf {
		conn, err = e.dialSelfLocal(ctx, N.NetworkUDP, destination.Port)
	} else {
		conn, err = target.inst.mesh.Dial(ctx, target.nodeID, "udp", what)
	}
	if err != nil {
		return nil, err
	}
	remoteAddr := destination.UDPAddr()
	if remoteAddr == nil || len(remoteAddr.IP) == 0 {
		if target.ip.IsValid() {
			remoteAddr = &net.UDPAddr{IP: target.ip.AsSlice(), Port: int(destination.Port)}
		} else if ip, ok := e.LookupDomainIP(destination.Fqdn); ok {
			remoteAddr = &net.UDPAddr{IP: ip.AsSlice(), Port: int(destination.Port)}
		}
	}
	return newMeshPacketConn(conn, remoteAddr), nil
}

// FlowOutbound implementation for Desktop Provider mode (disabled in low-memory / Consumer mode).

func (e *MeshEndpoint) PreMatchFlow(_ string, destination netip.Addr) adapter.PreMatchAction {
	if !e.providerEnabled() {
		return adapter.PreMatchContinue
	}
	if !destination.IsValid() {
		return adapter.PreMatchFlow
	}
	// Route self inside IP through L4 DialContext/ListenPacket rather than L3 FromHere,
	// because upstream relay.Mesh.Has only matches remote peers and behind prefixes.
	if e.matchesRemotePreferredAddr(destination) {
		return adapter.PreMatchFlow
	}
	return adapter.PreMatchContinue
}

func (e *MeshEndpoint) PortAddresses() (netip.Addr, netip.Addr) {
	if !e.providerEnabled() {
		return netip.Addr{}, netip.Addr{}
	}
	return e.adapterAddr, netip.Addr{}
}

func (e *MeshEndpoint) PortMTU() uint32 {
	return e.adapterMTU
}

func (e *MeshEndpoint) JudgeFlow(network uint8, source netip.AddrPort, destination netip.AddrPort, firstPacket []byte) tun.FlowVerdict {
	if !e.providerEnabled() {
		return tun.FlowVerdict{Action: tun.ActionDrop}
	}
	if destination.Addr() == e.adapterAddr {
		return tun.FlowVerdict{Action: tun.ActionAccept}
	}
	if e.router != nil {
		return adapter.JudgeFlow(e.router, adapter.InboundContext{Inbound: e.Tag(), InboundType: e.Type()}, network, source, destination, firstPacket)
	}
	return tun.FlowVerdict{Action: tun.ActionAccept}
}

func (e *MeshEndpoint) AttachReturn(returnPath tun.Return) error {
	if returnPath == nil {
		return errors.New("tsubasa-mesh: return path must not be nil")
	}
	newState := &meshReturnState{
		returnPath: returnPath,
		headroom:   returnPath.ReturnHeadroom(),
	}
	for {
		current := e.returnState.Load()
		if current != nil {
			if current.returnPath == returnPath {
				return nil
			}
			return errors.New("tsubasa-mesh: return path already attached")
		}
		if e.returnState.CompareAndSwap(nil, newState) {
			return nil
		}
	}
}

func (e *MeshEndpoint) DetachReturn(returnPath tun.Return) error {
	current := e.returnState.Load()
	if current != nil && current.returnPath == returnPath {
		e.returnState.CompareAndSwap(current, nil)
	}
	return nil
}

func (e *MeshEndpoint) WritePackets(packets [][]byte) error {
	if !e.providerEnabled() {
		return errors.New("tsubasa-mesh: provider mode is disabled")
	}
	snap := e.routeSnap.Load()
	if snap == nil || len(snap.instances) == 0 {
		return errors.New("tsubasa-mesh: no active mesh network")
	}

	var unmatched [][]byte
	for _, pkt := range packets {
		if len(pkt) == 0 {
			continue
		}
		handled := false
		var fallback *meshInstance
		for _, inst := range snap.instances {
			is, may := inst.mesh.Has(pkt)
			if is && may {
				handled = inst.mesh.FromHere(pkt)
				if handled {
					break
				}
			} else if is && fallback == nil {
				fallback = inst
			}
		}
		if !handled && fallback != nil {
			handled = fallback.mesh.FromHere(pkt)
		}
		if !handled {
			unmatched = append(unmatched, pkt)
		}
	}

	if len(unmatched) == 0 {
		return nil
	}
	state := e.returnState.Load()
	if state == nil || state.returnPath == nil {
		return nil
	}
	var replies [][]byte
	for _, pkt := range unmatched {
		if reply, ok := tun.BuildUnreachable(pkt, e.adapterAddr, state.headroom); ok {
			replies = append(replies, reply)
		}
	}
	if len(replies) > 0 {
		state.returnPath.ReturnPackets(replies)
	}
	return nil
}

func (e *MeshEndpoint) writeAdapterPacket(pkt []byte) error {
	if len(pkt) == 0 {
		return nil
	}
	if state := e.returnState.Load(); state != nil && state.returnPath != nil {
		need := state.headroom + len(pkt)
		var bufPtr *[]byte
		if pooled, ok := e.adapterBufPol.Get().(*[]byte); ok && pooled != nil && cap(*pooled) >= need {
			bufPtr = pooled
		} else {
			b := make([]byte, need)
			bufPtr = &b
		}
		buf := (*bufPtr)[:need]
		clear(buf[:state.headroom])
		copy(buf[state.headroom:], pkt)
		unconsumed := state.returnPath.ReturnPackets([][]byte{buf})
		if cap(*bufPtr) <= maxPooledAdapterPkt {
			e.adapterBufPol.Put(bufPtr)
		}
		if len(unconsumed) == 0 {
			return nil
		}
	}
	// sing-tun forwardReturn.ReturnPackets returns unconsumed packets for unsolicited inbound
	// flows (and system_proxy mode has no TUN returnPath); handle them via the Desktop Provider
	// host-side netstack bridge, which enforces non-loopback listener & PID isolation.
	if bridge := e.ensureProviderBridge(); bridge != nil {
		bridge.Inject(pkt)
	}
	return nil
}

func (e *MeshEndpoint) ensureProviderBridge() *netstack.Engine {
	if !e.providerEnabled() || e.closedFlag.Load() {
		return nil
	}
	e.providerMu.Lock()
	defer e.providerMu.Unlock()
	if e.providerEngine != nil {
		return e.providerEngine
	}
	if e.closedFlag.Load() {
		return nil
	}
	e.mu.Lock()
	parentCtx := e.lifecycleCtx
	e.mu.Unlock()
	if parentCtx == nil {
		parentCtx = e.ctx
	}
	if parentCtx == nil {
		parentCtx = context.Background()
	}

	eng, err := netstack.New(e.adapterMTU, providerLocalDialer{ep: e}, func(pkt []byte) error {
		return e.WritePackets([][]byte{slices.Clone(pkt)})
	})
	if err != nil {
		e.logWarn("failed to initialize desktop provider bridge",
			logging.KeyEvent, "mesh_provider_bridge_failed",
			logging.KeyErr, err,
		)
		return nil
	}
	ctx, cancel := context.WithCancel(parentCtx)
	done := make(chan struct{})
	e.providerEngine = eng
	e.providerCancel = cancel
	e.providerDone = done
	go func() {
		defer close(done)
		eng.Run(ctx)
	}()
	e.logInfo("desktop provider inbound bridge started",
		logging.KeyEvent, "mesh_provider_bridge_started",
		"adapter_addr", e.adapterAddr.String(),
		"adapter_mtu", e.adapterMTU,
	)
	return eng
}

func (e *MeshEndpoint) closeProviderBridge() {
	e.providerMu.Lock()
	eng := e.providerEngine
	cancel := e.providerCancel
	done := e.providerDone
	e.providerEngine = nil
	e.providerCancel = nil
	e.providerDone = nil
	e.providerMu.Unlock()

	if cancel != nil {
		cancel()
	}
	if eng != nil {
		eng.Close()
	}
	if done != nil {
		<-done
		e.logInfo("desktop provider inbound bridge stopped",
			logging.KeyEvent, "mesh_provider_bridge_stopped",
		)
	}
}

type providerLocalDialer struct {
	ep *MeshEndpoint
}

func (d providerLocalDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	ap, err := netip.ParseAddrPort(addr)
	if err != nil {
		return nil, err
	}
	netName := N.NetworkName(network)
	target, err := d.ep.resolveExposedLocalTarget(ctx, netName, ap.Port())
	if err != nil {
		return nil, err
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, netName, target.String())
}

func (e *MeshEndpoint) resolveExposedLocalTarget(ctx context.Context, network string, port uint16) (netip.AddrPort, error) {
	if network != N.NetworkTCP && network != N.NetworkUDP {
		e.logWarn("rejected desktop provider inbound connection",
			logging.KeyEvent, "mesh_provider_inbound_rejected",
			"network", network,
			"port", port,
			"reason", "unsupported_network",
		)
		return netip.AddrPort{}, fmt.Errorf("tsubasa-mesh: unsupported provider network %q", network)
	}
	byPort, err := e.listeners.getPortTable(ctx, network)
	if err != nil {
		e.logWarn("failed to inspect local listeners for desktop provider",
			logging.KeyEvent, "mesh_provider_inbound_rejected",
			"network", network,
			"port", port,
			"reason", "listener_lookup_failed",
			logging.KeyErr, err,
		)
		return netip.AddrPort{}, err
	}
	rows := byPort[port]

	selfPID := int64(os.Getpid())
	var (
		v6Fallback      netip.AddrPort
		sawSelfPID      bool
		sawLoopbackOnly bool
	)
	for _, r := range rows {
		if selfPID > 0 && int64(r.Process.PID) == selfPID {
			sawSelfPID = true
			continue
		}
		at := r.LocalIP.Unmap()
		switch {
		case at == e.adapterAddr:
			target := netip.AddrPortFrom(e.adapterAddr, port)
			e.logDebug("allowed desktop provider inbound connection",
				logging.KeyEvent, "mesh_provider_inbound_allowed",
				"network", network,
				"port", port,
				"target", target.String(),
			)
			return target, nil
		case at.IsUnspecified() && at.Is4():
			target := netip.AddrPortFrom(netip.AddrFrom4([4]byte{127, 0, 0, 1}), port)
			e.logDebug("allowed desktop provider inbound connection",
				logging.KeyEvent, "mesh_provider_inbound_allowed",
				"network", network,
				"port", port,
				"target", target.String(),
			)
			return target, nil
		case at.IsUnspecified() && at.Is6():
			v6Fallback = netip.AddrPortFrom(netip.IPv6Loopback(), port)
		case at.IsLoopback():
			sawLoopbackOnly = true
		}
	}
	if v6Fallback.IsValid() {
		e.logDebug("allowed desktop provider inbound connection",
			logging.KeyEvent, "mesh_provider_inbound_allowed",
			"network", network,
			"port", port,
			"target", v6Fallback.String(),
		)
		return v6Fallback, nil
	}
	reason := "port_not_exposed"
	switch {
	case sawSelfPID:
		reason = "self_pid_listener"
	case sawLoopbackOnly:
		reason = "loopback_only_listener"
	}
	e.logWarn("rejected desktop provider inbound connection",
		logging.KeyEvent, "mesh_provider_inbound_rejected",
		"network", network,
		"port", port,
		"reason", reason,
	)
	return netip.AddrPort{}, errMeshPortNotExposed
}

func (c *localListenerCache) getPortTable(ctx context.Context, network string) (map[uint16][]procmatch.Flow, error) {
	now := time.Now()
	c.mu.RLock()
	var snap localListenerSnapshot
	if network == N.NetworkTCP {
		snap = c.tcp
	} else {
		snap = c.udp
	}
	c.mu.RUnlock()
	if snap.byPort != nil && now.Sub(snap.updatedAt) < listenerCacheTTL {
		return snap.byPort, nil
	}

	val, err, _ := c.sf.Do(network, func() (any, error) {
		var (
			rows []procmatch.Flow
			err  error
		)
		if network == N.NetworkTCP {
			rows, err = procmatch.Listening()
		} else {
			rows, err = c.listLocalUDPListeners(ctx)
		}
		if err != nil {
			return nil, err
		}
		indexed := make(map[uint16][]procmatch.Flow, len(rows))
		for _, r := range rows {
			indexed[r.LocalPort] = append(indexed[r.LocalPort], r)
		}
		refreshed := localListenerSnapshot{
			byPort:    indexed,
			updatedAt: time.Now(),
		}
		c.mu.Lock()
		if network == N.NetworkTCP {
			c.tcp = refreshed
		} else {
			c.udp = refreshed
		}
		c.mu.Unlock()
		return indexed, nil
	})
	if err != nil {
		return nil, err
	}
	return val.(map[uint16][]procmatch.Flow), nil
}

func (c *localListenerCache) listLocalUDPListeners(ctx context.Context) ([]procmatch.Flow, error) {
	if procmatch.Supported() {
		c.udpMatcherMu.Lock()
		if c.udpMatcher == nil {
			c.udpMatcher = procmatch.New()
		}
		tbl, err := c.udpMatcher.Read()
		if err != nil {
			c.udpMatcherMu.Unlock()
			return nil, err
		}
		all := tbl.All()
		c.udpMatcherMu.Unlock()
		out := make([]procmatch.Flow, 0, len(all))
		for _, f := range all {
			if f.Proto == procmatch.UDP {
				out = append(out, f)
			}
		}
		return out, nil
	}
	if runtime.GOOS == "darwin" {
		// Detach single-caller cancellation so one aborted dial cannot fail coalesced singleflight waiters.
		cmdCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), lsofCommandTimeout)
		defer cancel()
		out, err := exec.CommandContext(cmdCtx, "/usr/sbin/lsof", "-nP", "-iUDP", "-F", "pcn").Output()
		if err != nil && len(out) == 0 {
			return nil, err
		}
		return parseDarwinLsofUDP(string(out)), nil
	}
	return nil, errMeshPortNotExposed
}

func parseDarwinLsofUDP(raw string) []procmatch.Flow {
	var (
		flows []procmatch.Flow
		proc  procmatch.Process
	)
	for line := range strings.SplitSeq(raw, "\n") {
		line = strings.TrimRight(line, "\r")
		if line == "" {
			continue
		}
		field := line[1:]
		switch line[0] {
		case 'p':
			pid, _ := strconv.ParseUint(field, 10, 32)
			proc.PID = uint32(pid)
		case 'c':
			proc.Name = strings.ToLower(field)
		case 'n':
			// Connected UDP sockets appear as "local->remote"; only inspect listening sockets.
			if strings.Contains(field, "->") {
				continue
			}
			host, portStr, ok := cutLsofHostPort(field)
			if !ok {
				continue
			}
			port, err := strconv.ParseUint(portStr, 10, 16)
			if err != nil {
				continue
			}
			at := netip.IPv4Unspecified()
			if host != "*" {
				host, _, _ = strings.Cut(strings.TrimPrefix(host, "["), "%")
				at, err = netip.ParseAddr(host)
				if err != nil {
					continue
				}
			}
			flows = append(flows, procmatch.Flow{
				Proto:     procmatch.UDP,
				LocalIP:   at,
				LocalPort: uint16(port),
				Listening: true,
				Process:   proc,
			})
		}
	}
	return flows
}

func cutLsofHostPort(field string) (host, port string, ok bool) {
	if strings.HasPrefix(field, "[") {
		h, p, found := strings.Cut(field, "]:")
		return h, p, found
	}
	return strings.Cut(field, ":")
}

// Control & Exit helpers exposed to mesh_control.go and mesh_exit.go.

func (e *MeshEndpoint) CreateNetwork(name, can string) (ownerKey, networkID, nodeName string, selfID string, err error) {
	e.primaryOpMu.Lock()
	defer e.primaryOpMu.Unlock()

	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		return "", "", "", "", net.ErrClosed
	}
	if e.primary != nil {
		e.mu.Unlock()
		return "", "", "", "", errMeshAlreadyJoined
	}
	e.mu.Unlock()

	nodeName = strings.TrimSpace(name)
	if nodeName == "" {
		nodeName = defaultMeshNodeName()
	}
	if nameErr := profile.ValidateMeshNodeName(nodeName); nameErr != nil {
		return "", "", "", "", newInvalidMeshNodeNameError(nodeName)
	}
	rights := mesh.Own
	if trimmedCan := strings.TrimSpace(can); trimmedCan != "" {
		parsed, parseErr := mesh.ParseRights(trimmedCan)
		if parseErr != nil {
			return "", "", "", "", parseErr
		}
		rights = parsed
	}

	dir := mesh.Dir(filepath.Join(e.stateDir, meshPrimaryDirName))
	owner, err := dir.Found(nodeName, rights, time.Now())
	if err != nil {
		if isMeshAlreadyJoinedDirError(err) {
			return "", "", "", "", errMeshAlreadyJoined
		}
		if isMeshIOError(err) {
			return "", "", "", "", fmt.Errorf("%w: %w", errMeshIO, err)
		}
		return "", "", "", "", err
	}

	inst, err := e.startInstance(meshPrimaryDirName, false, dir)
	if err != nil {
		_ = e.removeSubdir(meshPrimaryDirName)
		if isMeshIOError(err) {
			return "", "", "", "", fmt.Errorf("%w: %w", errMeshIO, err)
		}
		return "", "", "", "", err
	}
	st := inst.mesh.State()
	return owner.String(), owner.Net().String(), nodeName, st.Self.String(), nil
}

func (e *MeshEndpoint) Join(line, name string) (kind, id, nodeName string, err error) {
	trimmedLine := strings.TrimSpace(line)
	if trimmedLine == "" {
		return "", "", "", errMeshInvalidJoinLine
	}
	nodeName = strings.TrimSpace(name)
	if nodeName == "" {
		nodeName = defaultMeshNodeName()
	}
	if nameErr := profile.ValidateMeshNodeName(nodeName); nameErr != nil {
		return "", "", "", newInvalidMeshNodeNameError(nodeName)
	}

	isShare := mesh.IsShare(trimmedLine)
	if !isShare {
		e.primaryOpMu.Lock()
		defer e.primaryOpMu.Unlock()

		e.mu.Lock()
		if e.closed {
			e.mu.Unlock()
			return "", "", "", net.ErrClosed
		}
		if e.primary != nil {
			e.mu.Unlock()
			return "", "", "", errMeshAlreadyJoined
		}
		e.mu.Unlock()

		dir := mesh.Dir(filepath.Join(e.stateDir, meshPrimaryDirName))
		if joinErr := dir.Join(trimmedLine, nodeName); joinErr != nil {
			if isMeshAlreadyJoinedDirError(joinErr) {
				return "", "", "", errMeshAlreadyJoined
			}
			if isMeshIOError(joinErr) {
				return "", "", "", fmt.Errorf("%w: %w", errMeshIO, joinErr)
			}
			return "", "", "", errMeshInvalidJoinLine
		}
		if _, startErr := e.startInstance(meshPrimaryDirName, false, dir); startErr != nil {
			_ = e.removeSubdir(meshPrimaryDirName)
			if isMeshIOError(startErr) {
				return "", "", "", fmt.Errorf("%w: %w", errMeshIO, startErr)
			}
			return "", "", "", startErr
		}
		return meshPrimaryDirName, meshPrimaryDirName, nodeName, nil
	}

	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		return "", "", "", net.ErrClosed
	}
	e.mu.Unlock()

	shareID, err := generateShareID()
	if err != nil {
		return "", "", "", fmt.Errorf("%w: %w", errMeshIO, err)
	}
	shareRel := filepath.Join(meshSharesDirName, shareID)
	dir := mesh.Dir(filepath.Join(e.stateDir, shareRel))
	if joinErr := dir.Join(trimmedLine, nodeName); joinErr != nil {
		_ = e.removeSubdir(shareRel)
		if isMeshIOError(joinErr) {
			return "", "", "", fmt.Errorf("%w: %w", errMeshIO, joinErr)
		}
		return "", "", "", errMeshInvalidShareLine
	}
	if _, startErr := e.startInstance(shareID, true, dir); startErr != nil {
		_ = e.removeSubdir(shareRel)
		if isMeshIOError(startErr) {
			return "", "", "", fmt.Errorf("%w: %w", errMeshIO, startErr)
		}
		return "", "", "", startErr
	}
	return "share", shareID, nodeName, nil
}

func (e *MeshEndpoint) Leave(id string) error {
	targetID := strings.TrimSpace(id)
	if targetID == "" {
		targetID = meshPrimaryDirName
	}
	if targetID == meshPrimaryDirName {
		e.primaryOpMu.Lock()
		defer e.primaryOpMu.Unlock()
	}

	e.mu.Lock()
	var inst *meshInstance
	if targetID == meshPrimaryDirName {
		inst = e.primary
		e.primary = nil
	} else {
		inst = e.shares[targetID]
		delete(e.shares, targetID)
	}
	e.mu.Unlock()

	if inst == nil {
		return fmt.Errorf("%w: %q", errMeshNetworkNotFound, targetID)
	}
	e.remote.evictNetwork(targetID)
	inst.cancel()
	<-inst.done
	rel := meshPrimaryDirName
	if inst.isShare {
		rel = filepath.Join(meshSharesDirName, inst.id)
	}
	if err := e.removeSubdir(rel); err != nil {
		return fmt.Errorf("%w: remove mesh state directory: %w", errMeshIO, err)
	}
	e.refreshRouteSnapshot()
	return nil
}

func (e *MeshEndpoint) removeSubdir(rel string) error {
	root, err := os.OpenRoot(e.stateDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	defer func() { _ = root.Close() }()
	return root.RemoveAll(rel)
}

func (e *MeshEndpoint) primaryInstance() (*meshInstance, error) {
	e.mu.Lock()
	inst := e.primary
	e.mu.Unlock()
	if inst == nil {
		return nil, errMeshNotJoined
	}
	return inst, nil
}

func (e *MeshEndpoint) findNodeInInstances(who, networkFilter string) (*meshInstance, mesh.ID, error) {
	snap := e.routeSnap.Load()
	if snap == nil || len(snap.instances) == 0 {
		return nil, mesh.ID{}, errMeshNotJoined
	}
	target := strings.ToLower(strings.TrimSpace(who))
	target = strings.TrimSuffix(target, meshInternalSuffix)
	if target == "" {
		return nil, mesh.ID{}, errors.New("node name or id must not be empty")
	}
	if filter := strings.TrimSpace(networkFilter); filter != "" {
		if instMap, ok := snap.byInstanceNode[filter]; ok {
			if found, exists := instMap[target]; exists {
				return found.inst, found.nodeID, nil
			}
		}
		return nil, mesh.ID{}, fmt.Errorf("mesh node %q not found", who)
	}
	if found, exists := snap.byNodeLookup[target]; exists {
		return found.inst, found.nodeID, nil
	}
	return nil, mesh.ID{}, fmt.Errorf("mesh node %q not found", who)
}

func (e *MeshEndpoint) OpenExit(exitNode, viaNode string, app relay.PacketIO) (*relay.NodeExit, bool, error) {
	inst, exitID, err := e.findNodeInInstances(exitNode, "")
	if err != nil {
		return nil, false, err
	}
	var viaID mesh.ID
	if trimmedVia := strings.TrimSpace(viaNode); trimmedVia != "" {
		viaInst, resolvedVia, viaErr := e.findNodeInInstances(trimmedVia, inst.id)
		if viaErr != nil || viaInst != inst {
			return nil, false, fmt.Errorf("mesh via node %q not found in same network", viaNode)
		}
		viaID = resolvedVia
	}
	exit, err := inst.mesh.Exit(exitID, viaID, app)
	if err != nil {
		return nil, false, err
	}
	return exit, viaID != (mesh.ID{}), nil
}

func (e *MeshEndpoint) socketControl() func(network, address string, c syscallRawConn) error {
	if e.networkMgr == nil {
		return nil
	}
	protectFn := e.networkMgr.ProtectFunc()
	var autoDetectFn func(network, address string, conn syscallRawConn) error
	if e.networkMgr.AutoDetectInterface() {
		autoDetectFn = e.networkMgr.AutoDetectInterfaceFunc()
	}
	if protectFn == nil && autoDetectFn == nil {
		return nil
	}
	return func(network, address string, c syscallRawConn) error {
		if protectFn != nil {
			if err := protectFn(network, address, c); err != nil {
				return err
			}
		}
		if autoDetectFn != nil {
			if err := autoDetectFn(network, address, c); err != nil {
				return err
			}
		}
		return nil
	}
}

func (e *MeshEndpoint) logInfo(msg string, args ...any) {
	if e.boxLogger != nil {
		e.boxLogger.Info(formatBoxLogMessage(msg, args))
		return
	}
	if e.slogLogger != nil {
		e.slogLogger.Info(msg, args...)
	}
}

func (e *MeshEndpoint) logDebug(msg string, args ...any) {
	if e.boxLogger != nil {
		e.boxLogger.Debug(formatBoxLogMessage(msg, args))
		return
	}
	if e.slogLogger != nil {
		e.slogLogger.Debug(msg, args...)
	}
}

func (e *MeshEndpoint) logWarn(msg string, args ...any) {
	if e.boxLogger != nil {
		e.boxLogger.Warn(formatBoxLogMessage(msg, args))
		return
	}
	if e.slogLogger != nil {
		e.slogLogger.Warn(msg, args...)
	}
}

func (e *MeshEndpoint) resolveFinderHost(ctx context.Context, host string) ([]netip.Addr, error) {
	trimmed := strings.TrimSpace(host)
	if trimmed == "" {
		return nil, errors.New("tsubasa-mesh: empty DHT bootstrap host")
	}
	if ip, err := netip.ParseAddr(trimmed); err == nil {
		filtered := e.filterFinderAddrs([]netip.Addr{ip})
		if len(filtered) == 0 {
			err = fmt.Errorf("tsubasa-mesh: DHT bootstrap literal %q filtered out as unusable or fakeip", trimmed)
			e.logWarn("failed to resolve mesh DHT bootstrap host",
				logging.KeyEvent, "mesh_dht_dns_failed",
				"host", trimmed,
				logging.KeyErr, err,
			)
			return nil, err
		}
		e.logDebug("resolved mesh DHT bootstrap host",
			logging.KeyEvent, "mesh_dht_dns_resolved",
			"host", trimmed,
			"transport", "literal",
			"count", len(filtered),
		)
		return filtered, nil
	}

	var lastErr error
	candidates := e.finderDNSTransports()
	for idx, tr := range candidates {
		if ctx.Err() != nil {
			lastErr = ctx.Err()
			break
		}
		hasFallback := idx < len(candidates)-1
		attemptCtx, cancel := finderAttemptContext(ctx, hasFallback)
		addrs, err := e.dnsRouter.Lookup(attemptCtx, trimmed, adapter.DNSQueryOptions{
			Transport:             tr,
			DisableReverseMapping: true,
		})
		cancel()
		if err != nil {
			lastErr = err
			continue
		}
		filtered := e.filterFinderAddrs(addrs)
		if len(filtered) > 0 {
			e.logDebug("resolved mesh DHT bootstrap host",
				logging.KeyEvent, "mesh_dht_dns_resolved",
				"host", trimmed,
				"transport", tr.Tag(),
				"transport_type", tr.Type(),
				"count", len(filtered),
			)
			return filtered, nil
		}
		lastErr = fmt.Errorf("tsubasa-mesh: dns transport %q returned no usable addresses for %q", tr.Tag(), trimmed)
	}

	if ctx.Err() == nil {
		lookupFn := e.systemResolver
		if lookupFn == nil {
			lookupFn = net.DefaultResolver.LookupNetIP
		}
		addrs, err := lookupFn(ctx, "ip", trimmed)
		if err == nil {
			filtered := e.filterFinderAddrs(addrs)
			if len(filtered) > 0 {
				e.logDebug("resolved mesh DHT bootstrap host",
					logging.KeyEvent, "mesh_dht_dns_resolved",
					"host", trimmed,
					"transport", "system",
					"count", len(filtered),
				)
				return filtered, nil
			}
			lastErr = fmt.Errorf("tsubasa-mesh: system resolver returned no usable addresses for %q", trimmed)
		} else {
			lastErr = err
		}
	}

	if lastErr == nil {
		lastErr = ctx.Err()
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("tsubasa-mesh: no usable addresses resolved for %q", trimmed)
	}
	e.logWarn("failed to resolve mesh DHT bootstrap host",
		logging.KeyEvent, "mesh_dht_dns_failed",
		"host", trimmed,
		logging.KeyErr, lastErr,
	)
	return nil, lastErr
}

func (e *MeshEndpoint) finderDNSTransports() []adapter.DNSTransport {
	if e.dnsRouter == nil || e.dnsTransports == nil {
		return nil
	}
	registered := e.dnsTransports.Transports()
	out := make([]adapter.DNSTransport, 0, len(registered))
	seen := make(map[string]struct{}, len(registered))
	appendIfAllowed := func(tr adapter.DNSTransport) {
		if !isAllowedFinderTransport(tr) {
			return
		}
		key := tr.Tag()
		if key != "" {
			if _, dup := seen[key]; dup {
				return
			}
			seen[key] = struct{}{}
		}
		out = append(out, tr)
	}
	for _, preferredTag := range []string{profile.DNSServerRemote, profile.DNSServerDirect} {
		if tr, ok := e.dnsTransports.Transport(preferredTag); ok {
			appendIfAllowed(tr)
		}
	}
	for _, tr := range registered {
		appendIfAllowed(tr)
	}
	return out
}

func isAllowedFinderTransport(tr adapter.DNSTransport) bool {
	if tr == nil {
		return false
	}
	switch tr.Type() {
	case C.DNSTypeFakeIP, C.DNSTypeLocal, MeshDNSType:
		return false
	default:
		return true
	}
}

func finderAttemptContext(ctx context.Context, hasFallback bool) (context.Context, context.CancelFunc) {
	if !hasFallback {
		return ctx, func() {}
	}
	deadline, ok := ctx.Deadline()
	if !ok {
		return context.WithTimeout(ctx, finderAttemptMaxTimeout)
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return ctx, func() {}
	}
	budget := min(remaining/2, finderAttemptMaxTimeout)
	if remaining >= finderAttemptMinTimeout && budget < finderAttemptMinTimeout {
		budget = finderAttemptMinTimeout
	}
	return context.WithTimeout(ctx, budget)
}

func (e *MeshEndpoint) filterFinderAddrs(addrs []netip.Addr) []netip.Addr {
	if len(addrs) == 0 {
		return nil
	}
	var fakeIPStore adapter.FakeIPStore
	if e.dnsTransports != nil {
		if ft := e.dnsTransports.FakeIP(); ft != nil {
			fakeIPStore = ft.Store()
		}
	}
	out := make([]netip.Addr, 0, len(addrs))
	seen := make(map[netip.Addr]struct{}, len(addrs))
	for _, raw := range addrs {
		ip := raw.Unmap()
		if !ip.IsValid() || ip.IsUnspecified() || ip.IsMulticast() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() {
			continue
		}
		if defaultFakeIPv4Prefix.Contains(ip) || defaultFakeIPv6Prefix.Contains(ip) {
			continue
		}
		if fakeIPStore != nil && fakeIPStore.Contains(ip) {
			continue
		}
		if _, dup := seen[ip]; dup {
			continue
		}
		seen[ip] = struct{}{}
		out = append(out, ip)
	}
	return out
}

func defaultMeshNodeName() string {
	host, _ := os.Hostname()
	return normalizeDefaultMeshHostName(host)
}

func normalizeDefaultMeshHostName(host string) string {
	name := profile.NormalizeMeshNodeName(host, profile.DefaultMeshNodeName)
	if name == "" || name == "localhost" {
		return profile.DefaultMeshNodeName
	}
	return name
}

func generateShareID() (string, error) {
	var raw [6]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate mesh share id: %w", err)
	}
	return "share-" + hex.EncodeToString(raw[:]), nil
}

type invalidMeshNodeNameError struct {
	raw        string
	suggestion string
}

func newInvalidMeshNodeNameError(raw string) error {
	return &invalidMeshNodeNameError{
		raw:        raw,
		suggestion: profile.NormalizeMeshNodeName(raw, profile.DefaultMeshNodeName),
	}
}

func (e *invalidMeshNodeNameError) Error() string {
	return fmt.Sprintf("invalid mesh node name %q", e.raw)
}

func isMeshIOError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, fs.ErrPermission) {
		return true
	}
	if _, ok := errors.AsType[*os.PathError](err); ok {
		return true
	}
	if _, ok := errors.AsType[*os.LinkError](err); ok {
		return true
	}
	_, ok := errors.AsType[*os.SyscallError](err)
	return ok
}

func isMeshAlreadyJoinedDirError(err error) bool {
	return err != nil && strings.Contains(err.Error(), "has a network already")
}

var (
	errMeshNotJoined           = errors.New("tsubasa-mesh: primary mesh network is not initialized")
	errMeshAlreadyJoined       = errors.New("tsubasa-mesh: primary mesh network is already initialized")
	errMeshNetworkNotFound     = errors.New("tsubasa-mesh: mesh network not found")
	errMeshInvalidJoinLine     = errors.New("invalid mesh invitation line")
	errMeshInvalidShareLine    = errors.New("invalid mesh share line")
	errMeshIO                  = errors.New("tsubasa-mesh: state storage error")
	errMeshPortNotExposed      = errors.New("tsubasa-mesh: port is not exposed on a non-loopback local listener")
	errMeshSelfServiceDisabled = errors.New("tsubasa-mesh: local service sharing is disabled on this device")
)

type meshPacketConn struct {
	conn       net.Conn
	remoteAddr net.Addr
}

func newMeshPacketConn(conn net.Conn, remoteAddr net.Addr) *meshPacketConn {
	if remoteAddr == nil {
		remoteAddr = conn.RemoteAddr()
	}
	return &meshPacketConn{
		conn:       conn,
		remoteAddr: remoteAddr,
	}
}

func (c *meshPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	n, err := c.conn.Read(p)
	if err != nil {
		return 0, nil, err
	}
	return n, c.remoteAddr, nil
}

func (c *meshPacketConn) WriteTo(p []byte, _ net.Addr) (int, error) {
	return c.conn.Write(p)
}

func (c *meshPacketConn) Close() error                       { return c.conn.Close() }
func (c *meshPacketConn) LocalAddr() net.Addr                { return c.conn.LocalAddr() }
func (c *meshPacketConn) SetDeadline(t time.Time) error      { return c.conn.SetDeadline(t) }
func (c *meshPacketConn) SetReadDeadline(t time.Time) error  { return c.conn.SetReadDeadline(t) }
func (c *meshPacketConn) SetWriteDeadline(t time.Time) error { return c.conn.SetWriteDeadline(t) }
