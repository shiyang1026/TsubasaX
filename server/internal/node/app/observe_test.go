package app_test

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/app"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

func TestFlowsAndMeshMapControlSocketObservability(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	sockPath := tempUnixSocketPath(t, "obs.sock")
	ln, err := net.Listen("unix", sockPath)
	require.NoError(t, err)

	openedAt := time.Date(2026, 12, 27, 14, 0, 0, 0, time.UTC)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/flows", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{
				"user":              "alice",
				"kind":              "tcp",
				"to":                "1.1.1.1:443",
				"bytes_from_client": 2048,
				"bytes_to_client":   8192,
				"opened":            openedAt.Format(time.RFC3339),
			},
		})
	})
	mux.HandleFunc("GET /v1/map", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"self":            "node-id-self",
			"digest":          "deadbeef",
			"sent":            12,
			"handed_on_bytes": 4096,
			"nodes": []map[string]any{
				{
					"id":     "node-id-self",
					"name":   "tokyo",
					"can":    "relay,exit,leave,open",
					"rank":   1,
					"inside": "10.1.2.3",
					"runs":   "tsubasa-tun v313.05",
					"links": []map[string]any{
						{
							"to":        "node-id-hk",
							"name":      "hk",
							"rtt_ms":    24.5,
							"loss":      0.0,
							"rate_mbps": 450.2,
							"via":       false,
						},
					},
				},
			},
			"invitations": []map[string]any{
				{
					"id":    "inv-1",
					"can":   "server",
					"until": "2026-12-28T14:00:00Z",
				},
			},
		})
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() { _ = srv.Serve(ln) }()
	defer func() { _ = srv.Close() }()

	runner := &fakeRunner{svcActive: true, nftActive: true}
	a, tsBin := newTestApp(t, runner)
	var logBuf bytes.Buffer
	a.Logger = slog.New(slog.NewJSONHandler(&logBuf, nil))

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeSystemd
	cfg.PublicHost = "203.0.113.10"
	cfg.TCPPort = 0
	cfg.TLSMode = config.TLSModeNone
	cfg.ControlSocket = sockPath
	cfg.MeshDir = filepath.Join(a.Paths.StateDir, "mesh")
	cfg.TsubasaBin = tsBin
	cfg.CreatedAt = openedAt
	cfg.UpdatedAt = openedAt
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	flows, err := a.Flows(context.Background())
	require.NoError(t, err)
	require.Len(t, flows, 1)
	assert.Equal(t, "alice", flows[0].User)
	assert.Equal(t, "tcp", flows[0].Kind)
	assert.Equal(t, "1.1.1.1:443", flows[0].To)
	assert.Equal(t, uint64(8192), flows[0].BytesToClient)
	assert.True(t, flows[0].Opened.Equal(openedAt))
	assert.Contains(t, logBuf.String(), `"event":"flows_query_started"`)
	assert.Contains(t, logBuf.String(), `"event":"flows_query_succeeded"`)

	logBuf.Reset()
	m, err := a.MeshMap(context.Background())
	require.NoError(t, err)
	assert.Equal(t, "node-id-self", m.Self)
	assert.Equal(t, "deadbeef", m.Digest)
	require.Len(t, m.Nodes, 1)
	assert.Equal(t, "tokyo", m.Nodes[0].Name)
	assert.Equal(t, "10.1.2.3", m.Nodes[0].Inside)
	require.Len(t, m.Nodes[0].Links, 1)
	assert.Equal(t, "hk", m.Nodes[0].Links[0].Name)
	require.Len(t, m.Invitations, 1)
	assert.Contains(t, logBuf.String(), `"event":"mesh_map_query_started"`)
	assert.Contains(t, logBuf.String(), `"event":"mesh_map_query_succeeded"`)

	// Legacy server returning 404 for /v1/flows and /v1/map yields clear sentinel errors.
	legacySock := tempUnixSocketPath(t, "legacy-obs.sock")
	lnLegacy, err := net.Listen("unix", legacySock)
	require.NoError(t, err)
	legacySrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v1/flows" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.WriteHeader(http.StatusNotFound)
		}),
		ReadHeaderTimeout: 5 * time.Second,
	}
	go func() { _ = legacySrv.Serve(lnLegacy) }()
	defer func() { _ = legacySrv.Close() }()

	cfg.ControlSocket = legacySock
	cfg.MeshDir = ""
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	_, err = a.Flows(context.Background())
	require.ErrorIs(t, err, app.ErrFlowsUnsupported)

	_, err = a.MeshMap(context.Background())
	require.ErrorIs(t, err, app.ErrMeshMapUnsupported)
	assert.Contains(t, err.Error(), "mesh_dir is not configured")

	// Non-404 error responses must redact any embedded Mesh credentials.
	errSock := tempUnixSocketPath(t, "err-obs.sock")
	lnErr, err := net.Listen("unix", errSock)
	require.NoError(t, err)
	errSrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = w.Write([]byte("internal error tsubasa-owner:SECRET_OWNER_LEAK tsubasa-share:SECRET_SHARE_LEAK"))
		}),
		ReadHeaderTimeout: 5 * time.Second,
	}
	go func() { _ = errSrv.Serve(lnErr) }()
	defer func() { _ = errSrv.Close() }()

	logBuf.Reset()
	cfg.ControlSocket = errSock
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	_, err = a.MeshMap(context.Background())
	require.Error(t, err)
	assert.NotContains(t, err.Error(), "SECRET_OWNER_LEAK")
	assert.NotContains(t, err.Error(), "SECRET_SHARE_LEAK")
	assert.NotContains(t, logBuf.String(), "SECRET_OWNER_LEAK")
	assert.NotContains(t, logBuf.String(), "SECRET_SHARE_LEAK")
	assert.Contains(t, err.Error(), "tsubasa-owner:[REDACTED]")
	assert.Contains(t, err.Error(), "tsubasa-share:[REDACTED]")

	// Fallback to <mesh_dir>/control.sock when main ControlSocket is absent.
	meshDir := filepath.Join(t.TempDir(), "m")
	require.NoError(t, os.MkdirAll(meshDir, 0o700))
	meshSock := filepath.Join(meshDir, "control.sock")
	lnMesh, err := net.Listen("unix", meshSock)
	require.NoError(t, err)
	meshSrv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() { _ = meshSrv.Serve(lnMesh) }()
	defer func() { _ = meshSrv.Close() }()

	cfg.ControlSocket = ""
	cfg.MeshDir = meshDir
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	m2, err := a.MeshMap(context.Background())
	require.NoError(t, err)
	assert.Equal(t, "node-id-self", m2.Self)
}

func TestDoctorNFTablesFeaturesCheckActiveAndDegraded(t *testing.T) {
	runner := &fakeRunner{
		ufwActive: true,
		tsubasaTableOut: map[string]string{
			"tsubasa_443": "table inet tsubasa_443 {\n    chain comes {}\n    chain nobodys {}\n}\n",
		},
	}
	a, tsBin := newTestApp(t, runner)
	var logBuf bytes.Buffer
	a.Logger = slog.New(slog.NewJSONHandler(&logBuf, nil))

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:         "NFT-Features",
		DeployMode:       config.DeployModeSystemd,
		PublicHost:       "203.0.113.10",
		UDPPort:          443,
		TCPPort:          0,
		Obfs:             true,
		FEC:              true,
		HARQ:             true,
		Streams:          true,
		IdleTimeout:      "2m",
		TsubasaBin:       tsBin,
		FreePortFallback: true,
		OpenNAT:          true,
	})
	require.NoError(t, err)

	doc := a.Doctor(context.Background())
	checks := make(map[string]app.DoctorCheck, len(doc.Checks))
	for _, c := range doc.Checks {
		checks[c.Name] = c
	}
	assert.True(t, checks["nftables_features"].OK)
	assert.Contains(t, checks["nftables_features"].Detail, "source_port_isolation")
	assert.Contains(t, checks["nftables_features"].Detail, "confused_tcp_guard")
	assert.Contains(t, checks["nftables_features"].Detail, "udp_flood_guard(tsubasa_443)")
	assert.Contains(t, checks["nftables_features"].Detail, "free_port_fallback(tsubasa_443)")
	assert.Contains(t, checks["nftables_features"].Detail, "open_nat")
	assert.NotContains(t, checks["nftables_features"].Detail, "warning:")

	// Simulate kernel-degraded live table: missing source_port_isolation, delegated tsubasa table, and open_nat.
	logBuf.Reset()
	runner.nftTableOut = "table inet tsubasax_node {\n    chain postrouting { ip saddr 10.9.0.0/24 masquerade }\n}\n"
	runner.tsubasaTableOut = nil
	docDegraded := a.Doctor(context.Background())
	degradedChecks := make(map[string]app.DoctorCheck, len(docDegraded.Checks))
	for _, c := range docDegraded.Checks {
		degradedChecks[c.Name] = c
	}
	assert.True(t, degradedChecks["nftables_features"].OK)
	assert.Contains(t, degradedChecks["nftables_features"].Detail, "warning:")
	assert.Contains(t, degradedChecks["nftables_features"].Detail, "free_port_fallback(tsubasa_443)")
	assert.Contains(t, degradedChecks["nftables_features"].Detail, "open_nat")
	assert.Contains(t, degradedChecks["nftables_features"].Detail, "source_port_isolation")
	assert.Contains(t, degradedChecks["nftables_features"].Detail, "confused_tcp_guard")
	assert.Contains(t, logBuf.String(), `"event":"doctor_check_warning"`)
}

func TestDoctorControlSocketSecurityAndLookQUICSparePorts(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	sockPath := tempUnixSocketPath(t, "ctl.sock")
	ln, err := net.Listen("unix", sockPath)
	require.NoError(t, err)
	defer func() { _ = ln.Close() }()
	require.NoError(t, os.Chmod(sockPath, 0o600))

	runner := &fakeRunner{svcActive: true, nftActive: true}
	a, tsBin := newTestApp(t, runner)

	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Look-QUIC-Single",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     0,
		Obfs:        false,
		Look:        config.LookQUIC,
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
	})
	require.NoError(t, err)

	cfg, err := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, err)
	cfg.ControlSocket = sockPath
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	doc := a.Doctor(context.Background())
	checks := make(map[string]app.DoctorCheck, len(doc.Checks))
	for _, c := range doc.Checks {
		checks[c.Name] = c
	}
	assert.True(t, checks["control_socket"].OK)
	assert.Contains(t, checks["control_socket"].Detail, "0600")
	assert.True(t, checks["look_quic_spare_ports"].OK)
	assert.Contains(t, checks["look_quic_spare_ports"].Detail, "warning:")
	assert.Contains(t, checks["look_quic_spare_ports"].Detail, "--free-port-fallback")

	// World-accessible socket permissions must fail doctor.
	require.NoError(t, os.Chmod(sockPath, 0o666))
	docBadPerm := a.Doctor(context.Background())
	badChecks := make(map[string]app.DoctorCheck, len(docBadPerm.Checks))
	for _, c := range docBadPerm.Checks {
		badChecks[c.Name] = c
	}
	assert.False(t, badChecks["control_socket"].OK)
	assert.Contains(t, badChecks["control_socket"].Detail, "world access must be disabled")
	assert.False(t, docBadPerm.Healthy)

	// Restore strict socket mode and enable free_port_fallback -> spare ports warning clears.
	require.NoError(t, os.Chmod(sockPath, 0o600))
	cfg.FreePortFallback = true
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	docSpare := a.Doctor(context.Background())
	spareChecks := make(map[string]app.DoctorCheck, len(docSpare.Checks))
	for _, c := range docSpare.Checks {
		spareChecks[c.Name] = c
	}
	assert.True(t, spareChecks["control_socket"].OK)
	assert.True(t, spareChecks["look_quic_spare_ports"].OK)
	assert.NotContains(t, spareChecks["look_quic_spare_ports"].Detail, "warning:")
	assert.Contains(t, spareChecks["look_quic_spare_ports"].Detail, "table inet tsubasa_443")
}
