package libtsubasax

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func TestInProcessControlAndRulesetContracts(t *testing.T) {
	saveAndRestoreFullRuntime(t)
	base := t.TempDir()
	rulesetDir := filepath.Join(base, "rulesets")

	manifestRaw, err := EnsureBaselineRulesets(rulesetDir)
	require.NoError(t, err)

	var manifest struct {
		Rulesets []ruleset.Record `json:"rulesets"`
	}
	require.NoError(t, json.Unmarshal([]byte(manifestRaw), &manifest))
	require.Len(t, manifest.Rulesets, 3)

	rawCN, ok, err := ruleset.BuiltinBaseline(ruleset.TagGeositeCN)
	require.NoError(t, err)
	require.True(t, ok)
	require.NoError(t, ValidateSRS(rawCN))
	require.Error(t, ValidateSRS([]byte("not-a-valid-srs")))
	require.Error(t, ValidateSRS(nil))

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
			{"type": "direct", "tag": "direct"},
			{"type": "block", "tag": "block"},
			{"type": "selector", "tag": "默认出口", "outbounds": ["direct", "block"], "default": "direct"}
		],
		"route": {
			"rules": [
				{"clash_mode": "Direct", "outbound": "direct"},
				{"clash_mode": "Global", "outbound": "默认出口"}
			],
			"final": "默认出口"
		},
		"experimental": {
			"clash_api": {
				"default_mode": "Rule"
			}
		}
	}`

	svc, err := NewService(cfg, nil)
	require.NoError(t, err)
	require.NoError(t, svc.Start())
	defer func() { assert.NoError(t, svc.Close()) }()

	statusRaw, err := svc.StatusSnapshotJSON()
	require.NoError(t, err)
	var status struct {
		Mode            string `json:"mode"`
		SelectedDefault string `json:"selected_default"`
		Memory          struct {
			HeapInuse    uint64 `json:"heap_inuse"`
			NumGoroutine int    `json:"num_goroutine"`
		} `json:"memory"`
	}
	require.NoError(t, json.Unmarshal(statusRaw, &status))
	assert.Equal(t, "Rule", status.Mode)
	assert.Equal(t, "direct", status.SelectedDefault)
	assert.Positive(t, status.Memory.HeapInuse)
	assert.Positive(t, status.Memory.NumGoroutine)

	require.NoError(t, svc.SetOutboundMode("global"))
	statusRaw, err = svc.StatusSnapshotJSON()
	require.NoError(t, err)
	require.NoError(t, json.Unmarshal(statusRaw, &status))
	assert.Equal(t, "Global", status.Mode)
	require.Error(t, svc.SetOutboundMode("nonexistent-mode"))

	require.NoError(t, svc.SelectOutbound("默认出口", "block"))
	require.Error(t, svc.SelectOutbound("默认出口", "missing-node"))
	require.Error(t, svc.SelectOutbound("missing-group", "direct"))

	groupsRaw, err := svc.GroupsSnapshotJSON()
	require.NoError(t, err)
	var groupsResp struct {
		Groups []struct {
			Tag string   `json:"tag"`
			Now string   `json:"now"`
			All []string `json:"all"`
		} `json:"groups"`
	}
	require.NoError(t, json.Unmarshal(groupsRaw, &groupsResp))
	require.Len(t, groupsResp.Groups, 1)
	assert.Equal(t, "默认出口", groupsResp.Groups[0].Tag)
	assert.Equal(t, "block", groupsResp.Groups[0].Now)

	connsRaw, err := svc.ConnectionsSnapshotJSON(50)
	require.NoError(t, err)
	var connsResp struct {
		TotalCount int `json:"total_count"`
	}
	require.NoError(t, json.Unmarshal(connsRaw, &connsResp))
	assert.GreaterOrEqual(t, connsResp.TotalCount, 0)

	require.Error(t, svc.CloseConnection("not-a-uuid"))
	require.NoError(t, svc.CloseAllConnections())
	require.NoError(t, svc.ResetNetwork())

	telRaw, err := svc.QueryControlRoute("/tsubasax/tsubasa/telemetry")
	require.NoError(t, err)
	assert.Contains(t, string(telRaw), `"outbounds"`)
	_, err = svc.QueryControlRoute("relative/invalid")
	require.Error(t, err)

	invokeRaw, err := svc.InvokeControlRoute("GET", "/tsubasax/tsubasa/telemetry", "")
	require.NoError(t, err)
	assert.Contains(t, string(invokeRaw), `"outbounds"`)

	switchRaw, err := svc.InvokeControlRoute("POST", "/tsubasax/selector/switch", `{"group":"默认出口","target":"direct","prewarm":true}`)
	require.NoError(t, err)
	assert.Contains(t, string(switchRaw), `"switched":true`)

	metricsRaw, err := svc.InvokeControlRoute("GET", "/metrics", "")
	require.NoError(t, err)
	assert.Contains(t, string(metricsRaw), "tsubasax_core_up 1")
	assert.Contains(t, string(metricsRaw), `tsubasax_selector_switches_total{outcome="committed"}`)
	_, err = svc.InvokeControlRoute("POST", "/tsubasax/nonexistent", `{"name":"test"}`)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "status 404")
	_, err = svc.InvokeControlRoute("TRACE", "/tsubasax/tsubasa/telemetry", "")
	require.Error(t, err)
	_, err = svc.InvokeControlRoute("POST", "//evil.example/path", `{}`)
	require.Error(t, err)
	_, err = svc.InvokeControlRoute("POST", "/bad\r\npath", `{}`)
	require.Error(t, err)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	delayMS, err := svc.URLTestOutbound("direct", srv.URL, 3000)
	require.NoError(t, err)
	assert.GreaterOrEqual(t, delayMS, int32(0))
	_, err = svc.URLTestOutbound("missing", srv.URL, 1000)
	require.Error(t, err)
}

func TestIOSGeneratedProfileSchemaAcceptedByCheckConfig(t *testing.T) {
	saveAndRestoreFullRuntime(t)
	base := t.TempDir()
	rulesetDir := filepath.Join(base, "rulesets")
	_, err := EnsureBaselineRulesets(rulesetDir)
	require.NoError(t, err)

	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: filepath.Join(base, "work"),
		TempPath:    filepath.Join(base, "tmp"),
	}))

	profile := map[string]any{
		"log": map[string]any{"level": "warn", "timestamp": true},
		"services": []map[string]any{
			{
				"type":          "oom-killer",
				"tag":           "oom-killer",
				"memory_limit":  "50MB",
				"safety_margin": "8MB",
			},
		},
		"dns": map[string]any{
			"servers": []map[string]any{
				{"type": "local", "tag": "dns-bootstrap"},
				{"type": "udp", "tag": "dns-direct", "server": "223.5.5.5"},
				{"type": "https", "tag": "dns-remote", "server": "1.1.1.1", "path": "/dns-query", "detour": "默认出口"},
				{"type": "fakeip", "tag": "dns-fakeip", "inet4_range": "198.18.0.0/15"},
			},
			"rules": []map[string]any{
				{"clash_mode": "Direct", "server": "dns-direct"},
				{"clash_mode": "Global", "query_type": []string{"A"}, "server": "dns-fakeip"},
				{"clash_mode": "Global", "server": "dns-remote"},
				{"rule_set": []string{"geosite-cn"}, "server": "dns-direct"},
				{"query_type": []string{"A"}, "server": "dns-fakeip"},
			},
			"final":           "dns-remote",
			"strategy":        "ipv4_only",
			"reverse_mapping": true,
			"cache_capacity":  1024,
		},
		"inbounds": []map[string]any{
			{
				"type":         "tun",
				"tag":          "tun-in",
				"address":      []string{"172.19.0.1/30", "fdfe:dcba:9876::1/126"},
				"dns_mode":     "hijack",
				"auto_route":   true,
				"strict_route": true,
				"stack":        "gvisor",
				"mtu":          1400,
			},
		},
		"outbounds": []map[string]any{
			{"type": "direct", "tag": "direct"},
			{"type": "block", "tag": "block"},
			{"type": "urltest", "tag": "自动选择", "outbounds": []string{"direct"}, "url": "https://www.gstatic.com/generate_204", "interval": "5m", "tolerance": 50},
			{"type": "fallback", "tag": "故障转移", "outbounds": []string{"direct"}, "url": "https://www.gstatic.com/generate_204", "interval": "5m"},
			{"type": "selector", "tag": "默认出口", "outbounds": []string{"自动选择", "故障转移", "direct"}, "default": "自动选择"},
			{"type": "selector", "tag": "AI 专线", "outbounds": []string{"默认出口", "自动选择", "故障转移"}, "default": "默认出口"},
			{"type": "selector", "tag": "国内直连", "outbounds": []string{"direct", "默认出口"}, "default": "direct"},
		},
		"route": map[string]any{
			"rules": []map[string]any{
				{"ip_version": 6, "action": "reject"},
				{"action": "sniff", "sniffer": []string{"tls", "http", "quic", "dns"}},
				{"protocol": "dns", "action": "hijack-dns"},
				{"clash_mode": "Direct", "outbound": "direct"},
				{"clash_mode": "Global", "outbound": "默认出口"},
				{"ip_is_private": true, "outbound": "direct"},
				{"rule_set": []string{"geosite-ai"}, "outbound": "AI 专线"},
				{"rule_set": []string{"geosite-cn", "geoip-cn"}, "outbound": "国内直连"},
			},
			"rule_set": []map[string]any{
				{"type": "local", "tag": "geosite-cn", "format": "binary", "path": filepath.Join(rulesetDir, "geosite-cn.srs")},
				{"type": "local", "tag": "geoip-cn", "format": "binary", "path": filepath.Join(rulesetDir, "geoip-cn.srs")},
				{"type": "local", "tag": "geosite-ai", "format": "binary", "path": filepath.Join(rulesetDir, "geosite-ai.srs")},
			},
			"final":                   "默认出口",
			"default_domain_resolver": "dns-bootstrap",
		},
		"experimental": map[string]any{
			"cache_file": map[string]any{
				"enabled":      true,
				"path":         filepath.Join(base, "caches", "cache.db"),
				"store_fakeip": true,
			},
			"clash_api": map[string]any{
				"default_mode": "Rule",
			},
		},
	}

	raw, err := json.Marshal(profile)
	require.NoError(t, err)
	require.NoError(t, CheckConfig(string(raw)))
}

func TestControlMethodsConcurrentWithClose(t *testing.T) {
	saveAndRestoreFullRuntime(t)
	base := t.TempDir()
	require.NoError(t, Setup(&SetupOptions{
		BasePath:    base,
		WorkingPath: filepath.Join(base, "work"),
		TempPath:    filepath.Join(base, "tmp"),
	}))

	cfg := `{
		"log": {"disabled": true},
		"inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 0}],
		"outbounds": [
			{"type": "direct", "tag": "direct"},
			{"type": "block", "tag": "block"},
			{"type": "selector", "tag": "默认出口", "outbounds": ["direct", "block"], "default": "direct"}
		],
		"route": {"final": "默认出口"},
		"experimental": {"clash_api": {"default_mode": "Rule"}}
	}`

	svc, err := NewService(cfg, nil)
	require.NoError(t, err)
	require.NoError(t, svc.Start())

	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			for range 20 {
				_, _ = svc.StatusSnapshotJSON()
				_, _ = svc.GroupsSnapshotJSON()
				_, _ = svc.ConnectionsSnapshotJSON(20)
				_, _ = svc.QueryControlRoute("/tsubasax/tsubasa/telemetry")
				_ = svc.SetOutboundMode("Rule")
				_ = svc.SelectOutbound("默认出口", "direct")
			}
		})
	}

	require.NoError(t, svc.Close())
	wg.Wait()
	_, err = svc.StatusSnapshotJSON()
	require.Error(t, err)
}
