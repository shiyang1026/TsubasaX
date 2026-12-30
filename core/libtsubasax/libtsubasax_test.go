package libtsubasax

import (
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"testing"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func saveAndRestoreRuntime(t *testing.T) {
	t.Helper()
	prevSetup := currentSetup()
	prevLimit := debug.SetMemoryLimit(-1)
	prevGC := debug.SetGCPercent(defaultGCPercent)
	debug.SetGCPercent(prevGC)

	t.Cleanup(func() {
		setupMu.Lock()
		setupState = prevSetup
		setupMu.Unlock()
		debug.SetMemoryLimit(prevLimit)
		debug.SetGCPercent(prevGC)
	})
}

func TestSetupAndCheckConfigContracts(t *testing.T) {
	saveAndRestoreRuntime(t)
	require.Error(t, Setup(nil))

	base := t.TempDir()
	workDir := filepath.Join(base, "work")
	tmpDir := filepath.Join(base, "tmp")

	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: workDir,
		TempPath:    tmpDir,
	}))

	assert.DirExists(t, workDir)
	assert.DirExists(t, tmpDir)
	assert.NotEmpty(t, Version())
	assert.NotEmpty(t, CoreVersion())
	assert.NotEmpty(t, SingBoxVersion())
	assert.NotEmpty(t, GoVersion())

	validCfg := `{
		"inbounds": [
			{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}
		],
		"outbounds": [
			{"type": "direct", "tag": "direct"}
		],
		"route": {"final": "direct"}
	}`
	require.NoError(t, CheckConfig(validCfg))

	trimmedCfg := `{
		"outbounds": [
			{"type": "vmess", "tag": "v", "server": "198.51.100.1", "server_port": 443, "uuid": "00000000-0000-0000-0000-000000000000"}
		]
	}`
	require.Error(t, CheckConfig(trimmedCfg))
	require.Error(t, CheckConfig(""))
}

func TestSetupCrashOutputAndClear(t *testing.T) {
	saveAndRestoreRuntime(t)
	t.Cleanup(ClearCrashOutput)

	base := t.TempDir()
	crashPath := filepath.Join(base, "nested", "tsubasax-go-crash.log")
	require.NoError(t, Setup(&SetupOptions{
		BasePath:     base,
		WorkingPath:  filepath.Join(base, "work"),
		TempPath:     filepath.Join(base, "tmp"),
		CrashLogPath: crashPath,
	}))

	info, err := os.Stat(crashPath)
	require.NoError(t, err)
	assert.Equal(t, int64(0), info.Size())
	if runtime.GOOS != "windows" {
		assert.Equal(t, os.FileMode(0o600), info.Mode().Perm())
	}

	// Re-running Setup truncates previous crash output file cleanly.
	require.NoError(t, os.WriteFile(crashPath, []byte("stale-crash-data"), 0o600))
	require.NoError(t, Setup(&SetupOptions{
		BasePath:     base,
		WorkingPath:  filepath.Join(base, "work"),
		TempPath:     filepath.Join(base, "tmp"),
		CrashLogPath: crashPath,
	}))
	data, err := os.ReadFile(crashPath)
	require.NoError(t, err)
	assert.Empty(t, data)

	ClearCrashOutput()
	require.NoError(t, os.Remove(crashPath))

	// Invalid crash path (parent is a regular file) must fail cleanly.
	blockingFile := filepath.Join(base, "not-a-dir")
	require.NoError(t, os.WriteFile(blockingFile, []byte("x"), 0o600))
	require.Error(t, Setup(&SetupOptions{
		BasePath:     base,
		WorkingPath:  filepath.Join(base, "work"),
		TempPath:     filepath.Join(base, "tmp"),
		CrashLogPath: filepath.Join(blockingFile, "crash.log"),
	}))
}

func TestBoxServiceLifecycle(t *testing.T) {
	saveAndRestoreRuntime(t)
	base := t.TempDir()
	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: filepath.Join(base, "work"),
		TempPath:    filepath.Join(base, "tmp"),
	}))

	cfg := `{
		"log": {"disabled": true},
		"inbounds": [
			{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}
		],
		"outbounds": [
			{"type": "direct", "tag": "direct"}
		],
		"route": {"final": "direct"}
	}`

	svc, err := NewService(cfg, nil)
	require.NoError(t, err)

	require.NoError(t, svc.Start())
	svc.CloseIdleConnections()
	require.NoError(t, svc.Close())
	require.NoError(t, svc.Close())
}

type fakeNetworkInterfaceIterator struct {
	items []*NetworkInterface
	index int
}

func (f *fakeNetworkInterfaceIterator) HasNext() bool {
	return f.index < len(f.items)
}

func (f *fakeNetworkInterfaceIterator) Next() *NetworkInterface {
	if f.index >= len(f.items) {
		return nil
	}
	v := f.items[f.index]
	f.index++
	return v
}

type fakePlatformInterface struct {
	ifaces []*NetworkInterface
	tunFD  int32
}

func (*fakePlatformInterface) UsePlatformAutoDetectInterfaceControl() bool                { return false }
func (*fakePlatformInterface) AutoDetectInterfaceControl(int32) error                     { return nil }
func (f *fakePlatformInterface) OpenTun(TunOptions) (int32, error)                        { return f.tunFD, nil }
func (*fakePlatformInterface) StartDefaultInterfaceMonitor(InterfaceUpdateListener) error { return nil }
func (*fakePlatformInterface) CloseDefaultInterfaceMonitor(InterfaceUpdateListener) error { return nil }
func (f *fakePlatformInterface) GetInterfaces() (NetworkInterfaceIterator, error) {
	return &fakeNetworkInterfaceIterator{items: f.ifaces}, nil
}
func (*fakePlatformInterface) UnderNetworkExtension() bool { return false }
func (*fakePlatformInterface) IncludeAllNetworks() bool    { return false }
func (*fakePlatformInterface) ClearDNSCache()              {}
func (*fakePlatformInterface) WriteLog(int32, string)      {}

func TestPlatformAdapterNetworkInterfacesMapping(t *testing.T) {
	p := &platformAdapter{
		iif: &fakePlatformInterface{
			ifaces: []*NetworkInterface{
				{
					Index:     1,
					MTU:       1500,
					Name:      "en0",
					Addresses: newStringIterator([]string{"192.0.2.10/24", "invalid-cidr"}),
					Gateway:   newStringIterator([]string{"192.0.2.1", "not-an-ip"}),
					DNSServer: newStringIterator([]string{"1.1.1.1"}),
					Type:      InterfaceTypeWIFI,
					Metered:   false,
				},
				{
					Index: 2,
					MTU:   1500,
					Name:  "en0",
				},
				{
					Index:     3,
					MTU:       1420,
					Name:      "pdp_ip0",
					Addresses: newStringIterator([]string{"2001:db8::1/64"}),
					Type:      InterfaceTypeCellular,
					Metered:   true,
				},
			},
		},
	}

	got, err := p.NetworkInterfaces()
	require.NoError(t, err)
	require.Len(t, got, 2)

	assert.Equal(t, "en0", got[0].Name)
	assert.Len(t, got[0].Addresses, 1)
	assert.Equal(t, "192.0.2.10/24", got[0].Addresses[0].String())
	assert.Len(t, got[0].Gateways, 1)
	assert.Equal(t, "192.0.2.1", got[0].Gateways[0].String())
	assert.False(t, got[0].Expensive)

	assert.Equal(t, "pdp_ip0", got[1].Name)
	assert.True(t, got[1].Expensive)
}

func TestPlatformAdapterOpenInterfaceRejectsInvalidFD(t *testing.T) {
	p := &platformAdapter{
		iif: &fakePlatformInterface{tunFD: -1},
	}
	_, err := p.OpenInterface(&tun.Options{}, option.TunPlatformOptions{})
	require.Error(t, err)
	assert.Empty(t, p.MyInterfaceAddress())
}

type stubNetworkManager struct {
	adapter.NetworkManager
	p        *platformAdapter
	observed []adapter.NetworkInterface
	finder   control.InterfaceFinder
}

func (m *stubNetworkManager) UpdateInterfaces() error {
	ifaces, err := m.p.NetworkInterfaces()
	if err != nil {
		return err
	}
	m.observed = ifaces
	return nil
}

func (m *stubNetworkManager) InterfaceFinder() control.InterfaceFinder {
	return m.finder
}

func TestPlatformInterfaceMonitorUpdatesAttributesBeforeRefresh(t *testing.T) {
	p := &platformAdapter{
		iif: &fakePlatformInterface{
			ifaces: []*NetworkInterface{
				{
					Index:   7,
					MTU:     1500,
					Name:    "en0",
					Type:    InterfaceTypeWIFI,
					Metered: false,
				},
			},
		},
		defaultInterface: &control.Interface{Index: 7, Name: "en0"},
	}

	nm := &stubNetworkManager{
		p:      p,
		finder: control.NewDefaultInterfaceFinder(),
	}
	require.NoError(t, p.Initialize(nm))

	mon := &platformInterfaceMonitor{platformAdapter: p}
	mon.UpdateDefaultInterface("en0", 7, true, true)

	require.Len(t, nm.observed, 1)
	assert.True(t, nm.observed[0].Expensive)
	assert.True(t, nm.observed[0].Constrained)
}
