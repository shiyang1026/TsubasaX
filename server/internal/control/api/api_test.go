package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/health"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	"github.com/shiyang1026/TsubasaX/server/internal/control/store"
	"github.com/shiyang1026/TsubasaX/server/internal/control/syncer"
	nodeapp "github.com/shiyang1026/TsubasaX/server/internal/node/app"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
)

type stubSyncOperator struct {
	mu           sync.Mutex
	nodePeers    map[string][]byte
	nodeUsage    map[string][]nodeapp.ControlUserUsage
	failNodeID   string
	rollbackHits map[string]int
}

func newStubSyncOperator() *stubSyncOperator {
	return &stubSyncOperator{
		nodePeers:    make(map[string][]byte),
		nodeUsage:    make(map[string][]nodeapp.ControlUserUsage),
		rollbackHits: make(map[string]int),
	}
}

func (o *stubSyncOperator) FetchUserUsage(_ context.Context, node model.Node) ([]nodeapp.ControlUserUsage, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	usage := o.nodeUsage[node.ID]
	out := make([]nodeapp.ControlUserUsage, len(usage))
	copy(out, usage)
	return out, nil
}

func (o *stubSyncOperator) FetchSnapshot(_ context.Context, node model.Node) (sshops.NodeSnapshot, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	raw, ok := o.nodePeers[node.ID]
	if !ok {
		return sshops.NodeSnapshot{}, nil
	}
	parsed, _ := peers.Parse(raw)
	return sshops.NodeSnapshot{HasPeers: true, PeersRaw: bytes.Clone(raw), Peers: parsed}, nil
}

func (o *stubSyncOperator) SyncPeersAtomic(_ context.Context, node model.Node, desired []byte, _ bool) ([]byte, bool, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	prev, had := o.nodePeers[node.ID]
	if node.ID == o.failNodeID {
		return bytes.Clone(prev), had, errors.New("node restart failed")
	}
	o.nodePeers[node.ID] = bytes.Clone(desired)
	return bytes.Clone(prev), had, nil
}

func (o *stubSyncOperator) RestorePeers(_ context.Context, node model.Node, snapshot []byte, existed bool, _ bool) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if existed {
		o.nodePeers[node.ID] = bytes.Clone(snapshot)
	} else {
		delete(o.nodePeers, node.ID)
	}
	o.rollbackHits[node.ID]++
	return nil
}

func (o *stubSyncOperator) EnsureNodeInstalled(_ context.Context, node model.Node) (nodeconfig.NodeConfig, bool, error) {
	cfg := nodeconfig.DefaultNodeConfig()
	cfg.TunCIDR = node.EffectiveTunCIDR()
	return cfg, false, nil
}

type stubProber struct{}

func (stubProber) Probe(_ context.Context, node model.Node) model.NodeHealth {
	days := 42.5
	return model.NodeHealth{
		NodeID:       node.ID,
		NodeName:     node.Name,
		Region:       node.Region,
		Enabled:      node.Enabled,
		Status:       model.HealthHealthy,
		ProbeMode:    "stub",
		LatencyMS:    18,
		PeerCount:    1,
		CertDaysLeft: &days,
	}
}

type testEnv struct {
	srv            *httptest.Server
	svc            *service.Service
	op             *stubSyncOperator
	bootstrapToken string
	logBuf         *bytes.Buffer
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	var logBuf bytes.Buffer
	cfg := logging.DefaultConfig("tsubasax-control-test")
	cfg.Writer = &logBuf
	cfg.Format = logging.FormatJSON
	logger, _, err := logging.New(cfg)
	require.NoError(t, err)

	st, err := store.OpenJSON(filepath.Join(t.TempDir(), "state.json"), nil)
	require.NoError(t, err)

	op := newStubSyncOperator()
	syn := syncer.New(op, logger)
	agg := health.NewAggregator(st.Snapshot, stubProber{}, health.DefaultProbeInterval, logger)

	bootstrap := "bootstrap-super-secret-token-value-12345"
	svc, err := service.New(service.Options{
		Store:          st,
		Syncer:         syn,
		Health:         agg,
		BootstrapToken: bootstrap,
		Logger:         logger,
	})
	require.NoError(t, err)

	apiSrv, err := NewServer(ServerOptions{
		Service: svc,
		Version: "test-1.0",
		Logger:  logger,
	})
	require.NoError(t, err)

	ts := httptest.NewServer(apiSrv)
	t.Cleanup(ts.Close)

	return &testEnv{
		srv:            ts,
		svc:            svc,
		op:             op,
		bootstrapToken: bootstrap,
		logBuf:         &logBuf,
	}
}

type testResp struct {
	StatusCode int
	Header     http.Header
	Cookies    []*http.Cookie
}

func doReq(t *testing.T, method, urlStr, token string, body any, extraHeaders map[string]string) (testResp, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		require.NoError(t, err)
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(context.Background(), method, urlStr, reader)
	require.NoError(t, err)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	defer func() { _ = resp.Body.Close() }()
	data, err := io.ReadAll(resp.Body)
	require.NoError(t, err)
	return testResp{
		StatusCode: resp.StatusCode,
		Header:     resp.Header.Clone(),
		Cookies:    resp.Cookies(),
	}, data
}

func TestAuthRBACCSRFAndSecurityHeaders(t *testing.T) {
	env := newTestEnv(t)

	// Embedded Web UI serves with strict CSP and no external CDN references.
	resp, htmlBody := doReq(t, http.MethodGet, env.srv.URL+"/", "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Contains(t, resp.Header.Get("Content-Security-Policy"), "default-src 'self'")
	require.Equal(t, "DENY", resp.Header.Get("X-Frame-Options"))
	require.Equal(t, "nosniff", resp.Header.Get("X-Content-Type-Options"))
	require.NotContains(t, string(htmlBody), "https://")

	// Unauthenticated API and metrics requests must fail with 401.
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/nodes", "", nil, nil)
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/metrics", "", nil, nil)
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)

	// Health probes work without auth; /readyz flips to 503 when draining.
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/healthz", "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/readyz", "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	env.svc.SetReady(false)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/readyz", "", nil, nil)
	require.Equal(t, http.StatusServiceUnavailable, resp.StatusCode)
	env.svc.SetReady(true)

	// Issue readonly token and user, verify RBAC boundaries.
	resp, body := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/tokens/api", env.bootstrapToken, service.CreateAPITokenRequest{
		Name: "viewer",
		Role: model.RoleReadOnly,
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)
	var roCreated service.CreatedAPIToken
	require.NoError(t, json.Unmarshal(body, &roCreated))

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", env.bootstrapToken, service.CreateUserRequest{
		Name:     "alice",
		Password: "alice-initial-password",
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)

	// Readonly can list nodes/users/metrics, but cannot write or read user passwords/links.
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/users", roCreated.Plaintext, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", roCreated.Plaintext, service.CreateUserRequest{Name: "bob"}, nil)
	require.Equal(t, http.StatusForbidden, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/users/alice/links", roCreated.Plaintext, nil, nil)
	require.Equal(t, http.StatusForbidden, resp.StatusCode)

	// Subscription token must NEVER access /api/v1/* or /metrics.
	resp, body = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/tokens/sub", env.bootstrapToken, service.CreateSubTokenRequest{
		Name:     "alice-phone",
		UserName: "alice",
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)
	var subCreated service.CreatedSubToken
	require.NoError(t, json.Unmarshal(body, &subCreated))

	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/nodes", subCreated.Plaintext, nil, nil)
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/metrics", subCreated.Plaintext, nil, nil)
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)

	// Cross-site browser POST is blocked by Go CrossOriginProtection (CSRF defense).
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", env.bootstrapToken,
		service.CreateUserRequest{Name: "csrf-user"},
		map[string]string{"Sec-Fetch-Site": "cross-site", "Origin": "https://evil.example"},
	)
	require.Equal(t, http.StatusForbidden, resp.StatusCode)

	// Web cookie login + revocation immediately invalidates active session cookies.
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/auth/login", "", map[string]string{"token": roCreated.Plaintext}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	var sessionCookie *http.Cookie
	for _, c := range resp.Cookies {
		if c.Name == sessionCookieName {
			sessionCookie = c
		}
	}
	require.NotNil(t, sessionCookie)
	require.True(t, sessionCookie.HttpOnly)
	require.Equal(t, http.SameSiteStrictMode, sessionCookie.SameSite)

	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/auth/me", "", nil, map[string]string{
		"Cookie": sessionCookie.Name + "=" + sessionCookie.Value,
	})
	require.Equal(t, http.StatusOK, resp.StatusCode)

	resp, _ = doReq(t, http.MethodDelete, env.srv.URL+"/api/v1/tokens/api/"+roCreated.Token.ID, env.bootstrapToken, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+"/api/v1/auth/me", "", nil, map[string]string{
		"Cookie": sessionCookie.Name + "=" + sessionCookie.Value,
	})
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)
}

func TestSubscriptionTwoPhaseRotateRollbackMetricsAndLogRedaction(t *testing.T) {
	env := newTestEnv(t)

	pin := strings.Repeat("b", 64)
	for _, n := range []model.Node{
		{
			ID:         "n1",
			Name:       "Tokyo-1",
			Region:     "ap-northeast",
			Tags:       []string{"asia"},
			Enabled:    true,
			PublicHost: "203.0.113.10",
			UDPPort:    443,
			TCPPort:    443,
			TLSMode:    nodeconfig.TLSModeSelfSigned,
			TLSPin:     pin,
			SNI:        "n1.tsubasax.local",
			Obfs:       true,
			ObfsPrefix: "tls",
			SSH:        model.SSHConfig{Host: "203.0.113.10"},
		},
		{
			ID:         "n2",
			Name:       "Tokyo-2",
			Region:     "ap-northeast",
			Tags:       []string{"asia"},
			Enabled:    true,
			PublicHost: "203.0.113.11",
			UDPPort:    443,
			TCPPort:    443,
			TLSMode:    nodeconfig.TLSModeSelfSigned,
			TLSPin:     pin,
			SNI:        "n2.tsubasax.local",
			Obfs:       true,
			ObfsPrefix: "tls",
			SSH:        model.SSHConfig{Host: "203.0.113.11"},
		},
	} {
		resp, _ := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, n, nil)
		require.Equal(t, http.StatusCreated, resp.StatusCode)
	}

	initialPW := "initial-secret-pw-123456"
	resp, _ := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", env.bootstrapToken, service.CreateUserRequest{
		Name:     "alice",
		Password: initialPW,
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)

	// Initial fleet sync succeeds across n1 and n2.
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/sync", env.bootstrapToken, service.SyncRequest{}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)

	// Issue subscription token and fetch plain + ETag 304 + Base64.
	resp, body := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/tokens/sub", env.bootstrapToken, service.CreateSubTokenRequest{
		Name:     "alice-main",
		UserName: "alice",
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)
	var subTok service.CreatedSubToken
	require.NoError(t, json.Unmarshal(body, &subTok))

	resp, subBody := doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Contains(t, resp.Header.Get("Cache-Control"), "no-store")
	etag := resp.Header.Get("ETag")
	require.NotEmpty(t, etag)
	require.Contains(t, string(subBody), "tsubasa://"+initialPW+"@203.0.113.10:443")
	require.Contains(t, string(subBody), "pin="+pin)

	resp, _ = doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, map[string]string{"If-None-Match": etag})
	require.Equal(t, http.StatusNotModified, resp.StatusCode)

	resp, b64Body := doReq(t, http.MethodGet, env.srv.URL+subTok.Path+"?format=base64", "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	decoded, err := base64.StdEncoding.DecodeString(string(b64Body))
	require.NoError(t, err)
	require.Equal(t, string(subBody), string(decoded))

	// Simulate n2 failing during two-phase password rotation -> n1 must roll back AND subscription must keep initialPW!
	env.op.failNodeID = "n2"
	rotatedPW := "rotated-secret-pw-999999"
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users/alice/rotate", env.bootstrapToken, service.RotateUserRequest{
		NewPassword: rotatedPW,
	}, nil)
	require.Equal(t, http.StatusBadGateway, resp.StatusCode)
	require.Equal(t, 1, env.op.rollbackHits["n1"])
	require.Contains(t, string(env.op.nodePeers["n1"]), initialPW)
	require.NotContains(t, string(env.op.nodePeers["n1"]), rotatedPW)

	resp, subAfterFail := doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Contains(t, string(subAfterFail), initialPW)
	require.NotContains(t, string(subAfterFail), rotatedPW)

	// Recover n2 and re-run two-phase rotation -> succeeds, commits, and updates subscription ETag.
	env.op.failNodeID = ""
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users/alice/rotate", env.bootstrapToken, service.RotateUserRequest{
		NewPassword: rotatedPW,
	}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)

	resp, subAfterOK := doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.NotEqual(t, etag, resp.Header.Get("ETag"))
	require.Contains(t, string(subAfterOK), rotatedPW)
	require.NotContains(t, string(subAfterOK), initialPW)

	// Revoking subscription token immediately blocks access.
	resp, _ = doReq(t, http.MethodDelete, env.srv.URL+"/api/v1/tokens/sub/"+subTok.Token.ID, env.bootstrapToken, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusUnauthorized, resp.StatusCode)

	// Probe health and verify Prometheus + JSON metrics.
	env.svc.HealthAggregator().ProbeAll(context.Background())
	resp, promBody := doReq(t, http.MethodGet, env.srv.URL+"/metrics", env.bootstrapToken, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Equal(t, "text/plain; version=0.0.4; charset=utf-8", resp.Header.Get("Content-Type"))
	require.Contains(t, string(promBody), "tsubasax_control_up 1")
	require.Contains(t, string(promBody), `tsubasax_node_up{node="n1",region="ap-northeast"} 1`)
	require.Contains(t, string(promBody), `tsubasax_control_sync_runs_total{result="rolled_back"} 1`)

	resp, jsonMetrics := doReq(t, http.MethodGet, env.srv.URL+"/metrics?format=json", env.bootstrapToken, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Contains(t, string(jsonMetrics), `"control_up":1`)

	// Strict log redaction audit: no bootstrap token, subscription token, or peer password may leak in logs.
	logs := env.logBuf.String()
	require.NotContains(t, logs, env.bootstrapToken)
	require.NotContains(t, logs, subTok.Plaintext)
	require.NotContains(t, logs, initialPW)
	require.NotContains(t, logs, rotatedPW)
	require.Contains(t, logs, "/sub/[REDACTED]")
}

func TestValidationAlignmentSessionExpiryClampingAndHopRangeRender(t *testing.T) {
	env := newTestEnv(t)

	// 1. High UDP port in 20000..50000 with empty hop_range must render cleanly without overlap error.
	resp, _ := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, model.Node{
		ID:         "high-port",
		Name:       "HighPort",
		Enabled:    true,
		PublicHost: "high.example.com",
		UDPPort:    30000,
		TCPPort:    30000,
		TLSMode:    nodeconfig.TLSModeACME,
		SNI:        "high.example.com",
		Obfs:       true,
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", env.bootstrapToken, service.CreateUserRequest{
		Name:     "bob",
		Password: "bob-password-123",
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)

	resp, linksBody := doReq(t, http.MethodGet, env.srv.URL+"/api/v1/users/bob/links", env.bootstrapToken, nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Contains(t, string(linksBody), "tsubasa://bob-password-123@high.example.com:30000")

	// 2. Invalid look/transport and tls_mode=acme with IP must be rejected at node creation time.
	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, model.Node{
		ID:         "bad-acme",
		Name:       "BadACME",
		Enabled:    true,
		PublicHost: "203.0.113.55",
		UDPPort:    443,
		TCPPort:    443,
		TLSMode:    nodeconfig.TLSModeACME,
	}, nil)
	require.Equal(t, http.StatusBadRequest, resp.StatusCode)

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, model.Node{
		ID:         "bad-look",
		Name:       "BadLook",
		Enabled:    true,
		PublicHost: "look.example.com",
		UDPPort:    443,
		TCPPort:    443,
		TLSMode:    nodeconfig.TLSModeACME,
		SNI:        "look.example.com",
		Look:       "tls",
		Transport:  "udp",
	}, nil)
	require.Equal(t, http.StatusBadRequest, resp.StatusCode)

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, model.Node{
		ID:         "bad-look-tcp",
		Name:       "BadLookTCP",
		Enabled:    true,
		PublicHost: "look.example.com",
		UDPPort:    443,
		TCPPort:    443,
		TLSMode:    nodeconfig.TLSModeACME,
		SNI:        "look.example.com",
		Look:       "tls",
		Transport:  "tcp",
	}, nil)
	require.Equal(t, http.StatusBadRequest, resp.StatusCode)

	// 3. Session cookie expiry must be clamped to backing API token ExpiresAt.
	shortExp := time.Now().UTC().Add(5 * time.Minute)
	resp, tokBody := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/tokens/api", env.bootstrapToken, service.CreateAPITokenRequest{
		Name:      "short-lived",
		Role:      model.RoleReadOnly,
		ExpiresAt: shortExp,
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)
	var issued service.CreatedAPIToken
	require.NoError(t, json.Unmarshal(tokBody, &issued))

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/auth/login", "", map[string]string{"token": issued.Plaintext}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	var cookie *http.Cookie
	for _, c := range resp.Cookies {
		if c.Name == sessionCookieName {
			cookie = c
		}
	}
	require.NotNil(t, cookie)
	require.False(t, cookie.Expires.After(shortExp.Add(time.Second)))
}

func TestSubscriptionUserInfoAggregationRestartAndConfigurability(t *testing.T) {
	env := newTestEnv(t)

	for _, n := range []model.Node{
		{ID: "n1", Name: "N1", Enabled: true, PublicHost: "203.0.113.10", UDPPort: 443, TCPPort: 443, TLSMode: nodeconfig.TLSModeSelfSigned, SSH: model.SSHConfig{Host: "203.0.113.10"}},
		{ID: "n2", Name: "N2", Enabled: true, PublicHost: "203.0.113.20", UDPPort: 443, TCPPort: 443, TLSMode: nodeconfig.TLSModeSelfSigned, SSH: model.SSHConfig{Host: "203.0.113.20"}},
	} {
		resp, _ := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/nodes", env.bootstrapToken, n, nil)
		require.Equal(t, http.StatusCreated, resp.StatusCode)
	}

	// Create user with quota (5000 bytes) and past expiry (display-only: must NOT block subscription!).
	exp := time.Date(2025, 1, 1, 0, 0, 0, 0, time.UTC)
	resp, _ := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/users", env.bootstrapToken, service.CreateUserRequest{
		Name:              "alice",
		Password:          "alice-sub-secret",
		TrafficQuotaBytes: 5000,
		ExpiresAt:         exp,
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)

	resp, body := doReq(t, http.MethodPost, env.srv.URL+"/api/v1/tokens/sub", env.bootstrapToken, service.CreateSubTokenRequest{
		Name:     "alice-sub",
		UserName: "alice",
	}, nil)
	require.Equal(t, http.StatusCreated, resp.StatusCode)
	var subTok service.CreatedSubToken
	require.NoError(t, json.Unmarshal(body, &subTok))

	// First sync aggregates usage from both nodes.
	since1 := time.Date(2026, 12, 26, 2, 0, 0, 0, time.UTC)
	env.op.mu.Lock()
	env.op.nodeUsage["n1"] = []nodeapp.ControlUserUsage{
		{Name: "alice", BytesFromClient: 1000, BytesToClient: 3000, Since: since1},
	}
	env.op.nodeUsage["n2"] = []nodeapp.ControlUserUsage{
		{Name: "alice", BytesFromClient: 500, BytesToClient: 1500, Since: since1},
	}
	env.op.mu.Unlock()

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/sync", env.bootstrapToken, service.SyncRequest{}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)

	// Second sync simulates n1 restart (counters reset to 200/800) + n2 growth (700/2000).
	// Total upload = (1000 + 200) + 700 = 1900, download = (3000 + 800) + 2000 = 5800 (> 5000 quota).
	env.op.mu.Lock()
	env.op.nodeUsage["n1"] = []nodeapp.ControlUserUsage{
		{Name: "alice", BytesFromClient: 200, BytesToClient: 800, Since: since1.Add(time.Hour)},
	}
	env.op.nodeUsage["n2"] = []nodeapp.ControlUserUsage{
		{Name: "alice", BytesFromClient: 700, BytesToClient: 2000, Since: since1},
	}
	env.op.mu.Unlock()

	resp, _ = doReq(t, http.MethodPost, env.srv.URL+"/api/v1/sync", env.bootstrapToken, service.SyncRequest{}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)

	// Over-quota and expired user still receives 200 OK with exact Subscription-Userinfo header.
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	expectedHeader := "upload=1900; download=5800; total=5000; expire=1735689600"
	require.Equal(t, expectedHeader, resp.Header.Get("Subscription-Userinfo"))
	etag := resp.Header.Get("ETag")
	require.NotEmpty(t, etag)

	// 304 Not Modified and HEAD also carry Subscription-Userinfo.
	resp, _ = doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, map[string]string{"If-None-Match": etag})
	require.Equal(t, http.StatusNotModified, resp.StatusCode)
	require.Equal(t, expectedHeader, resp.Header.Get("Subscription-Userinfo"))

	resp, _ = doReq(t, http.MethodHead, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Equal(t, expectedHeader, resp.Header.Get("Subscription-Userinfo"))

	// PUT user updates quota, clears expires_at, and resets traffic counters.
	resp, uBody := doReq(t, http.MethodPut, env.srv.URL+"/api/v1/users/alice", env.bootstrapToken, map[string]any{
		"traffic_quota_bytes": 10000,
		"expires_at":          nil,
		"reset_traffic":       true,
	}, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	var uView model.UserView
	require.NoError(t, json.Unmarshal(uBody, &uView))
	require.Equal(t, uint64(10000), uView.TrafficQuotaBytes)
	require.Zero(t, uView.TrafficUpload)
	require.Zero(t, uView.TrafficDownload)
	require.True(t, uView.ExpiresAt.IsZero())

	resp, _ = doReq(t, http.MethodGet, env.srv.URL+subTok.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Equal(t, "upload=0; download=0; total=10000; expire=0", resp.Header.Get("Subscription-Userinfo"))

	// Disabling Subscription-Userinfo omits the response header even when quota/expiry are configured.
	st, err := store.OpenJSON(filepath.Join(t.TempDir(), "state-no-ui.json"), nil)
	require.NoError(t, err)
	svcOff, err := service.New(service.Options{
		Store:                       st,
		DisableSubscriptionUserInfo: true,
	})
	require.NoError(t, err)
	_, err = svcOff.CreateUser(service.CreateUserRequest{Name: "bob", Password: "bob-password", TrafficQuotaBytes: 9999})
	require.NoError(t, err)
	tokOff, err := svcOff.CreateSubToken(service.CreateSubTokenRequest{Name: "bob-sub", UserName: "bob"})
	require.NoError(t, err)
	srvOff, err := NewServer(ServerOptions{Service: svcOff})
	require.NoError(t, err)
	tsOff := httptest.NewServer(srvOff)
	defer tsOff.Close()

	resp, _ = doReq(t, http.MethodGet, tsOff.URL+tokOff.Path, "", nil, nil)
	require.Equal(t, http.StatusOK, resp.StatusCode)
	require.Empty(t, resp.Header.Get("Subscription-Userinfo"))
}
