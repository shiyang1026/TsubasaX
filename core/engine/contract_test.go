package engine_test

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	C "github.com/sagernet/sing-box/constant"
	boxlog "github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/ws"
	"github.com/sagernet/ws/wsutil"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

type tagEchoOptions struct {
	Label      string `json:"label"`
	HoldOpen   bool   `json:"hold_open,omitempty"`
	RealDial   bool   `json:"real_dial,omitempty"`
	FailTarget bool   `json:"fail_target,omitempty"`
}

type tagEchoOutbound struct {
	outbound.Adapter
	opts tagEchoOptions
}

func (o *tagEchoOutbound) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	if o.opts.FailTarget {
		return nil, net.ErrClosed
	}
	if o.opts.RealDial {
		var d net.Dialer
		return d.DialContext(ctx, network, destination.String())
	}
	clientConn, serverConn := net.Pipe()
	label := o.opts.Label
	if label == "" {
		label = o.Tag()
	}
	go func() {
		defer serverConn.Close()
		doneRead := make(chan struct{})
		go func() {
			defer close(doneRead)
			_, _ = io.Copy(io.Discard, serverConn)
		}()
		_, _ = fmt.Fprintf(serverConn, "VIA:%s\n", label)
		if o.opts.HoldOpen {
			<-doneRead
			return
		}
		// Keep pipe open until client closes after reading banner (or timeout) so cached sniff bytes flush cleanly.
		select {
		case <-doneRead:
		case <-time.After(2 * time.Second):
		}
	}()
	return clientConn, nil
}

func (o *tagEchoOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

func newTagEchoPlugin() engine.OutboundPlugin {
	return engine.OutboundPlugin{
		Name: "tag-echo",
		Register: func(r *outbound.Registry) {
			outbound.Register[tagEchoOptions](
				r,
				"tag-echo",
				func(_ context.Context, _ adapter.Router, _ boxlog.ContextLogger, tag string, opts tagEchoOptions) (adapter.Outbound, error) {
					return &tagEchoOutbound{
						Adapter: outbound.NewAdapter("tag-echo", tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
						opts:    opts,
					}, nil
				},
			)
		},
	}
}

func reserveTCPPort(t *testing.T) uint16 {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	port := uint16(ln.Addr().(*net.TCPAddr).Port)
	require.NoError(t, ln.Close())
	return port
}

func proxyConnectAndReadBanner(t *testing.T, proxyAddr, targetHostPort string, payload []byte) string {
	t.Helper()
	var d net.Dialer
	d.Timeout = 5 * time.Second
	conn, err := d.DialContext(context.Background(), "tcp", proxyAddr)
	require.NoError(t, err)
	defer conn.Close()
	require.NoError(t, conn.SetDeadline(time.Now().Add(5*time.Second)))

	_, err = fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", targetHostPort, targetHostPort)
	require.NoError(t, err)

	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	require.NoError(t, err)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	_ = resp.Body.Close()

	if len(payload) > 0 {
		_, err = conn.Write(payload)
		require.NoError(t, err)
	}

	line, err := br.ReadString('\n')
	require.NoError(t, err)
	return strings.TrimSpace(line)
}

func authedJSONRequest(t *testing.T, client *http.Client, method, endpoint, token string, body []byte) (int, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(context.Background(), method, endpoint, reader)
	require.NoError(t, err)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	require.NoError(t, err)
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	require.NoError(t, err)
	return resp.StatusCode, data
}

func TestContractRulePriorityModeSwitchAndHotReloadSRS(t *testing.T) {
	caps := engine.BuildCapabilities()
	if !caps.ClashAPI {
		t.Skip("with_clash_api tag not enabled")
	}

	updatedAI, err := ruleset.CompileSRS(option.PlainRuleSet{
		Rules: []option.HeadlessRule{
			{
				Type: C.RuleTypeDefault,
				DefaultOptions: option.DefaultHeadlessRule{
					DomainSuffix: []string{"openai.com", "fresh-ai.example"},
				},
			},
		},
	})
	require.NoError(t, err)

	var remoteMode atomic.Int32
	remoteSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		switch remoteMode.Load() {
		case 0:
			w.WriteHeader(http.StatusInternalServerError)
		case 1:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("corrupted-srs"))
		default:
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(updatedAI)
		}
	}))
	defer remoteSrv.Close()

	rsDir := filepath.Join(t.TempDir(), "rulesets")
	rsMgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     rsDir,
		Cadence: ruleset.CadenceManual,
		Sources: []ruleset.SourceSpec{
			{Tag: ruleset.TagGeositeCN},
			{Tag: ruleset.TagGeoIPCN},
			{Tag: ruleset.TagGeositeAI, URL: remoteSrv.URL + "/ai.srs"},
		},
		HTTPClient: remoteSrv.Client(),
	})
	require.NoError(t, err)
	_, err = rsMgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	mixedPort := reserveTCPPort(t)
	cfgBytes, err := profile.Build(profile.Config{
		Platform:     profile.PlatformDesktop,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Mixed: profile.MixedConfig{
			Listen:     "127.0.0.1",
			ListenPort: mixedPort,
		},
		Nodes: []profile.NodeOutbound{
			{Tag: "node-proxy", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-proxy"}`)},
			{Tag: "node-ai", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-ai"}`)},
			{Tag: "node-user", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-user"}`)},
			{Tag: "node-cn-probe", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-cn-probe"}`)},
		},
		CustomGroups: []profile.CustomGroup{
			{
				Tag:       "custom-lb",
				Type:      "loadbalance",
				Outbounds: []string{"node-proxy", "node-ai"},
				Strategy:  "round-robin",
			},
		},
		UserRules: []profile.UserRule{
			// Must override geosite-cn baseline for baidu.com and geoip-cn for 114.114.114.114.
			{Domain: []string{"baidu.com"}, Outbound: "node-user"},
			{IPCIDR: []string{"114.114.114.114/32"}, Outbound: "node-user"},
			// Explicitly route qq.com to node-cn-probe via geosite-cn? No, keep qq.com on geosite-cn.
		},
		RuleSets: rsMgr.RuleSetOptions(),
		DNS: profile.DNSConfig{
			DisableFakeIP:  false,
			RemoteProtocol: profile.DNSProtocolDoH,
			DirectProtocol: profile.DirectDNSLocal,
		},
		ControlAPI: profile.ControlAPIConfig{
			Listen: "127.0.0.1:0",
			Secret: "contract-secret",
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           cfgBytes,
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		ExtraControlRoutes:   []engine.ControlRouteProvider{rsMgr.ControlRoutes},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	baseURL := "http://" + inst.ControlAPIAddr()
	client := &http.Client{Timeout: 5 * time.Second}
	token := inst.ControlAPISecret()
	require.Equal(t, "contract-secret", token)

	// Select distinct deterministic leaf nodes for 默认出口 and AI 专线 via Clash API.
	code, _ := authedJSONRequest(t, client, http.MethodPut, baseURL+"/proxies/"+url.PathEscape(profile.GroupDefault), token, []byte(`{"name":"node-proxy"}`))
	require.Equal(t, http.StatusNoContent, code)
	code, _ = authedJSONRequest(t, client, http.MethodPut, baseURL+"/proxies/"+url.PathEscape(profile.GroupAI), token, []byte(`{"name":"node-ai"}`))
	require.Equal(t, http.StatusNoContent, code)
	// Point 国内直连 to 默认出口? Keep 国内直连 on direct, and test rule precedence via user-rule vs geosite-ai/final.

	proxyAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)

	// 1. User custom rules strictly beat community .srs baselines.
	assert.Equal(t, "VIA:node-user", proxyConnectAndReadBanner(t, proxyAddr, "baidu.com:443", nil))
	assert.Equal(t, "VIA:node-user", proxyConnectAndReadBanner(t, proxyAddr, "114.114.114.114:443", nil))

	// 2. Cold-start offline baseline .srs matches openai.com -> AI 专线, unmatched -> 默认出口.
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "openai.com:443", nil))
	assert.Equal(t, "VIA:node-proxy", proxyConnectAndReadBanner(t, proxyAddr, "fresh-ai.example:443", nil))

	// 3. Verify GET /configs exposes Rule, Global, Direct mode list.
	code, cfgResp := authedJSONRequest(t, client, http.MethodGet, baseURL+"/configs", token, nil)
	require.Equal(t, http.StatusOK, code)
	var modeInfo struct {
		Mode     string   `json:"mode"`
		ModeList []string `json:"mode-list"`
	}
	require.NoError(t, json.Unmarshal(cfgResp, &modeInfo))
	assert.Equal(t, "Rule", modeInfo.Mode)
	assert.ElementsMatch(t, []string{"Rule", "Global", "Direct"}, modeInfo.ModeList)

	// 4. Failed/corrupted remote .srs update via Control API must preserve baseline.
	remoteMode.Store(0)
	code, _ = authedJSONRequest(t, client, http.MethodPost, baseURL+"/tsubasax/rulesets/update?tag="+ruleset.TagGeositeAI, token, nil)
	assert.Equal(t, http.StatusBadGateway, code)
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "openai.com:443", nil))

	remoteMode.Store(1)
	code, _ = authedJSONRequest(t, client, http.MethodPost, baseURL+"/tsubasax/rulesets/update?tag="+ruleset.TagGeositeAI, token, nil)
	assert.Equal(t, http.StatusBadGateway, code)
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "openai.com:443", nil))

	// 5. Valid remote .srs update atomically replaces file and triggers fswatch hot reload.
	remoteMode.Store(2)
	code, _ = authedJSONRequest(t, client, http.MethodPost, baseURL+"/tsubasax/rulesets/update?tag="+ruleset.TagGeositeAI, token, nil)
	require.Equal(t, http.StatusOK, code)

	require.Eventually(t, func() bool {
		return proxyConnectAndReadBanner(t, proxyAddr, "fresh-ai.example:443", nil) == "VIA:node-ai"
	}, 5*time.Second, 100*time.Millisecond, "fswatch must hot-reload atomically replaced .srs file")
}

func TestContractOutboundModeSwitchingRuleGlobalDirect(t *testing.T) {
	caps := engine.BuildCapabilities()
	if !caps.ClashAPI {
		t.Skip("with_clash_api tag not enabled")
	}

	// Upstream sing-box v1.14.10 clashmode.Manager reads/writes m.mode without a mutex;
	// verify live PATCH /configs transitions before any background URLTest/inbound read
	// so happens-before synchronization holds cleanly under -race.
	buildMinimalModeConfig := func(port uint16) []byte {
		return fmt.Appendf(nil, `{
			"log": {"disabled": true},
			"inbounds": [
				{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": %d}
			],
			"outbounds": [
				{"type": "tag-echo", "tag": "node-proxy", "label": "node-proxy"},
				{"type": "tag-echo", "tag": "node-ai", "label": "node-ai"},
				{"type": "direct", "tag": "direct"},
				{"type": "selector", "tag": "默认出口", "outbounds": ["node-proxy", "direct"], "default": "node-proxy"},
				{"type": "selector", "tag": "AI 专线", "outbounds": ["node-ai", "默认出口"], "default": "node-ai"}
			],
			"route": {
				"rules": [
					{"clash_mode": "Direct", "outbound": "direct"},
					{"clash_mode": "Global", "outbound": "默认出口"},
					{"domain_suffix": ["openai.com"], "outbound": "AI 专线"}
				],
				"final": "默认出口"
			},
			"experimental": {
				"clash_api": {
					"external_controller": "127.0.0.1:0",
					"secret": "mode-secret",
					"default_mode": "Rule"
				}
			}
		}`, port)
	}

	t.Run("PATCH /configs switches Rule to Global", func(t *testing.T) {
		port := reserveTCPPort(t)
		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           buildMinimalModeConfig(port),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		baseURL := "http://" + inst.ControlAPIAddr()
		client := &http.Client{Timeout: 5 * time.Second}
		code, _ := authedJSONRequest(t, client, http.MethodPatch, baseURL+"/configs", "mode-secret", []byte(`{"mode":"Global"}`))
		require.Equal(t, http.StatusNoContent, code)

		code, body := authedJSONRequest(t, client, http.MethodGet, baseURL+"/configs", "mode-secret", nil)
		require.Equal(t, http.StatusOK, code)
		var info struct {
			Mode     string   `json:"mode"`
			ModeList []string `json:"mode-list"`
		}
		require.NoError(t, json.Unmarshal(body, &info))
		assert.Equal(t, "Global", info.Mode)
		assert.ElementsMatch(t, []string{"Rule", "Global", "Direct"}, info.ModeList)

		proxyAddr := fmt.Sprintf("127.0.0.1:%d", port)
		assert.Equal(t, "VIA:node-proxy", proxyConnectAndReadBanner(t, proxyAddr, "openai.com:443", nil))
	})

	t.Run("PATCH /configs switches Rule to Direct", func(t *testing.T) {
		directEchoLn, err := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, err)
		defer directEchoLn.Close()
		go func() {
			for {
				c, acceptErr := directEchoLn.Accept()
				if acceptErr != nil {
					return
				}
				_, _ = fmt.Fprintln(c, "VIA:direct-loopback")
				_ = c.Close()
			}
		}()

		port := reserveTCPPort(t)
		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           buildMinimalModeConfig(port),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		baseURL := "http://" + inst.ControlAPIAddr()
		client := &http.Client{Timeout: 5 * time.Second}
		code, _ := authedJSONRequest(t, client, http.MethodPatch, baseURL+"/configs", "mode-secret", []byte(`{"mode":"Direct"}`))
		require.Equal(t, http.StatusNoContent, code)

		proxyAddr := fmt.Sprintf("127.0.0.1:%d", port)
		assert.Equal(t, "VIA:direct-loopback", proxyConnectAndReadBanner(t, proxyAddr, directEchoLn.Addr().String(), nil))
	})
}

func TestContractControlAPIAuthIsolationStreamingAndDisconnect(t *testing.T) {
	caps := engine.BuildCapabilities()
	if !caps.ClashAPI {
		t.Skip("with_clash_api tag not enabled")
	}

	t.Run("rejects non-loopback TCP listener", func(t *testing.T) {
		badCfg := `{
			"log": {"disabled": true},
			"outbounds": [{"type": "direct", "tag": "direct"}],
			"route": {"final": "direct"},
			"experimental": {
				"clash_api": {"external_controller": "0.0.0.0:9090", "secret": "s"}
			}
		}`
		err := engine.CheckConfig(context.Background(), engine.Options{ConfigJSON: []byte(badCfg)})
		require.Error(t, err)
		assert.Contains(t, err.Error(), "loopback")
	})

	t.Run("empty secret on loopback TCP auto-generates random Bearer token", func(t *testing.T) {
		cfg := `{
			"log": {"disabled": true},
			"outbounds": [{"type": "direct", "tag": "direct"}],
			"route": {"final": "direct"},
			"experimental": {
				"clash_api": {"external_controller": "127.0.0.1:0"}
			}
		}`
		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON: []byte(cfg),
			WorkingDir: t.TempDir(),
			TempDir:    t.TempDir(),
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		secret := inst.ControlAPISecret()
		require.Len(t, secret, 64, "auto-generated bearer token must be 64 hex chars")
		assert.Equal(t, "tcp", inst.ControlAPITransport())

		baseURL := "http://" + inst.ControlAPIAddr()
		client := &http.Client{Timeout: 5 * time.Second}

		for _, ep := range []string{"/version", "/connections", "/proxies", "/configs", "/tsubasax/groups"} {
			code, _ := authedJSONRequest(t, client, http.MethodGet, baseURL+ep, "", nil)
			assert.Equal(t, http.StatusUnauthorized, code, "unauthenticated GET %s must be rejected", ep)

			code, _ = authedJSONRequest(t, client, http.MethodGet, baseURL+ep, "wrong-token", nil)
			assert.Equal(t, http.StatusUnauthorized, code, "wrong bearer on GET %s must be rejected", ep)

			code, _ = authedJSONRequest(t, client, http.MethodGet, baseURL+ep, secret, nil)
			assert.Equal(t, http.StatusOK, code, "valid auto-generated bearer on GET %s must succeed", ep)
		}
	})

	t.Run("local socket or named pipe enforces isolation and serves connections traffic groups and delay", func(t *testing.T) {
		probe204 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusNoContent)
		}))
		defer probe204.Close()

		listenAddr, dialLocal, verifyPerms := localControlEndpoint(t)
		mixedPort := reserveTCPPort(t)

		cfgBytes, err := profile.Build(profile.Config{
			Platform:     profile.PlatformDesktop,
			InboundMode:  profile.InboundSystemProxy,
			OutboundMode: profile.ModeRule,
			Mixed: profile.MixedConfig{
				Listen:     "127.0.0.1",
				ListenPort: mixedPort,
			},
			Nodes: []profile.NodeOutbound{
				{Tag: "hold-node", Raw: json.RawMessage(`{"type":"tag-echo","label":"hold-node","hold_open":true}`)},
				{Tag: "probe-node", Raw: json.RawMessage(`{"type":"tag-echo","label":"probe-node","real_dial":true}`)},
			},
			CustomGroups: []profile.CustomGroup{
				{
					Tag:       "lb-group",
					Type:      "loadbalance",
					Outbounds: []string{"probe-node"},
					URL:       probe204.URL,
				},
			},
			ControlAPI: profile.ControlAPIConfig{
				Listen: listenAddr,
			},
			URLTestURL: probe204.URL,
			LogLevel:   "info",
		})
		require.NoError(t, err)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON:           cfgBytes,
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		verifyPerms(t)
		localClient := &http.Client{
			Timeout: 5 * time.Second,
			Transport: &http.Transport{
				DialContext: dialLocal,
			},
		}

		// Local socket/pipe works without extra bearer token when secret is omitted (OS ACL isolated).
		code, _ := authedJSONRequest(t, localClient, http.MethodGet, "http://control/version", "", nil)
		require.Equal(t, http.StatusOK, code)

		// Verify /tsubasax/groups reports accurate display types for Selector, URLTest, Fallback, and LoadBalance.
		code, grpBody := authedJSONRequest(t, localClient, http.MethodGet, "http://control/tsubasax/groups", "", nil)
		require.Equal(t, http.StatusOK, code)
		var grpResp struct {
			Groups []struct {
				Tag         string `json:"tag"`
				Type        string `json:"type"`
				DisplayType string `json:"display_type"`
			} `json:"groups"`
		}
		require.NoError(t, json.Unmarshal(grpBody, &grpResp))
		displayByTag := make(map[string]string, len(grpResp.Groups))
		for _, g := range grpResp.Groups {
			displayByTag[g.Tag] = g.DisplayType
		}
		assert.Equal(t, "Selector", displayByTag[profile.GroupDefault])
		assert.Equal(t, "Selector", displayByTag[profile.GroupAI])
		assert.Equal(t, "Selector", displayByTag[profile.GroupDirectCN])
		assert.Equal(t, "URLTest", displayByTag[profile.GroupAuto])
		assert.Equal(t, "Fallback", displayByTag[profile.GroupFallback])
		assert.Equal(t, "LoadBalance", displayByTag["lb-group"])

		// Select hold-node on 默认出口 so we can inspect and terminate a live connection.
		code, _ = authedJSONRequest(t, localClient, http.MethodPut, "http://control/proxies/"+url.PathEscape(profile.GroupDefault), "", []byte(`{"name":"hold-node"}`))
		require.Equal(t, http.StatusNoContent, code)

		// Open a persistent proxied TCP connection through mixed-in.
		proxyAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)
		var dialer net.Dialer
		conn, err := dialer.DialContext(context.Background(), "tcp", proxyAddr)
		require.NoError(t, err)
		defer conn.Close()
		_, err = fmt.Fprintf(conn, "CONNECT hold.example.com:443 HTTP/1.1\r\nHost: hold.example.com:443\r\n\r\n")
		require.NoError(t, err)
		br := bufio.NewReader(conn)
		resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
		require.NoError(t, err)
		require.Equal(t, http.StatusOK, resp.StatusCode)
		_ = resp.Body.Close()
		line, err := br.ReadString('\n')
		require.NoError(t, err)
		assert.Equal(t, "VIA:hold-node", strings.TrimSpace(line))

		// Query GET /connections and verify connection metadata & DELETE /connections/{id}.
		var connID string
		require.Eventually(t, func() bool {
			status, body := authedJSONRequest(t, localClient, http.MethodGet, "http://control/connections", "", nil)
			if status != http.StatusOK {
				return false
			}
			var snap struct {
				Connections []struct {
					ID       string `json:"id"`
					Metadata struct {
						Host        string `json:"host"`
						ProcessPath string `json:"processPath"`
					} `json:"metadata"`
				} `json:"connections"`
			}
			if unmarshalErr := json.Unmarshal(body, &snap); unmarshalErr != nil {
				return false
			}
			for _, c := range snap.Connections {
				if c.Metadata.Host == "hold.example.com" {
					connID = c.ID
					return true
				}
			}
			return false
		}, 3*time.Second, 50*time.Millisecond)

		code, _ = authedJSONRequest(t, localClient, http.MethodDelete, "http://control/connections/"+connID, "", nil)
		require.Equal(t, http.StatusNoContent, code)

		// Proxied TCP connection must close promptly after DELETE /connections/{id}.
		require.NoError(t, conn.SetReadDeadline(time.Now().Add(3*time.Second)))
		_, readErr := br.ReadByte()
		require.Error(t, readErr, "disconnected connection must be closed")

		// Verify WebSocket /traffic stream over local socket/pipe.
		wsDialer := ws.Dialer{
			NetDial: func(ctx context.Context, network, addr string) (net.Conn, error) {
				return dialLocal(ctx, network, addr)
			},
			Timeout: 5 * time.Second,
		}
		wsConn, _, _, err := wsDialer.Dial(context.Background(), "ws://control/traffic")
		require.NoError(t, err)
		defer wsConn.Close()
		require.NoError(t, wsConn.SetReadDeadline(time.Now().Add(3*time.Second)))
		msg, _, err := wsutil.ReadServerData(wsConn)
		require.NoError(t, err)
		var trafficSample struct {
			Up   int64 `json:"up"`
			Down int64 `json:"down"`
		}
		require.NoError(t, json.Unmarshal(msg, &trafficSample))
		assert.GreaterOrEqual(t, trafficSample.Up, int64(0))
		assert.GreaterOrEqual(t, trafficSample.Down, int64(0))

		// Verify WebSocket /logs stream over local socket/pipe.
		logConn, _, _, err := wsDialer.Dial(context.Background(), "ws://control/logs?level=debug")
		require.NoError(t, err)
		defer logConn.Close()
		// Trigger a single proxied connection in a clean background goroutine (no t.* calls, no mode race).
		logTriggerDone := make(chan struct{})
		go func() {
			defer close(logTriggerDone)
			var d net.Dialer
			d.Timeout = 2 * time.Second
			c, dialErr := d.DialContext(context.Background(), "tcp", proxyAddr)
			if dialErr != nil {
				return
			}
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(2 * time.Second))
			_, _ = fmt.Fprintf(c, "CONNECT log-trigger.example:443 HTTP/1.1\r\nHost: log-trigger.example:443\r\n\r\n")
			buf := make([]byte, 256)
			_, _ = c.Read(buf)
		}()
		require.NoError(t, logConn.SetReadDeadline(time.Now().Add(3*time.Second)))
		logMsg, _, err := wsutil.ReadServerData(logConn)
		require.NoError(t, err)
		<-logTriggerDone
		var logEntry struct {
			Type    string `json:"type"`
			Payload string `json:"payload"`
		}
		require.NoError(t, json.Unmarshal(logMsg, &logEntry))
		assert.NotEmpty(t, logEntry.Payload)

		// Verify concurrent group delay test endpoint over local socket/pipe (retry if PostStart probe is in flight).
		delayEndpoint := "http://control/group/lb-group/delay?timeout=3000&url=" + url.QueryEscape(probe204.URL)
		require.Eventually(t, func() bool {
			status, delayBody := authedJSONRequest(t, localClient, http.MethodGet, delayEndpoint, "", nil)
			if status != http.StatusOK {
				return false
			}
			var delays map[string]uint16
			if unmarshalErr := json.Unmarshal(delayBody, &delays); unmarshalErr != nil {
				return false
			}
			_, exists := delays["probe-node"]
			return exists
		}, 5*time.Second, 50*time.Millisecond)
	})

	t.Run("local socket or named pipe with explicit secret layers Bearer auth", func(t *testing.T) {
		listenAddr, dialLocal, _ := localControlEndpoint(t)
		cfgBytes, err := profile.Build(profile.Config{
			Platform:     profile.PlatformDesktop,
			InboundMode:  profile.InboundSystemProxy,
			OutboundMode: profile.ModeRule,
			Mixed:        profile.MixedConfig{Listen: "127.0.0.1", ListenPort: reserveTCPPort(t)},
			ControlAPI: profile.ControlAPIConfig{
				Listen: listenAddr,
				Secret: "layered-secret",
			},
			LogDisabled: true,
		})
		require.NoError(t, err)

		inst, err := engine.New(context.Background(), engine.Options{
			ConfigJSON: cfgBytes,
			WorkingDir: t.TempDir(),
			TempDir:    t.TempDir(),
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())
		defer func() { assert.NoError(t, inst.Close()) }()

		localClient := &http.Client{
			Timeout:   5 * time.Second,
			Transport: &http.Transport{DialContext: dialLocal},
		}
		code, _ := authedJSONRequest(t, localClient, http.MethodGet, "http://control/version", "", nil)
		assert.Equal(t, http.StatusUnauthorized, code)
		code, _ = authedJSONRequest(t, localClient, http.MethodGet, "http://control/version", "layered-secret", nil)
		assert.Equal(t, http.StatusOK, code)
	})
}

func TestContractFakeIPSniffAndDesktopProcessMatch(t *testing.T) {
	caps := engine.BuildCapabilities()
	if !caps.ClashAPI {
		t.Skip("with_clash_api tag not enabled")
	}

	rsMgr, err := ruleset.NewManager(ruleset.Config{Dir: t.TempDir(), Cadence: ruleset.CadenceManual})
	require.NoError(t, err)
	_, err = rsMgr.EnsureBaseline(context.Background())
	require.NoError(t, err)

	mixedPort := reserveTCPPort(t)
	exePath, err := os.Executable()
	require.NoError(t, err)
	selfProcName := filepath.Base(exePath)

	// Subtest 1: FakeIP allocation + TLS SNI & HTTP Host sniffing.
	cfgSniff, err := profile.Build(profile.Config{
		Platform:     profile.PlatformDesktop,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Mixed: profile.MixedConfig{
			Listen:     "127.0.0.1",
			ListenPort: mixedPort,
		},
		Nodes: []profile.NodeOutbound{
			{Tag: "node-default", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-default"}`)},
			{Tag: "node-ai", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-ai"}`)},
		},
		UserRules: []profile.UserRule{
			{DomainSuffix: []string{"vpn.internal"}, Outbound: profile.GroupAI},
		},
		RuleSets: rsMgr.RuleSetOptions(),
		DNS: profile.DNSConfig{
			DisableFakeIP:  false,
			RemoteProtocol: profile.DNSProtocolDoH,
			DirectProtocol: profile.DirectDNSLocal,
		},
		ControlAPI: profile.ControlAPIConfig{
			Listen: "127.0.0.1:0",
			Secret: "sniff-secret",
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           cfgSniff,
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	baseURL := "http://" + inst.ControlAPIAddr()
	client := &http.Client{Timeout: 5 * time.Second}
	token := inst.ControlAPISecret()

	code, _ := authedJSONRequest(t, client, http.MethodPut, baseURL+"/proxies/"+url.PathEscape(profile.GroupDefault), token, []byte(`{"name":"node-default"}`))
	require.Equal(t, http.StatusNoContent, code)
	code, _ = authedJSONRequest(t, client, http.MethodPut, baseURL+"/proxies/"+url.PathEscape(profile.GroupAI), token, []byte(`{"name":"node-ai"}`))
	require.Equal(t, http.StatusNoContent, code)

	// Query FakeIP DNS via Clash API /dns/query for non-CN domain: must return an address in 198.18.0.0/15 with short TTL.
	queryDNS := func(name string) (netip.Addr, uint32) {
		t.Helper()
		qCode, qBody := authedJSONRequest(t, client, http.MethodGet, baseURL+"/dns/query?name="+url.QueryEscape(name)+"&type=A", token, nil)
		require.Equal(t, http.StatusOK, qCode, "dns query response for %s: %s", name, string(qBody))
		var dnsResp struct {
			Answer []struct {
				TTL  uint32 `json:"TTL"`
				Data string `json:"data"`
			} `json:"Answer"`
		}
		require.NoError(t, json.Unmarshal(qBody, &dnsResp))
		require.NotEmpty(t, dnsResp.Answer, "expected non-empty DNS answer for %s: %s", name, string(qBody))
		addr, parseErr := netip.ParseAddr(dnsResp.Answer[0].Data)
		require.NoError(t, parseErr)
		return addr, dnsResp.Answer[0].TTL
	}

	fakePrefix := netip.MustParsePrefix(profile.DefaultFakeIPv4)
	fakeIP, fakeTTL := queryDNS("openai.com")
	assert.True(t, fakePrefix.Contains(fakeIP), "expected FakeIP in %s, got %s", fakePrefix, fakeIP)
	assert.Equal(t, profile.DefaultFakeIPTTL, fakeTTL, "FakeIP response TTL must be rewritten to %d", profile.DefaultFakeIPTTL)

	// User custom rule for vpn.internal must take precedence over built-in local domain bypass.
	vpnFakeIP, vpnTTL := queryDNS("vpn.internal")
	assert.True(t, fakePrefix.Contains(vpnFakeIP), "expected FakeIP for user-overridden vpn.internal, got %s", vpnFakeIP)
	assert.Equal(t, profile.DefaultFakeIPTTL, vpnTTL)

	// Built-in local domain must bypass FakeIP and resolve via local DNS (not 198.18.0.0/15).
	if runtime.GOOS != "windows" {
		localIP, _ := queryDNS("localhost")
		assert.False(t, fakePrefix.Contains(localIP), "localhost must bypass FakeIP, got %s", localIP)
		assert.True(t, localIP.IsLoopback(), "localhost must resolve to loopback, got %s", localIP)
	}

	proxyAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "vpn.internal:443", nil))

	// Explicit unreachable bootstrap IP must not hijack mixed-in direct resolution of local domains (resolved via dns-local).
	if runtime.GOOS != "windows" {
		localEchoLn, lnErr := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, lnErr)
		defer localEchoLn.Close()
		go func() {
			for {
				c, acceptErr := localEchoLn.Accept()
				if acceptErr != nil {
					return
				}
				_, _ = fmt.Fprintln(c, "VIA:direct-local")
				_ = c.Close()
			}
		}()
		_, localEchoPort, splitErr := net.SplitHostPort(localEchoLn.Addr().String())
		require.NoError(t, splitErr)

		explicitBootstrapPort := reserveTCPPort(t)
		cfgExplicit, explicitErr := profile.Build(profile.Config{
			Platform:     profile.PlatformDesktop,
			InboundMode:  profile.InboundSystemProxy,
			OutboundMode: profile.ModeRule,
			Mixed: profile.MixedConfig{
				Listen:     "127.0.0.1",
				ListenPort: explicitBootstrapPort,
			},
			Nodes: []profile.NodeOutbound{
				{Tag: "node-default", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-default"}`)},
			},
			DNS: profile.DNSConfig{
				BootstrapServer: "198.51.100.1",
				RemoteProtocol:  profile.DNSProtocolDoH,
				DirectProtocol:  profile.DirectDNSDoH,
			},
			LogDisabled: true,
		})
		require.NoError(t, explicitErr)

		explicitInst, newErr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           cfgExplicit,
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		})
		require.NoError(t, newErr)
		require.NoError(t, explicitInst.Start())
		defer func() { assert.NoError(t, explicitInst.Close()) }()

		explicitProxyAddr := fmt.Sprintf("127.0.0.1:%d", explicitBootstrapPort)
		assert.Equal(t, "VIA:direct-local", proxyConnectAndReadBanner(t, explicitProxyAddr, "localhost:"+localEchoPort, nil))
	}

	// HTTP Host sniffing: raw IP destination + HTTP Host: openai.com -> sniffed to AI 专线.
	httpPayload := []byte("GET / HTTP/1.1\r\nHost: openai.com\r\n\r\n")
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "198.51.100.2:80", httpPayload))

	// TLS SNI sniffing: raw IP destination + TLS ClientHello with SNI openai.com -> sniffed to AI 专线.
	tlsHello := buildTLSClientHello(t, "openai.com")
	assert.Equal(t, "VIA:node-ai", proxyConnectAndReadBanner(t, proxyAddr, "198.51.100.3:443", tlsHello))

	// Subtest 2: Desktop PROCESS-NAME matching on current test binary process.
	if runtime.GOOS == "windows" || runtime.GOOS == "darwin" || runtime.GOOS == "linux" {
		procPort := reserveTCPPort(t)
		cfgProc, buildErr := profile.Build(profile.Config{
			Platform:     profile.PlatformDesktop,
			InboundMode:  profile.InboundSystemProxy,
			OutboundMode: profile.ModeRule,
			Mixed: profile.MixedConfig{
				Listen:     "127.0.0.1",
				ListenPort: procPort,
			},
			Nodes: []profile.NodeOutbound{
				{Tag: "node-default", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-default"}`)},
				{Tag: "node-proc", Raw: json.RawMessage(`{"type":"tag-echo","label":"node-proc"}`)},
			},
			UserRules: []profile.UserRule{
				{ProcessName: []string{selfProcName}, Outbound: "node-proc"},
			},
			LogDisabled: true,
		})
		require.NoError(t, buildErr)

		procInst, newErr := engine.New(context.Background(), engine.Options{
			ConfigJSON:           cfgProc,
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
		})
		require.NoError(t, newErr)
		require.NoError(t, procInst.Start())
		defer func() { assert.NoError(t, procInst.Close()) }()

		procProxyAddr := fmt.Sprintf("127.0.0.1:%d", procPort)
		assert.Equal(t, "VIA:node-proc", proxyConnectAndReadBanner(t, procProxyAddr, "example.org:443", nil))
	}
}

func TestContractLoadBalanceRouterMainPathStrategies(t *testing.T) {
	mixedPort := reserveTCPPort(t)
	cfgBytes, err := profile.Build(profile.Config{
		Platform:     profile.PlatformDesktop,
		InboundMode:  profile.InboundSystemProxy,
		OutboundMode: profile.ModeRule,
		Mixed: profile.MixedConfig{
			Listen:     "127.0.0.1",
			ListenPort: mixedPort,
		},
		Nodes: []profile.NodeOutbound{
			{Tag: "lb-a", Raw: json.RawMessage(`{"type":"tag-echo","label":"lb-a"}`)},
			{Tag: "lb-b", Raw: json.RawMessage(`{"type":"tag-echo","label":"lb-b"}`)},
			{Tag: "lb-c", Raw: json.RawMessage(`{"type":"tag-echo","label":"lb-c"}`)},
		},
		CustomGroups: []profile.CustomGroup{
			{
				Tag:       "lb-rr",
				Type:      "loadbalance",
				Outbounds: []string{"lb-a", "lb-b", "lb-c"},
				Strategy:  "round-robin",
			},
			{
				Tag:       "lb-hash",
				Type:      "loadbalance",
				Outbounds: []string{"lb-a", "lb-b", "lb-c"},
				Strategy:  "consistent-hashing",
			},
		},
		UserRules: []profile.UserRule{
			{Domain: []string{"rr.example"}, Outbound: "lb-rr"},
			{DomainSuffix: []string{"hash.example"}, Outbound: "lb-hash"},
		},
		LogDisabled: true,
	})
	require.NoError(t, err)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           cfgBytes,
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{newTagEchoPlugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	defer func() { assert.NoError(t, inst.Close()) }()

	proxyAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)

	// Round-robin on Router main path distributes across all three nodes in order.
	rrHits := make([]string, 0, 6)
	for range 6 {
		rrHits = append(rrHits, proxyConnectAndReadBanner(t, proxyAddr, "rr.example:443", nil))
	}
	assert.Equal(t, []string{"VIA:lb-a", "VIA:lb-b", "VIA:lb-c", "VIA:lb-a", "VIA:lb-b", "VIA:lb-c"}, rrHits)

	// Consistent-hashing on Router main path sticks the same domain to the exact same node.
	firstAlpha := proxyConnectAndReadBanner(t, proxyAddr, "alpha.hash.example:443", nil)
	for range 5 {
		assert.Equal(t, firstAlpha, proxyConnectAndReadBanner(t, proxyAddr, "alpha.hash.example:443", nil))
	}
	// Across multiple distinct domains, consistent-hashing spreads traffic across >1 backend node.
	distinctHits := make(map[string]struct{})
	for i := range 12 {
		target := fmt.Sprintf("host-%d.hash.example:443", i)
		distinctHits[proxyConnectAndReadBanner(t, proxyAddr, target, nil)] = struct{}{}
	}
	assert.Greater(t, len(distinctHits), 1, "consistent-hashing must distribute different destinations across pool")
}

func buildTLSClientHello(t *testing.T, serverName string) []byte {
	t.Helper()
	clientConn, serverConn := net.Pipe()
	var hello []byte
	done := make(chan struct{})
	go func() {
		defer close(done)
		buf := make([]byte, 4096)
		n, _ := serverConn.Read(buf)
		if n > 0 {
			hello = append([]byte(nil), buf[:n]...)
		}
		_ = serverConn.Close()
	}()
	tlsConn := tls.Client(clientConn, &tls.Config{
		ServerName:         serverName,
		InsecureSkipVerify: true,
	})
	_ = tlsConn.Handshake()
	_ = tlsConn.Close()
	<-done
	require.NotEmpty(t, hello)
	return hello
}
