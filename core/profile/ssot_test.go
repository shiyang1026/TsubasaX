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
	"github.com/shiyang1026/TsubasaX/core/ruleset"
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

	// Delay probe profile has zero inbounds, no global urltest/fallback groups,
	// tcp->anytls, and auto keeps its internal per-node fallback group (tsubasa + anytls).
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
		assert.NotEqual(t, "urltest", ob["type"], "delay probe must not emit global urltest groups")
	}
	assert.Nil(t, probeByTag[profile.GroupAuto])
	assert.Nil(t, probeByTag[profile.GroupFallback])
	assert.Equal(t, "fallback", probeByTag["Win-Auto"]["type"])
	assert.Equal(t, []any{"Win-Auto::tsubasa", "Win-Auto::anytls"}, probeByTag["Win-Auto"]["outbounds"])
	assert.Equal(t, "tsubasa", probeByTag["Win-Auto::tsubasa"]["type"])
	assert.Equal(t, "udp", probeByTag["Win-Auto::tsubasa"]["transport"])
	assert.Equal(t, "anytls", probeByTag["Win-Auto::anytls"]["type"])
	assert.Equal(t, "anytls", probeByTag["Win-TCP"]["type"])
	assert.Equal(t, []any{"Win-Auto", "Win-TCP", profile.OutboundDirect}, probeByTag[profile.GroupDefault]["outbounds"])
	assert.Nil(t, probeByTag["Ignored"])

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(probeResp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))
}

func TestBuildAppProfileProtocolTuningAndCustomRuleSets(t *testing.T) {
	const pskHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	rulesetDir := t.TempDir()

	domainJSON := []byte(`{"version":3,"rules":[{"domain_suffix":["custom-block.example"]}]}`)
	domainPath := filepath.Join(rulesetDir, "custom-ads.json")
	require.NoError(t, os.WriteFile(domainPath, domainJSON, 0o600))

	ipJSON := []byte(`{"version":3,"rules":[{"ip_cidr":["203.0.113.0/24"]}]}`)
	ipSRS, err := ruleset.ValidateAndCompileRuleSet(context.Background(), ipJSON, ruleset.FormatSource)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(filepath.Join(rulesetDir, "custom-cidr.srs"), ipSRS, 0o600))

	resp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform: profile.AppPlatformWindows,
		ProtocolDefaults: &profile.AppProtocolOptions{
			Paths:             new(3),
			Hop:               "45s",
			FEC:               new(true),
			FECMinRedundancy:  new(4),
			FECResidualTarget: new(0.01),
			HARQ:              new(true),
			UDPOverStream:     new(false),
			MaxRate:           "80M",
			ConnWindow:        new(uint64(4 << 20)),
			MTU:               new(1350),
			HTTP3Downgrade:    new(true),
			FallbackTimeout:   "6s",
		},
		Nodes: []profile.AppNodeInput{
			{
				Name:      "UDP-Override",
				Server:    "198.51.100.10:15300",
				Password:  "pw1",
				PSK:       pskHex,
				Transport: "udp",
				Look:      "quic",
				SNI:       "edge.example.com",
				Also:      []string{"2001:db8::1", "198.51.100.11:8443"},
				Protocol: &profile.AppProtocolOptions{
					Paths:          new(2),
					MaxRate:        "0",
					HTTP3Downgrade: new(false),
					Rests:          new(true),
				},
			},
			{
				Name:      "Auto-Defaults",
				Server:    "198.51.100.20:443",
				Password:  "pw2",
				PSK:       pskHex,
				Transport: "auto",
			},
		},
		CustomRuleSets: []profile.AppCustomRuleSet{
			{Tag: "custom-ads", URL: "https://example.com/ads.json", Format: "source", Reject: true},
			{Tag: "custom-cidr", URL: "https://example.com/cidr.srs", Format: "binary", Outbound: profile.OutboundDirect},
			{Tag: "custom-not-downloaded", URL: "https://example.com/missing.srs", Format: "binary", Outbound: profile.GroupDefault},
		},
		RulesetDir: rulesetDir,
	})
	require.NoError(t, err)

	var doc map[string]any
	require.NoError(t, json.Unmarshal([]byte(resp.ConfigJSON), &doc))

	outbounds := doc["outbounds"].([]any)
	byTag := make(map[string]map[string]any, len(outbounds))
	for _, item := range outbounds {
		m := item.(map[string]any)
		if tag, ok := m["tag"].(string); ok {
			byTag[tag] = m
		}
	}

	udpOb := byTag["UDP-Override"]
	require.NotNil(t, udpOb)
	assert.Equal(t, float64(2), udpOb["paths"])
	assert.Equal(t, "45s", udpOb["hop"])
	assert.Equal(t, true, udpOb["fec"])
	assert.Equal(t, float64(4), udpOb["fec_min_redundancy"])
	assert.Equal(t, 0.01, udpOb["fec_residual_target"])
	assert.Equal(t, true, udpOb["harq"])
	assert.Equal(t, false, udpOb["udp_over_stream"])
	assert.Equal(t, "0", udpOb["max_rate"])
	assert.Equal(t, float64(4<<20), udpOb["conn_window"])
	assert.Equal(t, float64(1350), udpOb["mtu"])
	assert.Equal(t, false, udpOb["http3_downgrade"])
	assert.Equal(t, true, udpOb["rests"])
	assert.Equal(t, []any{"2001:db8::1", "198.51.100.11:8443"}, udpOb["also"])

	autoPrimary := byTag["Auto-Defaults::tsubasa"]
	require.NotNil(t, autoPrimary)
	assert.Equal(t, float64(3), autoPrimary["paths"])
	assert.Equal(t, "80M", autoPrimary["max_rate"])
	assert.Equal(t, true, autoPrimary["http3_downgrade"])

	routeDoc := doc["route"].(map[string]any)
	ruleSets := routeDoc["rule_set"].([]any)
	require.Len(t, ruleSets, 2)

	// Verify pure-domain custom ruleset injected into DNS rules while pure-IP ruleset is not.
	dnsDoc := doc["dns"].(map[string]any)
	dnsRules := dnsDoc["rules"].([]any)
	var hasAdsDNS, hasCIDRDNS bool
	for _, raw := range dnsRules {
		m := raw.(map[string]any)
		if rs, ok := m["rule_set"].([]any); ok {
			for _, tag := range rs {
				if tag == "custom-ads" {
					hasAdsDNS = true
					assert.Equal(t, "reject", m["action"])
				}
				if tag == "custom-cidr" {
					hasCIDRDNS = true
				}
			}
		}
	}
	assert.True(t, hasAdsDNS)
	assert.False(t, hasCIDRDNS)

	// Full sing-box + tsubasa config validation must succeed!
	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(resp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))

	// Global protocol_defaults.rests=true applies only to eligible look=quic (!hasVia) nodes,
	// without breaking plain UDP or via nodes.
	globalRestsResp, err := profile.BuildAppProfile(profile.AppProfileRequest{
		Platform: profile.AppPlatformWindows,
		ProtocolDefaults: &profile.AppProtocolOptions{
			Rests: new(true),
		},
		Nodes: []profile.AppNodeInput{
			{Name: "Quic-Node", Server: "198.51.100.30:443", PSK: pskHex, Transport: "udp", Look: "quic", SNI: "q.example.com"},
			{Name: "Plain-Node", Server: "198.51.100.31:15300", PSK: pskHex, Transport: "udp"},
			{Name: "Via-Quic-Node", Server: "198.51.100.32:443", PSK: pskHex, ViaPSK: pskHex, Transport: "udp", Look: "quic", SNI: "v.example.com"},
		},
	})
	require.NoError(t, err)
	var globalRestsDoc map[string]any
	require.NoError(t, json.Unmarshal([]byte(globalRestsResp.ConfigJSON), &globalRestsDoc))
	restsByTag := make(map[string]map[string]any)
	for _, item := range globalRestsDoc["outbounds"].([]any) {
		m := item.(map[string]any)
		if tag, ok := m["tag"].(string); ok {
			restsByTag[tag] = m
		}
	}
	assert.Equal(t, true, restsByTag["Quic-Node"]["rests"])
	assert.Nil(t, restsByTag["Plain-Node"]["rests"])
	assert.Nil(t, restsByTag["Via-Quic-Node"]["rests"])
	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           []byte(globalRestsResp.ConfigJSON),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))
}
