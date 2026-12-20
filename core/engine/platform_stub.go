package engine

import (
	"context"
	"net/netip"
	"os"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
)

var (
	_ adapter.PlatformInterface   = (*platformInterfaceStub)(nil)
	_ tun.DefaultInterfaceMonitor = (*interfaceMonitorStub)(nil)
)

// Used during dry-run config validation so TUN configs can be checked without opening OS devices.
type platformInterfaceStub struct{}

func (*platformInterfaceStub) Initialize(adapter.NetworkManager) error { return nil }
func (*platformInterfaceStub) UsePlatformAutoDetectInterfaceControl() bool {
	return true
}
func (*platformInterfaceStub) AutoDetectInterfaceControl(int) error { return nil }
func (*platformInterfaceStub) UsePlatformInterface() bool           { return false }
func (*platformInterfaceStub) OpenInterface(*tun.Options, option.TunPlatformOptions) (tun.Tun, error) {
	return nil, os.ErrInvalid
}
func (*platformInterfaceStub) ProcessPlatformOptions(option.TunPlatformOptions) error { return nil }
func (*platformInterfaceStub) UsePlatformDefaultInterfaceMonitor() bool               { return true }
func (*platformInterfaceStub) CreateDefaultInterfaceMonitor(logger.Logger) tun.DefaultInterfaceMonitor {
	return (*interfaceMonitorStub)(nil)
}
func (*platformInterfaceStub) UsePlatformNetworkInterfaces() bool { return false }
func (*platformInterfaceStub) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	return nil, os.ErrInvalid
}
func (*platformInterfaceStub) UnderNetworkExtension() bool              { return false }
func (*platformInterfaceStub) UnderAppStore() bool                      { return false }
func (*platformInterfaceStub) NetworkExtensionIncludeAllNetworks() bool { return false }
func (*platformInterfaceStub) ClearDNSCache()                           {}
func (*platformInterfaceStub) RequestPermissionForWIFIState() error     { return nil }
func (*platformInterfaceStub) ReadWIFIState(context.Context) adapter.WIFIState {
	return adapter.WIFIState{}
}
func (*platformInterfaceStub) UsePlatformConnectionOwnerFinder() bool { return false }
func (*platformInterfaceStub) FindConnectionOwner(*adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return nil, os.ErrInvalid
}
func (*platformInterfaceStub) UsePlatformWIFIMonitor() bool  { return false }
func (*platformInterfaceStub) UsePlatformNotification() bool { return false }
func (*platformInterfaceStub) SendNotification(*adapter.Notification) error {
	return nil
}
func (*platformInterfaceStub) CancelNotification(string, int32) error { return nil }
func (*platformInterfaceStub) MyInterfaceAddress() []netip.Addr       { return nil }
func (*platformInterfaceStub) UsePlatformNeighborResolver() bool      { return false }
func (*platformInterfaceStub) StartNeighborMonitor(adapter.NeighborUpdateListener) error {
	return os.ErrInvalid
}
func (*platformInterfaceStub) CloseNeighborMonitor(adapter.NeighborUpdateListener) error { return nil }
func (*platformInterfaceStub) UsePlatformShell() bool                                    { return false }
func (*platformInterfaceStub) CheckPlatformShell() error                                 { return nil }
func (*platformInterfaceStub) OpenShellSession(*adapter.PlatformUser, string, []string, string, int32, int32) (adapter.ShellSession, error) {
	return nil, os.ErrInvalid
}
func (*platformInterfaceStub) LookupUser(string) (*adapter.PlatformUser, error) {
	return nil, os.ErrInvalid
}
func (*platformInterfaceStub) LookupSFTPServer() (string, error)     { return "", os.ErrInvalid }
func (*platformInterfaceStub) ReadSystemSSHHostKey() ([]byte, error) { return nil, os.ErrInvalid }
func (*platformInterfaceStub) TailscaleHostname() string             { return "" }
func (*platformInterfaceStub) UsePlatformBridge() bool               { return false }
func (*platformInterfaceStub) CreateBridge(adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, os.ErrInvalid
}

type interfaceMonitorStub struct{}

func (*interfaceMonitorStub) Start() error                         { return os.ErrInvalid }
func (*interfaceMonitorStub) Close() error                         { return os.ErrInvalid }
func (*interfaceMonitorStub) DefaultInterface() *control.Interface { return nil }
func (*interfaceMonitorStub) OverrideAndroidVPN() bool             { return false }
func (*interfaceMonitorStub) AndroidVPNEnabled() bool              { return false }
func (*interfaceMonitorStub) RegisterCallback(tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	return nil
}
func (*interfaceMonitorStub) UnregisterCallback(*list.Element[tun.DefaultInterfaceUpdateCallback]) {}
func (*interfaceMonitorStub) RegisterMyInterface(string)                                           {}
func (*interfaceMonitorStub) MyInterfaces() []string                                               { return nil }
