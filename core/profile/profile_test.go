package profile_test

import (
	"context"
	"encoding/json"
	"slices"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/allrealai/oro-proxy/core/engine"
	"github.com/allrealai/oro-proxy/core/profile"
	"github.com/allrealai/oro-proxy/core/ruleset"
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
	assert.Equal(t, "gvisor", tunIn["stack"])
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
