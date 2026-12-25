package engine_test

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

func TestCheckConfigValidatesSupportedCoreFeatures(t *testing.T) {
	caps := engine.BuildCapabilities()

	cases := []struct {
		name    string
		require bool
		config  string
	}{
		{
			name:    "mixed inbound with groups and direct outbound",
			require: true,
			config: `{
				"inbounds": [
					{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}
				],
				"outbounds": [
					{"type": "direct", "tag": "direct"},
					{"type": "block", "tag": "block"},
					{"type": "urltest", "tag": "auto", "outbounds": ["direct"]},
					{"type": "selector", "tag": "proxy", "outbounds": ["auto", "direct"]}
				],
				"route": {
					"final": "proxy",
					"rules": [
						{"action": "sniff"},
						{"domain_suffix": ["example.com"], "outbound": "direct"}
					]
				}
			}`,
		},
		{
			name:    "tun inbound dry-run validation without os privileges",
			require: true,
			config: `{
				"inbounds": [
					{
						"type": "tun",
						"tag": "tun-in",
						"address": ["172.19.0.1/30"],
						"auto_route": true,
						"strict_route": true,
						"stack": "mixed"
					}
				],
				"outbounds": [
					{"type": "direct", "tag": "direct"}
				],
				"route": {"final": "direct"}
			}`,
		},
		{
			name:    "dns with fakeip doh dot and local transports",
			require: true,
			config: `{
				"dns": {
					"servers": [
						{"type": "local", "tag": "dns-local"},
						{"type": "https", "tag": "dns-doh", "server": "1.1.1.1"},
						{"type": "tls", "tag": "dns-dot", "server": "8.8.8.8"},
						{"type": "fakeip", "tag": "dns-fakeip", "inet4_range": "198.18.0.0/15"}
					],
					"final": "dns-local"
				},
				"outbounds": [
					{"type": "direct", "tag": "direct"}
				],
				"route": {"final": "direct"}
			}`,
		},
		{
			name:    "quic doq dns transport when built with with_quic",
			require: slices.Contains(caps.BuildTags, "with_quic"),
			config: `{
				"dns": {
					"servers": [
						{"type": "local", "tag": "dns-local"},
						{"type": "quic", "tag": "dns-doq", "server": "dns.adguard-dns.com", "domain_resolver": "dns-local"}
					],
					"final": "dns-doq"
				},
				"outbounds": [
					{"type": "direct", "tag": "direct"}
				],
				"route": {"final": "direct"}
			}`,
		},
		{
			name:    "wireguard endpoint when built with with_wireguard",
			require: slices.Contains(caps.BuildTags, "with_wireguard"),
			config: `{
				"endpoints": [
					{
						"type": "wireguard",
						"tag": "wg-ep",
						"address": ["10.0.0.2/32"],
						"private_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
						"peers": [
							{
								"address": "198.51.100.1",
								"port": 51820,
								"public_key": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
								"allowed_ips": ["0.0.0.0/0"]
							}
						]
					}
				],
				"outbounds": [
					{"type": "direct", "tag": "direct"}
				],
				"route": {"final": "wg-ep"}
			}`,
		},
		{
			name:    "clash api experimental section when built with with_clash_api",
			require: caps.ClashAPI,
			config: `{
				"outbounds": [
					{"type": "direct", "tag": "direct"}
				],
				"route": {"final": "direct"},
				"experimental": {
					"clash_api": {
						"external_controller": "127.0.0.1:0",
						"secret": "test-secret"
					}
				}
			}`,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if !tc.require {
				t.Skip("build tag not enabled in current test invocation")
			}
			err := engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON: []byte(tc.config),
				WorkingDir: t.TempDir(),
				TempDir:    t.TempDir(),
			})
			require.NoError(t, err)
		})
	}
}

func TestCheckConfigRejectsTrimmedAndInvalidConfigs(t *testing.T) {
	cases := []struct {
		name   string
		config string
	}{
		{
			name:   "empty config",
			config: "   ",
		},
		{
			name:   "malformed json",
			config: "{not-json",
		},
		{
			name: "trimmed vmess outbound",
			config: `{
				"outbounds": [
					{"type": "vmess", "tag": "v", "server": "198.51.100.1", "server_port": 443, "uuid": "00000000-0000-0000-0000-000000000000"}
				]
			}`,
		},
		{
			name: "trimmed vless outbound",
			config: `{
				"outbounds": [
					{"type": "vless", "tag": "v", "server": "198.51.100.1", "server_port": 443, "uuid": "00000000-0000-0000-0000-000000000000"}
				]
			}`,
		},
		{
			name: "trimmed shadowsocks outbound",
			config: `{
				"outbounds": [
					{"type": "shadowsocks", "tag": "ss", "server": "198.51.100.1", "server_port": 8388, "method": "aes-256-gcm", "password": "secret"}
				]
			}`,
		},
		{
			name: "trimmed trojan outbound",
			config: `{
				"outbounds": [
					{"type": "trojan", "tag": "tr", "server": "198.51.100.1", "server_port": 443, "password": "secret"}
				]
			}`,
		},
		{
			name: "trimmed hysteria2 outbound",
			config: `{
				"outbounds": [
					{"type": "hysteria2", "tag": "hy2", "server": "198.51.100.1", "server_port": 443, "password": "secret"}
				]
			}`,
		},
		{
			name: "trimmed tailscale endpoint",
			config: `{
				"endpoints": [
					{"type": "tailscale", "tag": "ts"}
				]
			}`,
		},
		{
			name: "trimmed shadowsocks inbound",
			config: `{
				"inbounds": [
					{"type": "shadowsocks", "tag": "ss-in", "listen": "127.0.0.1", "listen_port": 0, "method": "aes-256-gcm", "password": "secret"}
				]
			}`,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON: []byte(tc.config),
			})
			require.Error(t, err)
		})
	}
}

func TestInstanceStartAndGracefulClose(t *testing.T) {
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

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON: []byte(cfg),
		WorkingDir: t.TempDir(),
		TempDir:    t.TempDir(),
	})
	require.NoError(t, err)
	require.NotNil(t, inst.Box())

	require.NoError(t, inst.Start())
	require.Error(t, inst.Start(), "double start must fail")

	require.NoError(t, inst.Close())
	require.NoError(t, inst.Close(), "close must be idempotent")
	assert.Nil(t, inst.Box(), "box must be nil after close")
	require.Error(t, inst.Start(), "start after close must fail")
}

func TestInstanceWorkingDirCacheFileCreatesWithoutChownError(t *testing.T) {
	workDir := t.TempDir()
	cfg := `{
		"log": {"disabled": true},
		"inbounds": [
			{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}
		],
		"outbounds": [
			{"type": "direct", "tag": "direct"}
		],
		"route": {"final": "direct"},
		"experimental": {
			"cache_file": {
				"enabled": true,
				"path": "cache.db"
			}
		}
	}`

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON: []byte(cfg),
		WorkingDir: workDir,
		TempDir:    t.TempDir(),
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	require.NoError(t, inst.Close())
	assert.FileExists(t, filepath.Join(workDir, "cache.db"))
}

func TestInstanceConcurrentCloseIsSafe(t *testing.T) {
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

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON: []byte(cfg),
		WorkingDir: t.TempDir(),
		TempDir:    t.TempDir(),
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())

	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			assert.NoError(t, inst.Close())
		})
	}
	wg.Wait()
	assert.Nil(t, inst.Box())
}

type stubOutboundOptions struct {
	Server string `json:"server"`
}

type stubOutbound struct {
	outbound.Adapter
	server string
}

func (s *stubOutbound) DialContext(context.Context, string, metadata.Socksaddr) (net.Conn, error) {
	return nil, net.ErrClosed
}

func (s *stubOutbound) ListenPacket(context.Context, metadata.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

func newStubPlugin(name string) engine.OutboundPlugin {
	return engine.OutboundPlugin{
		Name: name,
		Register: func(r *outbound.Registry) {
			outbound.Register[stubOutboundOptions](
				r,
				name,
				func(_ context.Context, _ adapter.Router, _ boxlog.ContextLogger, tag string, opts stubOutboundOptions) (adapter.Outbound, error) {
					return &stubOutbound{
						Adapter: outbound.NewAdapter(name, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
						server:  opts.Server,
					}, nil
				},
			)
		},
	}
}

func TestOutboundPluginIsolationAndRegistration(t *testing.T) {
	cfg := `{
		"outbounds": [
			{"type": "stub-tsubasa", "tag": "proxy", "server": "198.51.100.10"}
		],
		"route": {"final": "proxy"}
	}`

	errWithoutPlugin := engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON: []byte(cfg),
	})
	require.Error(t, errWithoutPlugin, "plugin type must be rejected when plugin is not attached")

	plugin := newStubPlugin("stub-tsubasa")
	errWithPlugin := engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
	})
	require.NoError(t, errWithPlugin)

	caps := engine.BuildCapabilities(plugin)
	assert.Contains(t, caps.Plugins, "stub-tsubasa")

	errDuplicate := engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		ExtraOutboundPlugins: []engine.OutboundPlugin{plugin, plugin},
	})
	require.Error(t, errDuplicate)

	errEmptyName := engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		ExtraOutboundPlugins: []engine.OutboundPlugin{{Name: " ", Register: plugin.Register}},
	})
	require.Error(t, errEmptyName)

	errNilRegister := engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		ExtraOutboundPlugins: []engine.OutboundPlugin{{Name: "bad-plugin"}},
	})
	require.Error(t, errNilRegister)
}

func TestSlogPlatformWriterRedactsSecrets(t *testing.T) {
	var buf bytes.Buffer
	logger, _, err := logging.New(logging.Config{
		Writer:    &buf,
		Format:    logging.FormatJSON,
		Level:     slog.LevelDebug,
		Component: "tsubasax-core",
	})
	require.NoError(t, err)

	writer := engine.NewSlogPlatformWriter(logger)
	require.NotNil(t, writer)
	writer.WriteMessage(boxlog.LevelError, "dial failed tsubasa://secret-psk@198.51.100.10:15300?via=relay-pass")

	var record map[string]any
	require.NoError(t, json.Unmarshal(buf.Bytes(), &record))
	raw := buf.String()
	assert.NotContains(t, raw, "secret-psk")
	assert.NotContains(t, raw, "relay-pass")
	assert.Contains(t, record["msg"], "[REDACTED]@198.51.100.10:15300?via=[REDACTED]")
}

func TestReclaimOSMemoryEnforcesCooldownAndAllowsZeroCooldown(t *testing.T) {
	assert.True(t, engine.ReclaimOSMemory(0))
	assert.False(t, engine.ReclaimOSMemory(time.Hour), "reclaim within active cooldown must be suppressed")
	assert.True(t, engine.ReclaimOSMemory(0), "explicit zero-cooldown reclaim must execute")
}
