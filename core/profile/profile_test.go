package profile_test

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"slices"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func testDirectNode(tag string) profile.NodeOutbound {
	return profile.NodeOutbound{
		Tag: tag,
		Raw: json.RawMessage(`{"type":"direct"}`),
	}
}

func TestProfileBuildValidatesDualModeInboundsAndDNSVariants(t *testing.T) {
	caps := engine.BuildCapabilities()

	rsMgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     t.TempDir(),
		Cadence: ruleset.CadenceManual,
	})
	require.NoError(t, err)
	_, err = rsMgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	cases := []struct {
		name    string
		require bool
		cfg     profile.Config
	}{
		{
			name:    "desktop system proxy with doh fakeip and process rule",
			require: true,
			cfg: profile.Config{
				Platform:     profile.PlatformDesktop,
				InboundMode:  profile.InboundSystemProxy,
				OutboundMode: profile.ModeRule,
				Nodes:        []profile.NodeOutbound{testDirectNode("hk-01"), testDirectNode("jp-01")},
				RuleSets:     rsMgr.RuleSetOptions(),
				UserRules: []profile.UserRule{
					{DomainSuffix: []string{"corp.internal"}, Outbound: profile.OutboundDirect},
					{ProcessName: []string{"curl", "curl.exe"}, Outbound: profile.GroupAI},
				},
				CustomGroups: []profile.CustomGroup{
					{
						Tag:       "负载均衡",
						Type:      "loadbalance",
						Outbounds: []string{"hk-01", "jp-01"},
						Strategy:  "round-robin",
					},
				},
				DNS: profile.DNSConfig{
					RemoteProtocol: profile.DNSProtocolDoH,
					DirectProtocol: profile.DirectDNSDoH,
				},
				ControlAPI: profile.ControlAPIConfig{
					Listen: "127.0.0.1:0",
					Secret: "unit-test-secret",
				},
				LogDisabled: true,
			},
		},
		{
			name:    "desktop tun with dot ipv6 and global mode",
			require: true,
			cfg: profile.Config{
				Platform:     profile.PlatformDesktop,
				InboundMode:  profile.InboundTUN,
				OutboundMode: profile.ModeGlobal,
				Nodes:        []profile.NodeOutbound{testDirectNode("us-01")},
				RuleSets:     rsMgr.RuleSetOptions(),
				TUN: profile.TUNConfig{
					AutoRoute:   true,
					StrictRoute: true,
					Stack:       "mixed",
				},
				DNS: profile.DNSConfig{
					RemoteProtocol: profile.DNSProtocolDoT,
					DirectProtocol: profile.DirectDNSDoT,
					EnableIPv6:     true,
				},
				LogDisabled: true,
			},
		},
		{
			name:    "both inbounds with doq dns when with_quic enabled",
			require: slices.Contains(caps.BuildTags, "with_quic"),
			cfg: profile.Config{
				Platform:     profile.PlatformDesktop,
				InboundMode:  profile.InboundBoth,
				OutboundMode: profile.ModeDirect,
				Nodes:        []profile.NodeOutbound{testDirectNode("sg-01")},
				RuleSets:     rsMgr.RuleSetOptions(),
				DNS: profile.DNSConfig{
					RemoteProtocol: profile.DNSProtocolDoQ,
					DirectProtocol: profile.DirectDNSDoH,
				},
				LogDisabled: true,
			},
		},
		{
			name:    "mobile ios tun without process rules and empty node pool",
			require: true,
			cfg: profile.Config{
				Platform:     profile.PlatformIOS,
				InboundMode:  profile.InboundTUN,
				OutboundMode: profile.ModeRule,
				RuleSets:     rsMgr.RuleSetOptions(),
				DNS: profile.DNSConfig{
					RemoteProtocol: profile.DNSProtocolDoH,
				},
				LogDisabled: true,
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if !tc.require {
				t.Skip("build tag not enabled")
			}
			raw, buildErr := profile.Build(tc.cfg)
			require.NoError(t, buildErr)

			checkErr := engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON: raw,
				WorkingDir: t.TempDir(),
				TempDir:    t.TempDir(),
			})
			require.NoError(t, checkErr, "generated config:\n%s", string(raw))
		})
	}
}

func TestProfileRejectsProcessRuleOnMobileAndPreservesRuleOrder(t *testing.T) {
	_, err := profile.Build(profile.Config{
		Platform:    profile.PlatformIOS,
		InboundMode: profile.InboundTUN,
		UserRules: []profile.UserRule{
			{ProcessName: []string{"Safari"}, Outbound: profile.OutboundDirect},
		},
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "process_name")

	rsMgr, err := ruleset.NewManager(ruleset.Config{Dir: t.TempDir(), Cadence: ruleset.CadenceManual})
	require.NoError(t, err)
	_, err = rsMgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	raw, err := profile.Build(profile.Config{
		Platform:    profile.PlatformDesktop,
		InboundMode: profile.InboundSystemProxy,
		Nodes:       []profile.NodeOutbound{testDirectNode("n1")},
		RuleSets:    rsMgr.RuleSetOptions(),
		UserRules: []profile.UserRule{
			{Domain: []string{"baidu.com"}, Outbound: profile.GroupAI},
		},
	})
	require.NoError(t, err)

	var parsed struct {
		Route struct {
			FindProcess bool             `json:"find_process"`
			Rules       []map[string]any `json:"rules"`
		} `json:"route"`
	}
	require.NoError(t, json.Unmarshal(raw, &parsed))
	assert.True(t, parsed.Route.FindProcess)

	userIdx := -1
	ruleSetIdx := -1
	for i, r := range parsed.Route.Rules {
		if _, ok := r["domain"]; ok && userIdx == -1 {
			userIdx = i
		}
		if _, ok := r["rule_set"]; ok && ruleSetIdx == -1 {
			ruleSetIdx = i
		}
	}
	require.Greater(t, userIdx, 0, "user rule must follow sniff/hijack/clash_mode")
	require.Greater(t, ruleSetIdx, userIdx, "user custom rule must precede community .srs rule-sets")

	// Reject JSON null outbound and non-IP bootstrap server.
	_, err = profile.Build(profile.Config{
		Nodes: []profile.NodeOutbound{{Tag: "bad", Raw: json.RawMessage("null")}},
	})
	require.Error(t, err)

	_, err = profile.Build(profile.Config{
		DNS: profile.DNSConfig{BootstrapServer: "dns.example.com"},
	})
	require.Error(t, err)

	// Verify Global mode and user proxy domain rules have non-A/AAAA fallback to dns-remote (no leak to dns-direct).
	var dnsDoc struct {
		DNS struct {
			Rules []map[string]any `json:"rules"`
		} `json:"dns"`
		Route struct {
			Rules []map[string]any `json:"rules"`
		} `json:"route"`
	}
	require.NoError(t, json.Unmarshal(raw, &dnsDoc))
	var hasGlobalRemoteFallback, hasUserRemoteFallback, hasPrivateDirect bool
	for _, dr := range dnsDoc.DNS.Rules {
		if dr["clash_mode"] == "Global" && dr["query_type"] == nil && dr["server"] == profile.DNSServerRemote {
			hasGlobalRemoteFallback = true
		}
		if dr["domain"] != nil && dr["query_type"] == nil && dr["server"] == profile.DNSServerRemote {
			hasUserRemoteFallback = true
		}
	}
	for _, rr := range dnsDoc.Route.Rules {
		if rr["ip_is_private"] == true && rr["outbound"] == profile.OutboundDirect {
			hasPrivateDirect = true
		}
	}
	assert.True(t, hasGlobalRemoteFallback, "Global mode must route non-A/AAAA DNS queries to dns-remote")
	assert.True(t, hasUserRemoteFallback, "user proxy domain rule must route non-A/AAAA DNS queries to dns-remote")
	assert.True(t, hasPrivateDirect, "ip_is_private must route directly to direct outbound")
}

func TestProfileFakeIPTTLAndLocalDomainBypass(t *testing.T) {
	rsMgr, err := ruleset.NewManager(ruleset.Config{Dir: t.TempDir(), Cadence: ruleset.CadenceManual})
	require.NoError(t, err)
	_, err = rsMgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	wantSuffixes := make([]any, len(profile.LocalDomainSuffixes()))
	for i, s := range profile.LocalDomainSuffixes() {
		wantSuffixes[i] = s
	}

	cases := []struct {
		name               string
		dnsCfg             profile.DNSConfig
		wantLocalTag       string
		wantLocalServerAdd bool
		wantDirectLocal    bool
		wantFakeIPCount    int
		wantQueryTypes     []any
	}{
		{
			name: "default empty bootstrap reuses dns-bootstrap as local resolver",
			dnsCfg: profile.DNSConfig{
				RemoteProtocol: profile.DNSProtocolDoH,
				DirectProtocol: profile.DirectDNSDoH,
			},
			wantLocalTag:       profile.DNSServerBootstrap,
			wantLocalServerAdd: false,
			wantDirectLocal:    true,
			wantFakeIPCount:    3,
			wantQueryTypes:     []any{"A"},
		},
		{
			name: "explicit bootstrap ip with ipv6 adds dedicated dns-local server",
			dnsCfg: profile.DNSConfig{
				BootstrapServer: "223.5.5.5",
				RemoteProtocol:  profile.DNSProtocolDoH,
				DirectProtocol:  profile.DirectDNSDoH,
				EnableIPv6:      true,
			},
			wantLocalTag:       profile.DNSServerLocal,
			wantLocalServerAdd: true,
			wantDirectLocal:    true,
			wantFakeIPCount:    3,
			wantQueryTypes:     []any{"A", "AAAA"},
		},
		{
			name: "explicit bootstrap ip with local direct reuses dns-direct without duplicate direct rule",
			dnsCfg: profile.DNSConfig{
				BootstrapServer: "223.5.5.5",
				RemoteProtocol:  profile.DNSProtocolDoH,
				DirectProtocol:  profile.DirectDNSLocal,
			},
			wantLocalTag:       profile.DNSServerDirect,
			wantLocalServerAdd: false,
			wantDirectLocal:    false,
			wantFakeIPCount:    3,
			wantQueryTypes:     []any{"A"},
		},
		{
			name: "disable fakeip keeps local domain bypass without fakeip rules",
			dnsCfg: profile.DNSConfig{
				DisableFakeIP:   true,
				BootstrapServer: "223.5.5.5",
				RemoteProtocol:  profile.DNSProtocolDoH,
				DirectProtocol:  profile.DirectDNSDoH,
			},
			wantLocalTag:       profile.DNSServerLocal,
			wantLocalServerAdd: true,
			wantDirectLocal:    true,
			wantFakeIPCount:    0,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw, buildErr := profile.Build(profile.Config{
				Platform:     profile.PlatformDesktop,
				InboundMode:  profile.InboundTUN,
				OutboundMode: profile.ModeRule,
				Nodes:        []profile.NodeOutbound{testDirectNode("hk-01")},
				RuleSets:     rsMgr.RuleSetOptions(),
				UserRules: []profile.UserRule{
					{DomainSuffix: []string{"vpn.internal"}, Outbound: profile.GroupAI},
				},
				DNS:         tc.dnsCfg,
				LogDisabled: true,
			})
			require.NoError(t, buildErr)
			require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON: raw,
				WorkingDir: t.TempDir(),
				TempDir:    t.TempDir(),
			}))

			var doc struct {
				DNS struct {
					Servers []map[string]any `json:"servers"`
					Rules   []map[string]any `json:"rules"`
				} `json:"dns"`
				Route struct {
					Rules []map[string]any `json:"rules"`
				} `json:"route"`
			}
			require.NoError(t, json.Unmarshal(raw, &doc))

			var hasDedicatedLocal bool
			for _, srv := range doc.DNS.Servers {
				if srv["tag"] == profile.DNSServerLocal && srv["type"] == "local" {
					hasDedicatedLocal = true
				}
			}
			assert.Equal(t, tc.wantLocalServerAdd, hasDedicatedLocal)

			fakeIPRuleCount := 0
			directLocalIdx := -1
			directAllIdx := -1
			globalLocalIdx := -1
			globalProxyIdx := -1
			userRuleIdx := -1
			localRuleIdx := -1
			cnRuleIdx := -1
			fallbackFakeIPIdx := -1
			for i, dr := range doc.DNS.Rules {
				if dr["server"] == profile.DNSServerFakeIP {
					fakeIPRuleCount++
					assert.Equal(t, float64(profile.DefaultFakeIPTTL), dr["rewrite_ttl"], "fakeip rule[%d] must set rewrite_ttl", i)
					assert.Equal(t, tc.wantQueryTypes, dr["query_type"])
					if dr["clash_mode"] == nil && dr["domain_suffix"] == nil {
						fallbackFakeIPIdx = i
					}
				}
				if dr["clash_mode"] == string(profile.ModeDirect) && dr["server"] == tc.wantLocalTag && slices.Equal(toStringSlice(dr["domain_suffix"]), profile.LocalDomainSuffixes()) {
					directLocalIdx = i
				}
				if dr["clash_mode"] == string(profile.ModeDirect) && dr["domain_suffix"] == nil && dr["server"] == profile.DNSServerDirect {
					directAllIdx = i
				}
				if dr["clash_mode"] == string(profile.ModeGlobal) && dr["server"] == tc.wantLocalTag && slices.Equal(toStringSlice(dr["domain_suffix"]), profile.LocalDomainSuffixes()) {
					globalLocalIdx = i
				}
				if dr["clash_mode"] == string(profile.ModeGlobal) && dr["domain_suffix"] == nil && globalProxyIdx == -1 {
					globalProxyIdx = i
				}
				if slices.Equal(toStringSlice(dr["domain_suffix"]), []string{"vpn.internal"}) && userRuleIdx == -1 {
					userRuleIdx = i
				}
				if dr["clash_mode"] == nil && dr["server"] == tc.wantLocalTag && slices.Equal(toStringSlice(dr["domain_suffix"]), profile.LocalDomainSuffixes()) {
					localRuleIdx = i
				}
				if dr["rule_set"] != nil && dr["server"] == profile.DNSServerDirect {
					cnRuleIdx = i
				}
			}
			assert.Equal(t, tc.wantFakeIPCount, fakeIPRuleCount)
			require.NotEqual(t, -1, directAllIdx)
			if tc.wantDirectLocal {
				require.NotEqual(t, -1, directLocalIdx)
				assert.Less(t, directLocalIdx, directAllIdx)
			} else {
				assert.Equal(t, -1, directLocalIdx)
			}
			require.NotEqual(t, -1, globalLocalIdx)
			require.NotEqual(t, -1, globalProxyIdx)
			assert.Less(t, globalLocalIdx, globalProxyIdx)
			require.NotEqual(t, -1, userRuleIdx)
			require.NotEqual(t, -1, localRuleIdx)
			require.NotEqual(t, -1, cnRuleIdx)
			assert.Less(t, userRuleIdx, localRuleIdx)
			assert.Less(t, localRuleIdx, cnRuleIdx)
			if tc.wantFakeIPCount > 0 {
				require.NotEqual(t, -1, fallbackFakeIPIdx)
				assert.Less(t, localRuleIdx, fallbackFakeIPIdx)
			}

			routeDirectResolveIdx := -1
			routeDirectAllIdx := -1
			routeGlobalPrivateIdx := -1
			routeGlobalResolveIdx := -1
			routeGlobalLocalDirectIdx := -1
			routeGlobalDefaultIdx := -1
			routeUserIdx := -1
			routeRuleResolveIdx := -1
			routeRuleLocalDirectIdx := -1
			routeRuleSetIdx := -1
			for i, rr := range doc.Route.Rules {
				isLocalSuffixes := assert.ObjectsAreEqual(wantSuffixes, rr["domain_suffix"])
				switch {
				case rr["clash_mode"] == string(profile.ModeDirect) && rr["action"] == "resolve" && rr["server"] == tc.wantLocalTag && isLocalSuffixes:
					routeDirectResolveIdx = i
				case rr["clash_mode"] == string(profile.ModeDirect) && rr["outbound"] == profile.OutboundDirect:
					routeDirectAllIdx = i
				case rr["clash_mode"] == string(profile.ModeGlobal) && rr["ip_is_private"] == true && rr["outbound"] == profile.OutboundDirect:
					routeGlobalPrivateIdx = i
				case rr["clash_mode"] == string(profile.ModeGlobal) && rr["action"] == "resolve" && rr["server"] == tc.wantLocalTag && isLocalSuffixes:
					routeGlobalResolveIdx = i
				case rr["clash_mode"] == string(profile.ModeGlobal) && rr["outbound"] == profile.OutboundDirect && isLocalSuffixes:
					routeGlobalLocalDirectIdx = i
				case rr["clash_mode"] == string(profile.ModeGlobal) && rr["outbound"] == profile.GroupDefault:
					routeGlobalDefaultIdx = i
				case rr["clash_mode"] == nil && slices.Equal(toStringSlice(rr["domain_suffix"]), []string{"vpn.internal"}):
					routeUserIdx = i
				case rr["clash_mode"] == nil && rr["action"] == "resolve" && rr["server"] == tc.wantLocalTag && isLocalSuffixes:
					routeRuleResolveIdx = i
				case rr["clash_mode"] == nil && rr["outbound"] == profile.OutboundDirect && isLocalSuffixes:
					routeRuleLocalDirectIdx = i
				case rr["rule_set"] != nil && routeRuleSetIdx == -1:
					routeRuleSetIdx = i
				}
			}
			require.NotEqual(t, -1, routeDirectResolveIdx)
			require.NotEqual(t, -1, routeDirectAllIdx)
			assert.Less(t, routeDirectResolveIdx, routeDirectAllIdx)
			require.NotEqual(t, -1, routeGlobalPrivateIdx)
			require.NotEqual(t, -1, routeGlobalResolveIdx)
			require.NotEqual(t, -1, routeGlobalLocalDirectIdx)
			require.NotEqual(t, -1, routeGlobalDefaultIdx)
			assert.Less(t, routeGlobalPrivateIdx, routeGlobalDefaultIdx)
			assert.Less(t, routeGlobalResolveIdx, routeGlobalLocalDirectIdx)
			assert.Less(t, routeGlobalLocalDirectIdx, routeGlobalDefaultIdx)
			require.NotEqual(t, -1, routeUserIdx)
			require.NotEqual(t, -1, routeRuleResolveIdx)
			require.NotEqual(t, -1, routeRuleLocalDirectIdx)
			require.NotEqual(t, -1, routeRuleSetIdx)
			assert.Less(t, routeUserIdx, routeRuleResolveIdx)
			assert.Less(t, routeRuleResolveIdx, routeRuleLocalDirectIdx)
			assert.Less(t, routeRuleLocalDirectIdx, routeRuleSetIdx)
		})
	}
}

func toStringSlice(raw any) []string {
	items, ok := raw.([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(items))
	for _, item := range items {
		s, isStr := item.(string)
		if !isStr {
			return nil
		}
		out = append(out, s)
	}
	return out
}

func TestProfileIOSLowMemoryDefaults(t *testing.T) {
	raw, err := profile.Build(profile.Config{
		Platform:     profile.PlatformIOS,
		InboundMode:  profile.InboundTUN,
		OutboundMode: profile.ModeRule,
		Nodes:        []profile.NodeOutbound{testDirectNode("hk-01"), testDirectNode("jp-01")},
		LogDisabled:  true,
	})
	require.NoError(t, err)

	var doc map[string]any
	require.NoError(t, json.Unmarshal(raw, &doc))

	inbounds := doc["inbounds"].([]any)
	require.Len(t, inbounds, 1)
	tunIn := inbounds[0].(map[string]any)
	assert.Equal(t, "system", tunIn["stack"])
	assert.Equal(t, float64(profile.DefaultIOSTUNMTU), tunIn["mtu"])

	dnsDoc := doc["dns"].(map[string]any)
	assert.Equal(t, float64(profile.DefaultIOSDNSCacheCapacity), dnsDoc["cache_capacity"])

	services := doc["services"].([]any)
	require.Len(t, services, 1)
	oomSvc := services[0].(map[string]any)
	assert.Equal(t, "oom-killer", oomSvc["type"])
	assert.Equal(t, profile.ServiceOOMKiller, oomSvc["tag"])
	assert.Equal(t, "50MB", oomSvc["memory_limit"])
	assert.Equal(t, "8MB", oomSvc["safety_margin"])

	outbounds := doc["outbounds"].([]any)
	findGroup := func(tag string) map[string]any {
		for _, item := range outbounds {
			m := item.(map[string]any)
			if m["tag"] == tag {
				return m
			}
		}
		return nil
	}
	assert.Equal(t, "5m", findGroup(profile.GroupAuto)["interval"])
	assert.Equal(t, "5m", findGroup(profile.GroupFallback)["interval"])

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON: raw,
		WorkingDir: t.TempDir(),
		TempDir:    t.TempDir(),
	}))
}

func TestProfileTsubasaAutoAndTCPExpandToAnyTLS(t *testing.T) {
	const pinHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	pinBytes, err := hex.DecodeString(pinHex)
	require.NoError(t, err)
	wantPinB64 := base64.StdEncoding.EncodeToString(pinBytes)

	autoRaw := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.10:15300",
		"tcp_server": "198.51.100.10:443",
		"transport": "auto",
		"password": "secret-password",
		"sni": "edge.example.com",
		"tls_pin": "sha256:` + pinHex + `",
		"obfs": true,
		"obfs_prefix": "tls"
	}`)
	tcpRaw := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.11",
		"server_port": 443,
		"transport": "tcp",
		"password": "secret-tcp-password",
		"sni": "tcp.example.com",
		"tls_pin": "` + pinHex + `"
	}`)
	pskOnlyAutoRaw := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.12:15300",
		"transport": "auto",
		"psk": "` + pinHex + `"
	}`)

	raw, err := profile.Build(profile.Config{
		Platform:     profile.PlatformDesktop,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Nodes: []profile.NodeOutbound{
			{Tag: "edge-auto", Raw: autoRaw},
			{Tag: "edge-tcp", Raw: tcpRaw},
			{Tag: "edge-psk", Raw: pskOnlyAutoRaw},
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	var doc struct {
		Outbounds []map[string]any `json:"outbounds"`
	}
	require.NoError(t, json.Unmarshal(raw, &doc))

	byTag := make(map[string]map[string]any, len(doc.Outbounds))
	for _, ob := range doc.Outbounds {
		if tag, ok := ob["tag"].(string); ok {
			byTag[tag] = ob
		}
	}

	// Auto node expands into primary UDP tsubasa, fallback AnyTLS, and fallback group keeping original tag.
	primary := byTag["edge-auto::tsubasa"]
	require.NotNil(t, primary)
	assert.Equal(t, "tsubasa", primary["type"])
	assert.Equal(t, "udp", primary["transport"])
	assert.Nil(t, primary["tcp_server"])
	assert.Nil(t, primary["tls_pin"])

	fbAnyTLS := byTag["edge-auto::anytls"]
	require.NotNil(t, fbAnyTLS)
	assert.Equal(t, "anytls", fbAnyTLS["type"])
	assert.Equal(t, "198.51.100.10", fbAnyTLS["server"])
	assert.Equal(t, float64(443), fbAnyTLS["server_port"])
	assert.Equal(t, "secret-password", fbAnyTLS["password"])
	assert.Equal(t, float64(1), fbAnyTLS["min_idle_session"])
	tlsObj := fbAnyTLS["tls"].(map[string]any)
	assert.Equal(t, true, tlsObj["enabled"])
	assert.Equal(t, "edge.example.com", tlsObj["server_name"])
	assert.Equal(t, []any{wantPinB64}, tlsObj["certificate_public_key_sha256"])

	fbGroup := byTag["edge-auto"]
	require.NotNil(t, fbGroup)
	assert.Equal(t, "fallback", fbGroup["type"])
	assert.Equal(t, []any{"edge-auto::tsubasa", "edge-auto::anytls"}, fbGroup["outbounds"])
	assert.Equal(t, "8s", fbGroup["fallback_timeout"])

	// TCP node maps directly to AnyTLS outbound keeping original tag.
	directAnyTLS := byTag["edge-tcp"]
	require.NotNil(t, directAnyTLS)
	assert.Equal(t, "anytls", directAnyTLS["type"])
	assert.Equal(t, "198.51.100.11", directAnyTLS["server"])
	assert.Equal(t, float64(443), directAnyTLS["server_port"])

	// PSK-only auto node degrades cleanly to UDP tsubasa without AnyTLS.
	pskNode := byTag["edge-psk"]
	require.NotNil(t, pskNode)
	assert.Equal(t, "tsubasa", pskNode["type"])
	assert.Equal(t, "udp", pskNode["transport"])
	assert.Nil(t, byTag["edge-psk::anytls"])

	if !engine.IsLowMemory() {
		require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
			ConfigJSON:           raw,
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
		}))
	}

	// iOS sets min_idle_session to 0 to save background memory.
	iosRaw, err := profile.Build(profile.Config{
		Platform:     profile.PlatformIOS,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Nodes:        []profile.NodeOutbound{{Tag: "edge-tcp", Raw: tcpRaw}},
		LogDisabled:  true,
	})
	require.NoError(t, err)
	var iosDoc struct {
		Outbounds []map[string]any `json:"outbounds"`
	}
	require.NoError(t, json.Unmarshal(iosRaw, &iosDoc))
	for _, ob := range iosDoc.Outbounds {
		if ob["tag"] == "edge-tcp" {
			assert.Equal(t, float64(0), ob["min_idle_session"])
		}
	}

	// TCP without plaintext password must fail explicitly.
	_, err = profile.Build(profile.Config{
		Nodes: []profile.NodeOutbound{{
			Tag: "bad-tcp",
			Raw: json.RawMessage(`{"type":"tsubasa","server":"198.51.100.10:443","transport":"tcp","psk":"` + pinHex + `"}`),
		}},
	})
	require.Error(t, err)
}

func TestProfileAutoStripsPasswordOnPSKAndIOSAndCleansDegradedFields(t *testing.T) {
	const hex32 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	pinBytes, err := hex.DecodeString(hex32)
	require.NoError(t, err)
	wantPinB64 := base64.StdEncoding.EncodeToString(pinBytes)

	autoWithPSK := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.10:15300",
		"tcp_server": "198.51.100.10:443",
		"transport": "auto",
		"password": "plain-secret-for-anytls",
		"psk": "` + hex32 + `",
		"sni": "edge.example.com",
		"tls_pin": "SHA-256:` + hex32 + `",
		"fallback_timeout": "5s"
	}`)
	degradedViaAuto := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.11:15300",
		"tcp_server": "198.51.100.11:443",
		"transport": "auto",
		"psk": "` + hex32 + `",
		"password": "unused-plaintext-password",
		"via_psk": "` + hex32 + `",
		"via_password": "unused-via-password",
		"tls_pin": "sha-256:` + hex32 + `",
		"tls_insecure": true,
		"fallback_timeout": "5s"
	}`)
	degradedNoPWAuto := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.12:15300",
		"tcp_server": "198.51.100.12:443",
		"transport": "auto",
		"psk": "` + hex32 + `",
		"tls_pin": "sha256:` + hex32 + `",
		"tls_insecure": true,
		"fallback_timeout": "5s"
	}`)
	udpWithPSKAndPW := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.13:15300",
		"transport": "udp",
		"psk": "` + hex32 + `",
		"password": "plain-udp-password",
		"via_psk": "` + hex32 + `",
		"via_password": "plain-via-password"
	}`)
	faketcpWithPSKAndPW := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.14:443",
		"transport": "faketcp",
		"psk": "` + hex32 + `",
		"password": "plain-faketcp-password"
	}`)

	raw, err := profile.Build(profile.Config{
		Platform:     profile.PlatformIOS,
		InboundMode:  profile.InboundTUN,
		OutboundMode: profile.ModeRule,
		Nodes: []profile.NodeOutbound{
			{Tag: "ios-auto", Raw: autoWithPSK},
			{Tag: "ios-via", Raw: degradedViaAuto},
			{Tag: "ios-nopw", Raw: degradedNoPWAuto},
			{Tag: "ios-udp", Raw: udpWithPSKAndPW},
			{Tag: "ios-faketcp", Raw: faketcpWithPSKAndPW},
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	var doc struct {
		Outbounds []map[string]any `json:"outbounds"`
	}
	require.NoError(t, json.Unmarshal(raw, &doc))

	byTag := make(map[string]map[string]any, len(doc.Outbounds))
	for _, ob := range doc.Outbounds {
		if tag, ok := ob["tag"].(string); ok {
			byTag[tag] = ob
		}
	}

	primary := byTag["ios-auto::tsubasa"]
	require.NotNil(t, primary)
	assert.Equal(t, hex32, primary["psk"])
	assert.Nil(t, primary["password"], "primary tsubasa outbound must strip plaintext password when psk or iOS is active")
	assert.Nil(t, primary["tcp_server"])
	assert.Nil(t, primary["tls_pin"])
	assert.Nil(t, primary["tls_insecure"])
	assert.Nil(t, primary["fallback_timeout"])

	fbAnyTLS := byTag["ios-auto::anytls"]
	require.NotNil(t, fbAnyTLS)
	assert.Equal(t, "plain-secret-for-anytls", fbAnyTLS["password"])
	tlsObj := fbAnyTLS["tls"].(map[string]any)
	assert.Equal(t, []any{wantPinB64}, tlsObj["certificate_public_key_sha256"])

	fbGroup := byTag["ios-auto"]
	require.NotNil(t, fbGroup)
	assert.Equal(t, "5s", fbGroup["fallback_timeout"], "custom fallback_timeout must be forwarded to fallback group")

	for _, degradedTag := range []string{"ios-via", "ios-nopw"} {
		ob := byTag[degradedTag]
		require.NotNil(t, ob, degradedTag)
		assert.Equal(t, "udp", ob["transport"])
		assert.Nil(t, ob["password"])
		assert.Nil(t, ob["via_password"])
		assert.Nil(t, ob["tcp_server"])
		assert.Nil(t, ob["tls_pin"])
		assert.Nil(t, ob["tls_insecure"])
		assert.Nil(t, ob["fallback_timeout"])
	}

	for _, directTag := range []string{"ios-udp", "ios-faketcp"} {
		ob := byTag[directTag]
		require.NotNil(t, ob, directTag)
		assert.Equal(t, hex32, ob["psk"])
		assert.Nil(t, ob["password"], "%s must strip plaintext password when psk or iOS is active", directTag)
		assert.Nil(t, ob["via_password"], "%s must strip plaintext via_password when via_psk or iOS is active", directTag)
	}

	// Must pass full sing-box validation including under low-memory / iOS mode without ErrPlaintextPasswordDisallowed.
	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON:           raw,
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{tsubasa.Plugin()},
	}))
}

func TestProfileRejectsSyntheticAutoTagCollisions(t *testing.T) {
	autoRaw := json.RawMessage(`{
		"type": "tsubasa",
		"server": "198.51.100.10:443",
		"transport": "auto",
		"password": "secret"
	}`)

	cases := []struct {
		name  string
		nodes []profile.NodeOutbound
	}{
		{
			name: "colliding primary declared before auto node",
			nodes: []profile.NodeOutbound{
				testDirectNode("edge::tsubasa"),
				{Tag: "edge", Raw: autoRaw},
			},
		},
		{
			name: "colliding fallback declared before auto node",
			nodes: []profile.NodeOutbound{
				testDirectNode("edge::anytls"),
				{Tag: "edge", Raw: autoRaw},
			},
		},
		{
			name: "colliding primary declared after auto node",
			nodes: []profile.NodeOutbound{
				{Tag: "edge", Raw: autoRaw},
				testDirectNode("edge::tsubasa"),
			},
		},
		{
			name: "colliding fallback declared after auto node",
			nodes: []profile.NodeOutbound{
				{Tag: "edge", Raw: autoRaw},
				testDirectNode("edge::anytls"),
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := profile.Build(profile.Config{
				Platform:    profile.PlatformDesktop,
				InboundMode: profile.InboundSystemProxy,
				Nodes:       tc.nodes,
				LogDisabled: true,
			})
			require.Error(t, err)
		})
	}
}

func TestProfileFallbackTimeoutAndAlsoValidation(t *testing.T) {
	t.Run("explicit zero fallback_timeout omits group timeout", func(t *testing.T) {
		raw, err := profile.Build(profile.Config{
			Platform:    profile.PlatformDesktop,
			InboundMode: profile.InboundSystemProxy,
			Nodes: []profile.NodeOutbound{{
				Tag: "edge-zero",
				Raw: json.RawMessage(`{
					"type": "tsubasa",
					"server": "198.51.100.10:443",
					"transport": "auto",
					"password": "secret",
					"fallback_timeout": "0s"
				}`),
			}},
			LogDisabled: true,
		})
		require.NoError(t, err)
		var doc struct {
			Outbounds []map[string]any `json:"outbounds"`
		}
		require.NoError(t, json.Unmarshal(raw, &doc))
		for _, ob := range doc.Outbounds {
			if ob["tag"] == "edge-zero" {
				assert.Nil(t, ob["fallback_timeout"])
			}
		}
	})

	invalidNodes := []struct {
		name string
		raw  string
	}{
		{
			name: "negative fallback_timeout",
			raw:  `{"type":"tsubasa","server":"198.51.100.10:443","transport":"auto","password":"secret","fallback_timeout":"-2s"}`,
		},
		{
			name: "malformed fallback_timeout",
			raw:  `{"type":"tsubasa","server":"198.51.100.10:443","transport":"auto","password":"secret","fallback_timeout":"not-a-duration"}`,
		},
		{
			name: "also rejected on auto transport",
			raw:  `{"type":"tsubasa","server":"198.51.100.10:443","transport":"auto","password":"secret","also":["198.51.100.11"]}`,
		},
		{
			name: "also rejected on tcp transport",
			raw:  `{"type":"tsubasa","server":"198.51.100.10:443","transport":"tcp","password":"secret","also":["198.51.100.11"]}`,
		},
	}

	for _, tc := range invalidNodes {
		t.Run(tc.name, func(t *testing.T) {
			_, err := profile.Build(profile.Config{
				Platform:    profile.PlatformDesktop,
				InboundMode: profile.InboundSystemProxy,
				Nodes: []profile.NodeOutbound{{
					Tag: "bad-node",
					Raw: json.RawMessage(tc.raw),
				}},
				LogDisabled: true,
			})
			require.Error(t, err)
		})
	}
}

func TestProfileAndroidRouteAndTUNContract(t *testing.T) {
	_, err := profile.Build(profile.Config{
		Platform:    profile.PlatformAndroid,
		InboundMode: profile.InboundTUN,
		UserRules: []profile.UserRule{
			{ProcessName: []string{"com.example.app"}, Outbound: profile.OutboundDirect},
		},
	})
	require.ErrorIs(t, err, profile.ErrUnsupportedProcessRule)

	raw, err := profile.Build(profile.Config{
		Platform:     profile.PlatformAndroid,
		InboundMode:  profile.InboundTUN,
		OutboundMode: profile.ModeRule,
		Nodes:        []profile.NodeOutbound{testDirectNode("hk-01")},
		TUN: profile.TUNConfig{
			AutoRoute:      true,
			StrictRoute:    true,
			ExcludePackage: []string{"io.github.shiyang1026.tsubasax"},
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	var doc map[string]any
	require.NoError(t, json.Unmarshal(raw, &doc))

	inbounds := doc["inbounds"].([]any)
	require.Len(t, inbounds, 1)
	tunIn := inbounds[0].(map[string]any)
	assert.Equal(t, "gvisor", tunIn["stack"])
	assert.Equal(t, float64(profile.DefaultAndroidTUNMTU), tunIn["mtu"])
	assert.Equal(t, []any{"io.github.shiyang1026.tsubasax"}, tunIn["exclude_package"])

	dnsDoc := doc["dns"].(map[string]any)
	assert.Equal(t, float64(profile.DefaultAndroidDNSCacheCapacity), dnsDoc["cache_capacity"])

	services := doc["services"].([]any)
	require.Len(t, services, 1)
	oomSvc := services[0].(map[string]any)
	assert.Equal(t, "oom-killer", oomSvc["type"])
	assert.Equal(t, profile.ServiceOOMKiller, oomSvc["tag"])
	assert.Equal(t, "256MB", oomSvc["memory_limit"])
	assert.Equal(t, "32MB", oomSvc["safety_margin"])

	routeDoc := doc["route"].(map[string]any)
	assert.Equal(t, true, routeDoc["auto_detect_interface"], "Android must enable auto_detect_interface so sing-box DefaultDialer invokes VpnService.protect")
	assert.Nil(t, routeDoc["find_process"], "Android does not enable find_process")

	require.NoError(t, engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON: raw,
		WorkingDir: t.TempDir(),
		TempDir:    t.TempDir(),
	}))
}

func TestAutoTransportWithMultiLookNameUsesFirstSNIForAnyTLS(t *testing.T) {
	raw, err := profile.Build(profile.Config{
		Platform: profile.PlatformDesktop,
		Nodes: []profile.NodeOutbound{
			{
				Tag: "Edge-MultiLook",
				Raw: json.RawMessage(`{"type":"tsubasa","tag":"Edge-MultiLook","server":"198.51.100.10:443","password":"secret","transport":"auto","look":"quic","sni":"a.example.org, b.example.org"}`),
			},
		},
	})
	require.NoError(t, err)

	var doc map[string]any
	require.NoError(t, json.Unmarshal(raw, &doc))

	var primarySNI, anytlsSNI string
	for _, item := range doc["outbounds"].([]any) {
		ob := item.(map[string]any)
		switch ob["tag"] {
		case "Edge-MultiLook::tsubasa":
			primarySNI, _ = ob["sni"].(string)
		case "Edge-MultiLook::anytls":
			tlsCfg := ob["tls"].(map[string]any)
			anytlsSNI, _ = tlsCfg["server_name"].(string)
		}
	}
	assert.Equal(t, "a.example.org, b.example.org", primarySNI)
	assert.Equal(t, "a.example.org", anytlsSNI)
}
