package profile_test

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
)

func TestBuildAppProfileIOSContract(t *testing.T) {
	const pskHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	pinBytes, err := hex.DecodeString(pskHex)
	require.NoError(t, err)
	wantPinB64 := base64.StdEncoding.EncodeToString(pinBytes)

	// Missing PSK for non-TCP node on iOS must fail.
	_, err = profile.BuildAppProfile(profile.AppProfileRequest{
		Platform: profile.AppPlatformIOS,
		Nodes: []profile.AppNodeInput{
			{Name: "Tokyo", Server: "198.51.100.10:15300", Transport: "udp"},
		},
	})
	require.Error(t, err)

	// Process rule on iOS must fail.
	_, err = profile.BuildAppProfile(profile.AppProfileRequest{
		Platform: profile.AppPlatformIOS,
		Nodes: []profile.AppNodeInput{
			{Name: "Tokyo", Server: "198.51.100.10:15300", PSK: pskHex},
		},
		UserRules: []profile.AppUserRule{
			{Kind: "PROCESS-NAME", Pattern: "Safari", Outbound: profile.GroupDefault},
		},
	})
	require.ErrorIs(t, err, profile.ErrUnsupportedProcessRule)

	req := profile.AppProfileRequest{
		Platform:     profile.AppPlatformIOS,
		OutboundMode: "rule",
		Nodes: []profile.AppNodeInput{
			{
				Name:       "Edge-Auto",
				Server:     "198.51.100.10:443",
				Password:   "auto-secret",
				PSK:        pskHex,
				Transport:  "auto",
				Obfs:       true,
				ObfsPrefix: "tls",
				SNI:        "edge.example.com",
				Pin:        "SHA-256:" + pskHex,
			},
			{
				Name:      "Edge-TCP",
				Server:    "198.51.100.11:443",
				Password:  "tcp-secret",
				Transport: "tcp",
				SNI:       "tcp.example.com",
				Pin:       pskHex,
			},
			{
				Name:        "Edge-UDP",
				Server:      "198.51.100.12:15300",
				Password:    "udp-keychain-secret",
				PSK:         pskHex,
				ViaPassword: "via-keychain-secret",
				ViaPSK:      pskHex,
				Transport:   "udp",
			},
			{
				Name:      "Edge-FakeTCP",
				Server:    "198.51.100.13:443",
				Password:  "faketcp-keychain-secret",
				PSK:       pskHex,
				Transport: "faketcp",
			},
			{
				Name:    "Disabled-Node",
				Server:  "198.51.100.99:443",
				PSK:     pskHex,
				Enabled: new(false),
			},
		},
		SelectedMembers: map[string]string{
			profile.GroupDefault: "Edge-Auto",
		},
		UserRules: []profile.AppUserRule{
			{Kind: "DOMAIN-SUFFIX", Pattern: "corp.example", Outbound: "Edge-Auto"},
		},
		TUN: profile.AppTUNInput{
			Stack:              "system",
			IncludeAllNetworks: true,
			ConservativeMTU:    true,
		},
		CacheFilePath:     "/private/caches/cache.db",
		OOMMemoryLimitMB:  50,
		OOMSafetyMarginMB: 5,
	}

	reqBytes, err := json.Marshal(req)
	require.NoError(t, err)
	respBytes, err := profile.BuildAppProfileJSON(reqBytes)
	require.NoError(t, err)

	var resp profile.AppProfileResponse
	require.NoError(t, json.Unmarshal(respBytes, &resp))
	assert.Equal(t, []string{"198.51.100.10", "198.51.100.11", "198.51.100.12", "198.51.100.13"}, resp.ServerHosts)

	var doc map[string]any
	require.NoError(t, json.Unmarshal([]byte(resp.ConfigJSON), &doc))

	logDoc := doc["log"].(map[string]any)
	assert.Equal(t, "warn", logDoc["level"])

	inbounds := doc["inbounds"].([]any)
	require.Len(t, inbounds, 1)
	tunIn := inbounds[0].(map[string]any)
	assert.Equal(t, "gvisor", tunIn["stack"], "include_all_networks must force gvisor on iOS")
	assert.Equal(t, float64(1280), tunIn["mtu"])
	assert.Len(t, tunIn["address"].([]any), 2)

	dnsDoc := doc["dns"].(map[string]any)
	assert.Equal(t, float64(profile.DefaultIOSDNSCacheCapacity), dnsDoc["cache_capacity"])

	services := doc["services"].([]any)
	require.Len(t, services, 1)
	oom := services[0].(map[string]any)
	assert.Equal(t, "50MB", oom["memory_limit"])
	assert.Equal(t, "5MB", oom["safety_margin"])

	routeDoc := doc["route"].(map[string]any)
	rules := routeDoc["rules"].([]any)
	firstRule := rules[0].(map[string]any)
	assert.Equal(t, float64(6), firstRule["ip_version"])
	assert.Equal(t, "reject", firstRule["action"])

	outbounds := doc["outbounds"].([]any)
	byTag := make(map[string]map[string]any, len(outbounds))
	for _, item := range outbounds {
		m := item.(map[string]any)
		if tag, ok := m["tag"].(string); ok {
			byTag[tag] = m
		}
	}
	assert.Nil(t, byTag["Disabled-Node"])
	assert.Nil(t, byTag["Edge-Auto::tsubasa"]["password"])
	assert.Equal(t, pskHex, byTag["Edge-Auto::tsubasa"]["psk"])
	assert.Nil(t, byTag["Edge-UDP"]["password"])
	assert.Nil(t, byTag["Edge-UDP"]["via_password"])
	assert.Equal(t, pskHex, byTag["Edge-UDP"]["psk"])
	assert.Equal(t, pskHex, byTag["Edge-UDP"]["via_psk"])
	assert.Nil(t, byTag["Edge-FakeTCP"]["password"])
	assert.Equal(t, pskHex, byTag["Edge-FakeTCP"]["psk"])
	assert.Equal(t, float64(0), byTag["Edge-Auto::anytls"]["min_idle_session"])
	assert.Equal(t, []any{wantPinB64}, byTag["Edge-Auto::anytls"]["tls"].(map[string]any)["certificate_public_key_sha256"])
	assert.Equal(t, "Edge-Auto", byTag[profile.GroupDefault]["default"])

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(resp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))
}

func TestBuildAppProfileWindowsAndMacOSAndDelayProbe(t *testing.T) {
	const pskHex = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
	rulesetDir := t.TempDir()
	for _, f := range []string{"geosite-cn.srs", "geoip-cn.srs", "geosite-ai.srs"} {
		require.NoError(t, os.WriteFile(filepath.Join(rulesetDir, f), []byte("placeholder"), 0o600))
	}

	// Windows TUN mode emits both mixed-in (set_system_proxy=false) and tun-in.
	winResp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform:     profile.AppPlatformWindows,
		InboundMode:  "tun",
		OutboundMode: "Global",
		MixedPort:    17890,
		Nodes: []profile.AppNodeInput{
			{Name: "Win-Auto", Server: "198.51.100.20:443", Password: "pw", PSK: pskHex, Transport: "auto"},
			{Name: "Win-TCP", Server: "198.51.100.21:443", Password: "pw2", Transport: "tcp"},
		},
		UserRules: []profile.AppUserRule{
			{Kind: "PROCESS-NAME", Pattern: "curl.exe", Outbound: profile.GroupAI},
		},
		TUN: profile.AppTUNInput{
			InterfaceName: "TsubasaX",
			MTU:           1500,
			Stack:         "mixed",
		},
		RulesetDir: rulesetDir,
	})
	require.NoError(t, err)

	var winDoc map[string]any
	require.NoError(t, json.Unmarshal([]byte(winResp.ConfigJSON), &winDoc))
	winInbounds := winDoc["inbounds"].([]any)
	require.Len(t, winInbounds, 2)
	assert.Equal(t, false, winInbounds[0].(map[string]any)["set_system_proxy"])
	assert.Equal(t, float64(17890), winInbounds[0].(map[string]any)["listen_port"])
	assert.Equal(t, "TsubasaX", winInbounds[1].(map[string]any)["interface_name"])

	// macOS emits route_exclude_address and relative rulesets when ruleset_dir is empty.
	macResp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform: profile.AppPlatformMacOS,
		AllowLAN: true,
		Nodes: []profile.AppNodeInput{
			{Name: "Mac-UDP", Server: "198.51.100.22:15300", PSK: pskHex, Transport: "udp"},
		},
		TUN: profile.AppTUNInput{
			ExcludeLocalAndContinuity: true,
			MTU:                       1500,
		},
	})
	require.NoError(t, err)
	var macDoc map[string]any
	require.NoError(t, json.Unmarshal([]byte(macResp.ConfigJSON), &macDoc))
	macInbounds := macDoc["inbounds"].([]any)
	require.Len(t, macInbounds, 2)
	assert.Equal(t, "0.0.0.0", macInbounds[0].(map[string]any)["listen"])
	assert.NotEmpty(t, macInbounds[1].(map[string]any)["route_exclude_address"])
	macRoute := macDoc["route"].(map[string]any)
	assert.Len(t, macRoute["rule_set"].([]any), 3)

	// Delay probe profile has zero inbounds, no fallback/urltest groups, tcp->anytls, auto->udp tsubasa.
	probeResp, err := profile.BuildDelayProbeProfile(profile.DelayProbeProfileRequest{
		Platform: profile.AppPlatformWindows,
		Nodes: []profile.AppNodeInput{
			{Name: "Win-Auto", Server: "198.51.100.20:443", Password: "pw", PSK: pskHex, Transport: "auto"},
			{Name: "Win-TCP", Server: "198.51.100.21:443", Password: "pw2", Transport: "tcp"},
			{Name: "Ignored", Server: "198.51.100.99:443", Password: "pw3", Transport: "udp"},
		},
		TargetNodes: []string{"Win-Auto", "Win-TCP"},
		ControlAddr: "127.0.0.1:0",
		BearerToken: "probe-token",
	})
	require.NoError(t, err)
	assert.Equal(t, []string{"198.51.100.20", "198.51.100.21"}, probeResp.ServerHosts)

	var probeDoc struct {
		Inbounds  []any            `json:"inbounds"`
		Outbounds []map[string]any `json:"outbounds"`
	}
	require.NoError(t, json.Unmarshal([]byte(probeResp.ConfigJSON), &probeDoc))
	assert.Empty(t, probeDoc.Inbounds)

	probeByTag := make(map[string]map[string]any, len(probeDoc.Outbounds))
	for _, ob := range probeDoc.Outbounds {
		if tag, ok := ob["tag"].(string); ok {
			probeByTag[tag] = ob
		}
		assert.NotEqual(t, "fallback", ob["type"], "delay probe must not spawn PostStart fallback groups")
		assert.NotEqual(t, "urltest", ob["type"], "delay probe must not spawn PostStart urltest groups")
	}
	assert.Equal(t, "tsubasa", probeByTag["Win-Auto"]["type"])
	assert.Equal(t, "udp", probeByTag["Win-Auto"]["transport"])
	assert.Equal(t, "anytls", probeByTag["Win-TCP"]["type"])
	assert.Nil(t, probeByTag["Ignored"])

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(probeResp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))
}
