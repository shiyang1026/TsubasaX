package libtsubasax

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

type BoxService struct {
	mu       sync.Mutex
	instance *engine.Instance
}

func CheckConfig(configContent string) error {
	cfg := currentSetup()
	return engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON: []byte(configContent),
		WorkingDir: cfg.workingPath,
		TempDir:    cfg.tempPath,
	})
}

func NewService(configContent string, platformInterface PlatformInterface) (*BoxService, error) {
	cfg := currentSetup()
	opts := engine.Options{
		ConfigJSON: []byte(configContent),
		WorkingDir: cfg.workingPath,
		TempDir:    cfg.tempPath,
	}
	if platformInterface != nil {
		opts.PlatformInterface = &platformAdapter{
			iif:             platformInterface,
			fixAndroidStack: cfg.fixAndroidStack,
		}
		opts.PlatformLogWriter = newPlatformLogWriter(platformInterface, configContent)
	}

	instance, err := engine.New(context.Background(), opts)
	if err != nil {
		return nil, err
	}
	svc := &BoxService{instance: instance}
	registerService(svc)
	return svc, nil
}

func (s *BoxService) Start() error {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return errors.New("service not initialized")
	}
	return instance.Start()
}

func (s *BoxService) Close() error {
	unregisterService(s)
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil
	}
	return instance.Close()
}

func (s *BoxService) CloseIdleConnections() {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return
	}
	instance.CloseIdleConnections()
}

func (s *BoxService) reclaimMemory(level engine.MemoryPressureLevel) []engine.OutboundPlugin {
	s.mu.Lock()
	instance := s.instance
	s.mu.Unlock()
	if instance == nil {
		return nil
	}
	return instance.ReclaimMemory(level)
}

func (s *BoxService) HandleMemoryPressure(level int32) {
	engineLevel := toEnginePressureLevel(level)
	extra := s.reclaimMemory(engineLevel)
	engine.RunProcessMemoryReclaim(engineLevel, extra...)
}

type platformLogWriter struct {
	iif      PlatformInterface
	maxLevel boxlog.Level
	disabled bool
}

func newPlatformLogWriter(iif PlatformInterface, configContent string) *platformLogWriter {
	maxLevel, disabled := parseConfigLogPolicy(configContent)
	return &platformLogWriter{
		iif:      iif,
		maxLevel: maxLevel,
		disabled: disabled,
	}
}

func parseConfigLogPolicy(configContent string) (boxlog.Level, bool) {
	type logSection struct {
		Log struct {
			Disabled bool   `json:"disabled"`
			Level    string `json:"level"`
		} `json:"log"`
	}
	parsed, err := json.UnmarshalExtended[logSection]([]byte(configContent))
	if err != nil {
		return boxlog.LevelInfo, false
	}
	if parsed.Log.Disabled {
		return boxlog.LevelPanic, true
	}
	rawLevel := strings.TrimSpace(parsed.Log.Level)
	if rawLevel == "" {
		return boxlog.LevelInfo, false
	}
	level, err := boxlog.ParseLevel(rawLevel)
	if err != nil {
		return boxlog.LevelInfo, false
	}
	return level, false
}

// WriteMessage filters by configured log.level and strips ANSI CSI color escapes in Go before
// crossing CGo into Swift/Java, because sing-box's observable logger delivers all levels unfiltered
// and its platformFormatter emits ANSI escapes unconditionally regardless of LogOptions.DisableColor.
func (w *platformLogWriter) WriteMessage(level boxlog.Level, message string) {
	if w.disabled || level > w.maxLevel {
		return
	}
	w.iif.WriteLog(int32(level), stripANSIEscapes(message))
}

func stripANSIEscapes(s string) string {
	if strings.IndexByte(s, '\x1b') < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); {
		if s[i] == '\x1b' && i+1 < len(s) && s[i+1] == '[' {
			j := i + 2
			for j < len(s) && (s[j] < 0x40 || s[j] > 0x7e) {
				j++
			}
			if j < len(s) {
				j++
			}
			i = j
			continue
		}
		b.WriteByte(s[i])
		i++
	}
	return b.String()
}

var (
	_ adapter.PlatformInterface   = (*platformAdapter)(nil)
	_ tun.DefaultInterfaceMonitor = (*platformInterfaceMonitor)(nil)
	_ InterfaceUpdateListener     = (*platformInterfaceMonitor)(nil)
)

type platformAdapter struct {
	iif             PlatformInterface
	fixAndroidStack bool

	mu               sync.Mutex
	networkManager   adapter.NetworkManager
	myTunName        string
	myTunAddresses   []netip.Addr
	defaultInterface *control.Interface
	isExpensive      bool
	isConstrained    bool
}

func (p *platformAdapter) Initialize(networkManager adapter.NetworkManager) error {
	p.mu.Lock()
	p.networkManager = networkManager
	p.mu.Unlock()
	return nil
}

func (p *platformAdapter) UsePlatformAutoDetectInterfaceControl() bool {
	return p.iif.UsePlatformAutoDetectInterfaceControl()
}

func (p *platformAdapter) AutoDetectInterfaceControl(fd int) error {
	return p.iif.AutoDetectInterfaceControl(clampInt32(fd))
}

func (p *platformAdapter) UsePlatformInterface() bool {
	return true
}

func (p *platformAdapter) OpenInterface(options *tun.Options, platformOptions option.TunPlatformOptions) (tun.Tun, error) {
	if len(options.IncludeUID) > 0 || len(options.ExcludeUID) > 0 {
		return nil, errors.New("platform: unsupported uid options")
	}
	if len(options.IncludeAndroidUser) > 0 {
		return nil, errors.New("platform: unsupported android_user option")
	}

	routeRanges, err := options.BuildAutoRouteRanges(true)
	if err != nil {
		return nil, err
	}

	tunFD, err := p.iif.OpenTun(&tunOptionsWrapper{
		Options:     options,
		routeRanges: routeRanges,
		platform:    platformOptions,
	})
	if err != nil {
		return nil, err
	}
	if tunFD < 0 {
		return nil, fmt.Errorf("platform: invalid tun file descriptor %d", tunFD)
	}

	name, err := getTunnelName(tunFD)
	if err != nil {
		return nil, fmt.Errorf("query tun name: %w", err)
	}
	options.Name = name

	// Duplicate the OS-owned VPN FD so sing-tun closing its descriptor does not close the platform handle.
	dup, err := dupFD(int(tunFD))
	if err != nil {
		return nil, fmt.Errorf("dup tun file descriptor: %w", err)
	}
	options.FileDescriptor = dup

	tunDev, err := tun.New(*options)
	if err != nil {
		closeFD(dup)
		return nil, err
	}

	if options.InterfaceMonitor != nil {
		options.InterfaceMonitor.RegisterMyInterface(name)
	}

	addrs := make([]netip.Addr, 0, len(options.Inet4Address)+len(options.Inet6Address))
	for _, prefix := range options.Inet4Address {
		addrs = append(addrs, prefix.Addr())
	}
	for _, prefix := range options.Inet6Address {
		addrs = append(addrs, prefix.Addr())
	}

	p.mu.Lock()
	p.myTunName = name
	p.myTunAddresses = addrs
	p.mu.Unlock()

	return tunDev, nil
}

func (p *platformAdapter) ProcessPlatformOptions(option.TunPlatformOptions) error {
	return nil
}

func (p *platformAdapter) UsePlatformDefaultInterfaceMonitor() bool {
	return true
}

func (p *platformAdapter) CreateDefaultInterfaceMonitor(log logger.Logger) tun.DefaultInterfaceMonitor {
	return &platformInterfaceMonitor{
		platformAdapter: p,
		logger:          log,
	}
}

func (p *platformAdapter) UsePlatformNetworkInterfaces() bool {
	return true
}

func (p *platformAdapter) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	iter, err := p.iif.GetInterfaces()
	if err != nil {
		return nil, err
	}
	if iter == nil {
		return nil, nil
	}

	seen := make(map[string]struct{})
	var interfaces []adapter.NetworkInterface
	for iter.HasNext() {
		item := iter.Next()
		if item == nil {
			continue
		}
		if _, dup := seen[item.Name]; dup {
			continue
		}
		seen[item.Name] = struct{}{}

		rawAddrs := collectStrings(item.Addresses)
		prefixes := make([]netip.Prefix, 0, len(rawAddrs))
		for _, raw := range rawAddrs {
			if prefix, parseErr := netip.ParsePrefix(raw); parseErr == nil {
				prefixes = append(prefixes, prefix)
			}
		}

		rawGateways := collectStrings(item.Gateway)
		gateways := make([]netip.Addr, 0, len(rawGateways))
		for _, raw := range rawGateways {
			if addr, parseErr := netip.ParseAddr(raw); parseErr == nil {
				gateways = append(gateways, addr.Unmap().WithZone(""))
			}
		}

		var flags net.Flags
		if item.Flags > 0 {
			flags = linkFlags(uint32(item.Flags))
		}

		p.mu.Lock()
		isDefault := item.Name != p.myTunName &&
			p.defaultInterface != nil &&
			int(item.Index) == p.defaultInterface.Index
		expensive := item.Metered || (isDefault && p.isExpensive)
		constrained := isDefault && p.isConstrained
		p.mu.Unlock()

		interfaces = append(interfaces, adapter.NetworkInterface{
			Index:       int(item.Index),
			MTU:         int(item.MTU),
			Name:        item.Name,
			Addresses:   prefixes,
			Flags:       flags,
			Type:        toInterfaceType(item.Type),
			DNSServers:  collectStrings(item.DNSServer),
			Gateways:    gateways,
			Expensive:   expensive,
			Constrained: constrained,
		})
	}
	return interfaces, nil
}

func (p *platformAdapter) UnderNetworkExtension() bool {
	return p.iif.UnderNetworkExtension()
}

func (p *platformAdapter) UnderAppStore() bool {
	return false
}

func (p *platformAdapter) NetworkExtensionIncludeAllNetworks() bool {
	return p.iif.IncludeAllNetworks()
}

func (p *platformAdapter) ClearDNSCache() {
	p.iif.ClearDNSCache()
}

func (p *platformAdapter) RequestPermissionForWIFIState() error { return nil }
func (p *platformAdapter) ReadWIFIState(context.Context) adapter.WIFIState {
	return adapter.WIFIState{}
}

// sing-box unconditionally enables needFindProcess on Android whenever PlatformInterface is present
// and falls back to Linux NETLINK_SOCK_DIAG (rejected by Android 10+ SELinux) if this returns false;
// returning an empty owner with UserId=-1 avoids netlink EACCES spam on every connection.
func (p *platformAdapter) UsePlatformConnectionOwnerFinder() bool {
	return platformConnectionOwnerFinderEnabled(C.IsAndroid)
}

func (p *platformAdapter) FindConnectionOwner(*adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return platformConnectionOwner(C.IsAndroid)
}

func platformConnectionOwnerFinderEnabled(isAndroid bool) bool {
	return isAndroid
}

func platformConnectionOwner(isAndroid bool) (*adapter.ConnectionOwner, error) {
	if isAndroid {
		return &adapter.ConnectionOwner{UserId: -1}, nil
	}
	return nil, os.ErrInvalid
}
func (p *platformAdapter) UsePlatformWIFIMonitor() bool  { return false }
func (p *platformAdapter) UsePlatformNotification() bool { return false }
func (p *platformAdapter) SendNotification(*adapter.Notification) error {
	return nil
}
func (p *platformAdapter) CancelNotification(string, int32) error { return nil }

func (p *platformAdapter) MyInterfaceAddress() []netip.Addr {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Clone(p.myTunAddresses)
}

func (p *platformAdapter) UsePlatformNeighborResolver() bool { return false }
func (p *platformAdapter) StartNeighborMonitor(adapter.NeighborUpdateListener) error {
	return os.ErrInvalid
}
func (p *platformAdapter) CloseNeighborMonitor(adapter.NeighborUpdateListener) error { return nil }
func (p *platformAdapter) UsePlatformShell() bool                                    { return false }
func (p *platformAdapter) CheckPlatformShell() error                                 { return nil }
func (p *platformAdapter) OpenShellSession(*adapter.PlatformUser, string, []string, string, int32, int32) (adapter.ShellSession, error) {
	return nil, os.ErrInvalid
}
func (p *platformAdapter) LookupUser(string) (*adapter.PlatformUser, error) {
	return nil, os.ErrInvalid
}
func (p *platformAdapter) LookupSFTPServer() (string, error)     { return "", os.ErrInvalid }
func (p *platformAdapter) ReadSystemSSHHostKey() ([]byte, error) { return nil, os.ErrInvalid }
func (p *platformAdapter) TailscaleHostname() string             { return "" }
func (p *platformAdapter) UsePlatformBridge() bool               { return false }
func (p *platformAdapter) CreateBridge(adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, os.ErrInvalid
}

type platformInterfaceMonitor struct {
	*platformAdapter
	logger       logger.Logger
	callbacks    list.List[tun.DefaultInterfaceUpdateCallback]
	myInterfaces []string
	initialized  bool
}

func (m *platformInterfaceMonitor) Start() error {
	return m.iif.StartDefaultInterfaceMonitor(m)
}

func (m *platformInterfaceMonitor) Close() error {
	return m.iif.CloseDefaultInterfaceMonitor(m)
}

func (m *platformInterfaceMonitor) DefaultInterface() *control.Interface {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.defaultInterface
}

func (m *platformInterfaceMonitor) OverrideAndroidVPN() bool { return false }
func (m *platformInterfaceMonitor) AndroidVPNEnabled() bool  { return false }

func (m *platformInterfaceMonitor) RegisterCallback(callback tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.callbacks.PushBack(callback)
}

func (m *platformInterfaceMonitor) UnregisterCallback(element *list.Element[tun.DefaultInterfaceUpdateCallback]) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.callbacks.Remove(element)
}

func (m *platformInterfaceMonitor) RegisterMyInterface(name string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.myInterfaces = append(m.myInterfaces, name)
}

func (m *platformInterfaceMonitor) MyInterfaces() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return slices.Clone(m.myInterfaces)
}

func (m *platformInterfaceMonitor) UpdateDefaultInterface(interfaceName string, interfaceIndex int32, isExpensive bool, isConstrained bool) {
	if !m.fixAndroidStack {
		m.updateDefaultInterface(interfaceName, interfaceIndex, isExpensive, isConstrained)
		return
	}
	// Bounce off the JNI thread to work around Go Android stack growth issue (golang/go#68760).
	done := make(chan struct{})
	go func() {
		defer close(done)
		m.updateDefaultInterface(interfaceName, interfaceIndex, isExpensive, isConstrained)
	}()
	<-done
}

func (m *platformInterfaceMonitor) updateDefaultInterface(interfaceName string, interfaceIndex int32, isExpensive bool, isConstrained bool) {
	m.mu.Lock()
	nm := m.networkManager
	// Update link attributes before UpdateInterfaces triggers NetworkInterfaces().
	m.isExpensive = isExpensive
	m.isConstrained = isConstrained
	m.mu.Unlock()

	if nm == nil {
		return
	}
	if err := nm.UpdateInterfaces(); err != nil && m.logger != nil {
		m.logger.Error("update interfaces: ", err)
	}

	m.mu.Lock()
	if interfaceIndex == -1 {
		m.defaultInterface = nil
		m.initialized = true
		callbacks := m.callbacks.Array()
		m.mu.Unlock()
		for _, cb := range callbacks {
			cb(nil, 0)
		}
		return
	}

	oldInterface := m.defaultInterface
	newInterface, err := nm.InterfaceFinder().ByIndex(int(interfaceIndex))
	if err != nil {
		m.mu.Unlock()
		if m.logger != nil {
			m.logger.Error("find updated interface ", interfaceName, ": ", err)
		}
		return
	}

	m.defaultInterface = newInterface
	unchanged := m.initialized &&
		oldInterface != nil &&
		oldInterface.Name == newInterface.Name &&
		oldInterface.Index == newInterface.Index
	m.initialized = true
	callbacks := m.callbacks.Array()
	m.mu.Unlock()

	if unchanged {
		return
	}
	for _, cb := range callbacks {
		cb(newInterface, 0)
	}
}
