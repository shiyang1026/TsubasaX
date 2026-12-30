package app_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/app"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/link"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

func TestInstallUpgradeDoctorAndControlCoexistenceWithMesh(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	meshDir := filepath.Join(a.Paths.StateDir, "mesh")

	res, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Tokyo-Mesh",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
		MeshDir:     meshDir,
		MeshOut:     "hk>tokyo",
		MeshDirSet:  true,
		MeshOutSet:  true,
	})
	require.NoError(t, err)
	assert.Equal(t, meshDir, res.Config.MeshDir)
	assert.Equal(t, "hk>tokyo", res.Config.MeshOut)

	info, err := os.Stat(meshDir)
	require.NoError(t, err)
	assert.True(t, info.IsDir())
	assert.Equal(t, os.FileMode(0o700), info.Mode().Perm())

	serverTOML, err := os.ReadFile(a.Paths.ServerTOMLPath())
	require.NoError(t, err)
	assert.Contains(t, string(serverTOML), fmt.Sprintf("mesh = %q", meshDir))
	assert.Contains(t, string(serverTOML), `out = "hk>tokyo"`)

	unitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
	unitBytes, err := os.ReadFile(unitPath)
	require.NoError(t, err)
	assert.Contains(t, string(unitBytes), "ProtectSystem=strict")
	assert.Contains(t, string(unitBytes), "ReadWritePaths="+meshDir)

	doc := a.Doctor(context.Background())
	checks := make(map[string]app.DoctorCheck, len(doc.Checks))
	for _, c := range doc.Checks {
		checks[c.Name] = c
	}
	assert.True(t, checks["mesh_dir"].OK, "mesh_dir check failed: %+v", checks["mesh_dir"])
	assert.Contains(t, checks["mesh_dir"].Detail, "mode 0700")
	assert.Contains(t, checks["mesh_dir"].Detail, "out=hk>tokyo")
	// Before mesh new/join creates <mesh_dir>/network, doctor warns operator to initialize.
	assert.Contains(t, checks["mesh_dir"].Detail, "warning:")
	assert.Contains(t, checks["mesh_dir"].Detail, "mesh new")

	// Once <mesh_dir>/network exists, the initialization warning disappears.
	require.NoError(t, os.WriteFile(filepath.Join(meshDir, "network"), []byte("net-id\n"), 0o600))
	docInit := a.Doctor(context.Background())
	for _, c := range docInit.Checks {
		if c.Name == "mesh_dir" {
			assert.True(t, c.OK)
			assert.NotContains(t, c.Detail, "warning:")
		}
	}

	// Control-plane reconciliation reinstall (--preserve-peers without --mesh-dir/--mesh-out)
	// must preserve node-local Mesh configuration, server.toml entries, and ReadWritePaths.
	reconciled, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:              "Tokyo-Mesh",
		DeployMode:            config.DeployModeSystemd,
		PublicHost:            "203.0.113.10",
		UDPPort:               443,
		TCPPort:               443,
		TunName:               "tsub0",
		TunCIDR:               "10.9.0.1/24",
		TunMTU:                1380,
		Obfs:                  true,
		FEC:                   true,
		HARQ:                  true,
		Streams:               true,
		IdleTimeout:           "2m",
		TsubasaBin:            tsBin,
		PreserveExistingPeers: true,
	})
	require.NoError(t, err)
	assert.Equal(t, meshDir, reconciled.Config.MeshDir)
	assert.Equal(t, "hk>tokyo", reconciled.Config.MeshOut)

	// Doctor fails when mesh_dir has loose permissions.
	require.NoError(t, os.Chmod(meshDir, 0o755))
	docLoose := a.Doctor(context.Background())
	for _, c := range docLoose.Checks {
		if c.Name == "mesh_dir" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "0700")
		}
	}

	// Doctor fails when systemd unit is missing ReadWritePaths=<MeshDir>.
	require.NoError(t, os.Chmod(meshDir, 0o700))
	legacyUnit := strings.ReplaceAll(string(unitBytes), "ReadWritePaths="+meshDir+"\n", "")
	require.NoError(t, os.WriteFile(unitPath, []byte(legacyUnit), 0o644))
	docNoRW := a.Doctor(context.Background())
	for _, c := range docNoRW.Checks {
		if c.Name == "mesh_dir" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "ReadWritePaths=")
		}
	}

	// Upgrade restores 0700 permissions, re-adds ReadWritePaths=, runs daemon-reload, and restarts.
	require.NoError(t, os.Chmod(meshDir, 0o755))
	bundleBytes := buildTestBundleTarGz(t, map[string][]byte{
		"tsubasax-node": []byte("node-v2"),
		"tsubasa-tun":   []byte("tsubasa-v2"),
		"LICENSE":       []byte("PolyForm-Noncommercial-1.0.0"),
		"NOTICE":        []byte("Required Notice"),
	})
	bundleSum := sha256.Sum256(bundleBytes)
	bundleName := "tsubasax-node-tsubasa-noncommercial-v0.5.0-linux-amd64.tar.gz"
	dlSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/SHA256SUMS":
			fmt.Fprintf(w, "%s  %s\n", hex.EncodeToString(bundleSum[:]), bundleName)
		case "/" + bundleName:
			_, _ = w.Write(bundleBytes)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer dlSrv.Close()
	a.HTTPClient = dlSrv.Client()
	runner.calls = nil

	upRes, err := a.Upgrade(context.Background(), app.UpgradeOptions{
		Version:        "v0.5.0",
		ReleaseBaseURL: dlSrv.URL,
		Arch:           "amd64",
	})
	require.NoError(t, err)
	assert.Equal(t, "systemd_restart", upRes.ReloadMethod)
	assert.Contains(t, runner.calls, "systemctl daemon-reload")

	refreshedUnit, err := os.ReadFile(unitPath)
	require.NoError(t, err)
	assert.Contains(t, string(refreshedUnit), "ReadWritePaths="+meshDir)
	infoAfter, err := os.Stat(meshDir)
	require.NoError(t, err)
	assert.Equal(t, os.FileMode(0o700), infoAfter.Mode().Perm())

	// Doctor fails when mesh_dir is missing or is a regular file.
	require.NoError(t, os.RemoveAll(meshDir))
	docMissing := a.Doctor(context.Background())
	for _, c := range docMissing.Checks {
		if c.Name == "mesh_dir" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "unavailable")
		}
	}
	require.NoError(t, os.WriteFile(meshDir, []byte("not-a-dir"), 0o600))
	docFile := a.Doctor(context.Background())
	for _, c := range docFile.Checks {
		if c.Name == "mesh_dir" {
			assert.False(t, c.OK)
			assert.Contains(t, c.Detail, "not a directory")
		}
	}
}

type meshCaptureRunner struct {
	gotName string
	gotArgs []string
	res     system.CommandResult
	err     error
}

func (r *meshCaptureRunner) Run(_ context.Context, name string, args ...string) (system.CommandResult, error) {
	r.gotName = name
	r.gotArgs = append([]string(nil), args...)
	return r.res, r.err
}

func (r *meshCaptureRunner) RunWithStdin(ctx context.Context, _ string, name string, args ...string) (system.CommandResult, error) {
	return r.Run(ctx, name, args...)
}

func (r *meshCaptureRunner) LookPath(name string) (string, error) {
	return "/usr/local/bin/" + name, nil
}

func TestAppMeshSubcommandsAndSecretRedaction(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))

	root := t.TempDir()
	cfgDir := filepath.Join(root, "etc")
	stateDir := filepath.Join(root, "var")
	meshDir := filepath.Join(stateDir, "custom-mesh")
	tsBin := filepath.Join(root, "tsubasa-tun")

	cfg := config.DefaultNodeConfig()
	cfg.PublicHost = "203.0.113.10"
	cfg.TCPPort = 0
	cfg.TLSMode = config.TLSModeNone
	cfg.TsubasaBin = tsBin
	cfg.MeshDir = meshDir
	require.NoError(t, config.Save(config.Paths{ConfigDir: cfgDir, StateDir: stateDir}.NodeJSONPath(), cfg))

	runner := &meshCaptureRunner{
		res: system.CommandResult{
			Stdout: "tsubasa-owner:SUPER_SECRET_OWNER_KEY_12345\n",
		},
	}
	a := app.New(config.Paths{ConfigDir: cfgDir, StateDir: stateDir}, logger)
	a.Runner = runner

	var stdout, stderr bytes.Buffer
	err := a.Mesh(context.Background(), app.MeshOptions{
		Subcommand: "new",
		Args:       []string{"tokyo", "-can", "server"},
	}, &stdout, &stderr)
	require.NoError(t, err)
	assert.Equal(t, tsBin, runner.gotName)
	assert.Equal(t, []string{"mesh", "new", meshDir, "tokyo", "-can", "server"}, runner.gotArgs)
	assert.Equal(t, "tsubasa-owner:SUPER_SECRET_OWNER_KEY_12345\n", stdout.String())
	assert.Contains(t, logBuf.String(), `"event":"mesh_command_started"`)
	assert.Contains(t, logBuf.String(), `"event":"mesh_command_succeeded"`)
	assert.NotContains(t, logBuf.String(), "SUPER_SECRET_OWNER_KEY_12345")

	info, statErr := os.Stat(meshDir)
	require.NoError(t, statErr)
	assert.Equal(t, os.FileMode(0o700), info.Mode().Perm())

	// Failure must redact tsubasa-join:, tsubasa-owner:, and -key values in both error and logs.
	logBuf.Reset()
	stdout.Reset()
	stderr.Reset()
	runner.res = system.CommandResult{
		Stderr:   "bad invitation tsubasa-join:INVITE_SECRET_999 and tsubasa-share:SHARE_SECRET_666 with -key tsubasa-owner:OWNER_SECRET_888",
		ExitCode: 1,
	}
	runner.err = errors.New("tsubasa-tun mesh join " + meshDir + " tsubasa-share:SHARE_SECRET_666 -key=RAW_KEY_777: exit status 1")

	err = a.Mesh(context.Background(), app.MeshOptions{
		Subcommand: "join",
		Args:       []string{"tsubasa-share:SHARE_SECRET_666", "-name", "tokyo"},
	}, &stdout, &stderr)
	require.Error(t, err)
	assert.NotContains(t, err.Error(), "INVITE_SECRET_999")
	assert.NotContains(t, err.Error(), "SHARE_SECRET_666")
	assert.NotContains(t, err.Error(), "OWNER_SECRET_888")
	assert.NotContains(t, err.Error(), "RAW_KEY_777")
	assert.Contains(t, err.Error(), "tsubasa-join:[REDACTED]")
	assert.Contains(t, err.Error(), "tsubasa-share:[REDACTED]")
	assert.Contains(t, err.Error(), "tsubasa-owner:[REDACTED]")
	assert.NotContains(t, logBuf.String(), "INVITE_SECRET_999")
	assert.NotContains(t, logBuf.String(), "SHARE_SECRET_666")
	assert.NotContains(t, logBuf.String(), "OWNER_SECRET_888")

	// When node.json is absent, default mesh dir falls back to <state-dir>/mesh.
	emptyRoot := t.TempDir()
	emptyState := filepath.Join(emptyRoot, "state")
	a2 := app.New(config.Paths{ConfigDir: filepath.Join(emptyRoot, "etc"), StateDir: emptyState}, logger)
	runner2 := &meshCaptureRunner{res: system.CommandResult{Stdout: "tokyo 10.1.2.3 server\n"}}
	a2.Runner = runner2
	stdout.Reset()
	require.NoError(t, a2.Mesh(context.Background(), app.MeshOptions{Subcommand: "show"}, &stdout, &stderr))
	assert.Equal(t, config.DefaultTsubasaBin, runner2.gotName)
	assert.Equal(t, []string{"mesh", "show", filepath.Join(emptyState, "mesh")}, runner2.gotArgs)
	assert.Contains(t, stdout.String(), "tokyo 10.1.2.3")
}

func TestRedactMeshSecrets(t *testing.T) {
	in := `failed: tsubasa-owner:abc123_XYZ, "tsubasa-join:def456-UVW", tsubasa-share:ghi789_000, TSUBASA-SHARE:MixedShare99, Tsubasa-Join:MixedJoin88, -key=rawKey1 -key rawKey2 -KEY=UpperKey3 -Key MixedKey4 -key tsubasa-owner:nested999 -key=TSUBASA-OWNER:MixedOwner77`
	want := `failed: tsubasa-owner:[REDACTED], "tsubasa-join:[REDACTED]", tsubasa-share:[REDACTED], TSUBASA-SHARE:[REDACTED], Tsubasa-Join:[REDACTED], -key=[REDACTED] -key [REDACTED] -KEY=[REDACTED] -Key [REDACTED] -key tsubasa-owner:[REDACTED] -key=TSUBASA-OWNER:[REDACTED]`
	got := app.RedactMeshSecrets(in)
	assert.Equal(t, want, got)
	assert.Equal(t, want, app.RedactMeshSecrets(got), "redaction must be idempotent")

	plain := "tsubasa-tun mesh show /var/lib/tsubasax-node/mesh: all nodes healthy"
	assert.Equal(t, plain, app.RedactMeshSecrets(plain))
}

func TestDoctorMeshRemoteBoundaryCheck(t *testing.T) {
	// Keep Unix socket path below Darwin's 104-byte sun_path limit.
	t.Setenv("TMPDIR", "/tmp")

	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	var logBuf bytes.Buffer
	a.Logger = slog.New(slog.NewJSONHandler(&logBuf, nil))
	meshDir := filepath.Join(a.Paths.StateDir, "mesh")

	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:    "Tokyo-Mesh-Boundary",
		DeployMode:  config.DeployModeSystemd,
		PublicHost:  "203.0.113.10",
		UDPPort:     443,
		TCPPort:     443,
		TunName:     "tsub0",
		TunCIDR:     "10.9.0.1/24",
		TunMTU:      1380,
		Obfs:        true,
		FEC:         true,
		HARQ:        true,
		Streams:     true,
		IdleTimeout: "2m",
		TsubasaBin:  tsBin,
		MeshDir:     meshDir,
		MeshDirSet:  true,
	})
	require.NoError(t, err)

	findCheck := func(doc app.DoctorReport, name string) (app.DoctorCheck, bool) {
		for _, c := range doc.Checks {
			if c.Name == name {
				return c, true
			}
		}
		return app.DoctorCheck{}, false
	}

	// 1. Healthy systemd sandbox before control.sock exists: pending remote observation, sandbox intact.
	logBuf.Reset()
	docPending := a.Doctor(context.Background())
	chk, ok := findCheck(docPending, "mesh_remote_boundary")
	require.True(t, ok)
	assert.True(t, chk.OK)
	assert.Contains(t, chk.Detail, "pending")
	assert.Contains(t, chk.Detail, "ProtectSystem=strict")
	assert.Contains(t, logBuf.String(), `"event":"doctor_mesh_remote_boundary_checked"`)
	assert.Contains(t, logBuf.String(), `"ok":true`)
	assert.Contains(t, logBuf.String(), `"control_socket_active":false`)
	assert.Contains(t, logBuf.String(), `"config_write_blocked":true`)
	assert.Contains(t, logBuf.String(), `"binary_write_blocked":true`)

	// 2. Active control.sock inside meshDir transitions remote read-only observation to ready.
	sockPath := filepath.Join(meshDir, "control.sock")
	ln, lerr := net.Listen("unix", sockPath)
	require.NoError(t, lerr)
	defer func() { _ = ln.Close() }()
	require.NoError(t, os.Chmod(sockPath, 0o600))

	logBuf.Reset()
	docReady := a.Doctor(context.Background())
	chkReady, ok := findCheck(docReady, "mesh_remote_boundary")
	require.True(t, ok)
	assert.True(t, chkReady.OK)
	assert.Contains(t, chkReady.Detail, "ready")
	assert.Contains(t, chkReady.Detail, "control.sock active")
	assert.Contains(t, logBuf.String(), `"event":"doctor_mesh_remote_boundary_checked"`)
	assert.Contains(t, logBuf.String(), `"control_socket_active":true`)

	// 2b. World-accessible control.sock inside meshDir must fail mesh_remote_boundary.
	require.NoError(t, os.Chmod(sockPath, 0o666))
	docWorldSock := a.Doctor(context.Background())
	chkWorld, ok := findCheck(docWorldSock, "mesh_remote_boundary")
	require.True(t, ok)
	assert.False(t, chkWorld.OK)
	assert.Contains(t, chkWorld.Detail, "world access must be disabled")
	require.NoError(t, os.Chmod(sockPath, 0o600))

	// 3. Removing ProtectSystem=strict must fail mesh_remote_boundary.
	unitPath := system.UnitPath(a.SystemdDir, system.UnitMainService)
	origUnit, rerr := os.ReadFile(unitPath)
	require.NoError(t, rerr)
	noStrictUnit := strings.ReplaceAll(string(origUnit), "ProtectSystem=strict\n", "")
	require.NoError(t, os.WriteFile(unitPath, []byte(noStrictUnit), 0o644))

	logBuf.Reset()
	docNoStrict := a.Doctor(context.Background())
	chkNoStrict, ok := findCheck(docNoStrict, "mesh_remote_boundary")
	require.True(t, ok)
	assert.False(t, chkNoStrict.OK)
	assert.Contains(t, chkNoStrict.Detail, "ProtectSystem=strict")
	assert.Contains(t, logBuf.String(), `"event":"doctor_mesh_remote_boundary_checked"`)
	assert.Contains(t, logBuf.String(), `"protect_system_strict":false`)

	// 4. Exposing config directory and binary path via ReadWritePaths must fail mesh_remote_boundary.
	exposedUnit := string(origUnit) + "\nReadWritePaths=" + a.Paths.ConfigDir + " " + filepath.Dir(tsBin) + "\n"
	require.NoError(t, os.WriteFile(unitPath, []byte(exposedUnit), 0o644))

	logBuf.Reset()
	docExposed := a.Doctor(context.Background())
	chkExposed, ok := findCheck(docExposed, "mesh_remote_boundary")
	require.True(t, ok)
	assert.False(t, chkExposed.OK)
	assert.Contains(t, chkExposed.Detail, "server.toml")
	assert.Contains(t, chkExposed.Detail, "tsubasa-tun")
	assert.Contains(t, logBuf.String(), `"config_write_blocked":false`)
	assert.Contains(t, logBuf.String(), `"binary_write_blocked":false`)

	// 5. Docker deployment mode reports observation readiness and container boundary guidance.
	cfg, cerr := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, cerr)
	cfg.DeployMode = config.DeployModeDocker
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	logBuf.Reset()
	docDocker := a.Doctor(context.Background())
	chkDocker, ok := findCheck(docDocker, "mesh_remote_boundary")
	require.True(t, ok)
	assert.True(t, chkDocker.OK)
	assert.Contains(t, chkDocker.Detail, "control.sock active")
	assert.Contains(t, chkDocker.Detail, "read_only")
	assert.Contains(t, logBuf.String(), `"event":"doctor_mesh_remote_boundary_checked"`)
	assert.Contains(t, logBuf.String(), `"deploy_mode":"docker"`)

	// 5b. Docker mode also rejects world-accessible control.sock permissions.
	require.NoError(t, os.Chmod(sockPath, 0o666))
	docDockerBadPerm := a.Doctor(context.Background())
	chkDockerBad, ok := findCheck(docDockerBadPerm, "mesh_remote_boundary")
	require.True(t, ok)
	assert.False(t, chkDockerBad.OK)
	assert.Contains(t, chkDockerBad.Detail, "world access must be disabled")
	require.NoError(t, os.Chmod(sockPath, 0o600))
}

func TestAppMeshNameDerivationAndValidation(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	root := t.TempDir()
	cfgDir := filepath.Join(root, "etc")
	stateDir := filepath.Join(root, "var")
	meshDir := filepath.Join(stateDir, "mesh")
	tsBin := filepath.Join(root, "tsubasa-tun")

	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	runner := &meshCaptureRunner{
		res: system.CommandResult{Stdout: "tsubasa-owner:MOCK_KEY\n"},
	}
	a := app.New(config.Paths{ConfigDir: cfgDir, StateDir: stateDir}, logger)
	a.Runner = runner
	a.Hostname = func() (string, error) { return "VPS_01.example.com", nil }

	// 1. mesh new omitting NAME derives normalized hostname and writes notice to stderr (not stdout).
	var stdout, stderr bytes.Buffer
	err := a.Mesh(context.Background(), app.MeshOptions{
		Subcommand: "new",
		MeshDir:    meshDir,
		TsubasaBin: tsBin,
		Args:       []string{"-can", "own"},
	}, &stdout, &stderr)
	require.NoError(t, err)
	assert.Equal(t, []string{"mesh", "new", meshDir, "vps-01", "-can", "own"}, runner.gotArgs)
	assert.Equal(t, "tsubasa-owner:MOCK_KEY\n", stdout.String())
	assert.Contains(t, stderr.String(), "Using derived mesh node name: vps-01")
	assert.Contains(t, logBuf.String(), `"event":"mesh_node_name_derived"`)

	// 2. Non-ASCII hostname falls back to "machine".
	a.Hostname = func() (string, error) { return "北京主机", nil }
	stdout.Reset()
	stderr.Reset()
	err = a.Mesh(context.Background(), app.MeshOptions{
		Subcommand: "new",
		MeshDir:    meshDir,
		TsubasaBin: tsBin,
	}, &stdout, &stderr)
	require.NoError(t, err)
	assert.Equal(t, []string{"mesh", "new", meshDir, "machine"}, runner.gotArgs)
	assert.Contains(t, stderr.String(), "Using derived mesh node name: machine")

	// 3. Explicit invalid names fail closed before invoking tsubasa-tun and include suggestion.
	invalidCalls := []struct {
		name       string
		sub        string
		args       []string
		suggestion string
	}{
		{name: "mesh new uppercase FQDN", sub: "new", args: []string{"VPS_01.example.com"}, suggestion: `"vps-01"`},
		{name: "mesh join -name invalid", sub: "join", args: []string{"tsubasa-join:SECRET_INVITE", "-name", "Tokyo_01"}, suggestion: `"tokyo-01"`},
		{name: "mesh join --name= invalid", sub: "join", args: []string{"tsubasa-join:SECRET_INVITE", "--name=张三's Node"}, suggestion: `"s-node"`},
		{name: "mesh change -name invalid", sub: "change", args: []string{"tokyo", "-name", "Bad_Name"}, suggestion: `"bad-name"`},
	}
	for _, tc := range invalidCalls {
		t.Run(tc.name, func(t *testing.T) {
			runner.gotArgs = nil
			err := a.Mesh(context.Background(), app.MeshOptions{
				Subcommand: tc.sub,
				MeshDir:    meshDir,
				TsubasaBin: tsBin,
				Args:       tc.args,
			}, &stdout, &stderr)
			require.Error(t, err)
			assert.Nil(t, runner.gotArgs, "tsubasa-tun must not be invoked on invalid explicit node name")
			assert.Contains(t, err.Error(), "suggestion: "+tc.suggestion)
			assert.NotContains(t, err.Error(), "SECRET_INVITE")
		})
	}
}

func TestAppMeshRelayPeersAddLinkAndDoctor(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")

	runner := &fakeRunner{ufwActive: true}
	a, tsBin := newTestApp(t, runner)
	var logBuf bytes.Buffer
	a.Logger = slog.New(slog.NewJSONHandler(&logBuf, nil))

	// 1. Without MeshDir configured, adding a --to relay peer fails closed.
	_, err := a.Install(context.Background(), app.InstallOptions{
		NodeName:   "Entry-NoMesh",
		DeployMode: config.DeployModeDocker,
		PublicHost: "203.0.113.10",
		UDPPort:    443,
		TCPPort:    0,
		TsubasaBin: tsBin,
	})
	require.NoError(t, err)

	_, _, err = a.PeersAdd(context.Background(), peers.AddOptions{Name: "to-rome", To: "rome"}, true)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "--mesh-dir")

	// 2. With MeshDir configured, PeersAdd accepts --to without allocating TUN IP or building local URI.
	meshDir := filepath.Join(a.Paths.StateDir, "mesh")
	_, err = a.Install(context.Background(), app.InstallOptions{
		NodeName:              "Entry-Mesh",
		DeployMode:            config.DeployModeDocker,
		PublicHost:            "203.0.113.10",
		UDPPort:               443,
		TCPPort:               0,
		TsubasaBin:            tsBin,
		MeshDir:               meshDir,
		MeshDirSet:            true,
		PreserveExistingPeers: true,
	})
	require.NoError(t, err)

	relayPeer, sh, err := a.PeersAdd(context.Background(), peers.AddOptions{Name: "to-rome", To: "rome"}, true)
	require.NoError(t, err)
	assert.Equal(t, "rome", relayPeer.To)
	assert.Empty(t, relayPeer.IPs)
	assert.Empty(t, sh.URI)

	// 3. LinkWithOptions(all=true) skips mesh relay peers while explicit name returns actionable error.
	logBuf.Reset()
	allLinks, err := a.LinkWithOptions("", true, link.BuildOptions{})
	require.NoError(t, err)
	require.Len(t, allLinks, 1)
	assert.Equal(t, config.DefaultPeerName, allLinks[0].PeerName)
	assert.Contains(t, logBuf.String(), `"event":"share_link_skipped_mesh_relay"`)

	_, err = a.LinkWithOptions("to-rome", false, link.BuildOptions{})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "--via-server")

	// 4. Doctor reports mesh_relay_peers healthy when MeshDir is configured, and unhealthy if removed.
	findCheck := func(doc app.DoctorReport, name string) (app.DoctorCheck, bool) {
		for _, c := range doc.Checks {
			if c.Name == name {
				return c, true
			}
		}
		return app.DoctorCheck{}, false
	}
	docOK := a.Doctor(context.Background())
	chkOK, ok := findCheck(docOK, "mesh_relay_peers")
	require.True(t, ok)
	assert.True(t, chkOK.OK)
	assert.Contains(t, chkOK.Detail, "to-rome->rome")

	cfg, err := config.Load(a.Paths.NodeJSONPath())
	require.NoError(t, err)
	cfg.MeshDir = ""
	require.NoError(t, config.Save(a.Paths.NodeJSONPath(), cfg))

	docBad := a.Doctor(context.Background())
	chkBad, ok := findCheck(docBad, "mesh_relay_peers")
	require.True(t, ok)
	assert.False(t, chkBad.OK)
	assert.Contains(t, chkBad.Detail, "mesh_dir is not enabled")
}
