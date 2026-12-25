package supervisor_test

import (
	"bytes"
	"context"
	"crypto/tls"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/peers"
	"github.com/shiyang1026/TsubasaX/server/internal/node/supervisor"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

func TestSupervisorFailsWhenNodeConfigMissing(t *testing.T) {
	dir := t.TempDir()
	err := supervisor.Run(context.Background(), supervisor.Options{
		Paths: config.Paths{
			ConfigDir: filepath.Join(dir, "etc"),
			StateDir:  filepath.Join(dir, "var"),
		},
		SkipIPForwardCheck: true,
		SkipNFTables:       true,
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "load node config")
}

func TestSupervisorRunsChildProcessAndStopsOnContextCancel(t *testing.T) {
	dir := t.TempDir()
	paths := config.Paths{
		ConfigDir: filepath.Join(dir, "etc"),
		StateDir:  filepath.Join(dir, "var"),
	}
	require.NoError(t, os.MkdirAll(paths.ConfigDir, 0o755))

	selfExe, err := os.Executable()
	require.NoError(t, err)

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeDocker
	cfg.PublicHost = "203.0.113.10"
	cfg.TsubasaBin = selfExe
	require.NoError(t, config.Save(paths.NodeJSONPath(), cfg))
	require.NoError(t, os.WriteFile(paths.ServerTOMLPath(), []byte("mode = \"server\"\n"), 0o600))

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	var stdout, stderr bytes.Buffer
	err = supervisor.Run(ctx, supervisor.Options{
		Paths:              paths,
		ChildStdout:        &stdout,
		ChildStderr:        &stderr,
		SkipIPForwardCheck: true,
		SkipNFTables:       true,
		SkipFallback:       true,
	})
	require.Error(t, err)
	assert.Contains(t, err.Error(), "exited unexpectedly")
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestSupervisorTLSALPN01PauseAndResumeDoesNotExitPrematurely(t *testing.T) {
	dir := t.TempDir()
	helperSrc := filepath.Join(dir, "sleeper.go")
	helperBin := filepath.Join(dir, "fake-tsubasa")
	if runtime.GOOS == "windows" {
		helperBin += ".exe"
	}
	src := `package main
import (
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"
)
func main() {
	fmt.Println("started")
	ch := make(chan os.Signal, 1)
	signal.Notify(ch, os.Interrupt, syscall.SIGTERM)
	select {
	case <-ch:
	case <-time.After(15 * time.Second):
	}
}
`
	require.NoError(t, os.WriteFile(helperSrc, []byte(src), 0o600))
	buildCmd := exec.Command("go", "build", "-o", helperBin, helperSrc)
	out, err := buildCmd.CombinedOutput()
	require.NoError(t, err, "build helper sleeper: %s", string(out))

	paths := config.Paths{
		ConfigDir: filepath.Join(dir, "etc"),
		StateDir:  filepath.Join(dir, "var"),
	}
	require.NoError(t, os.MkdirAll(paths.ConfigDir, 0o755))

	cfg := config.DefaultNodeConfig()
	cfg.DeployMode = config.DeployModeDocker
	cfg.PublicHost = "edge.example.com"
	cfg.Domain = "edge.example.com"
	cfg.TLSMode = config.TLSModeACME
	cfg.ACMEChallenge = config.ACMEChallengeTLSALPN01
	cfg.TCPPort = 443
	cfg.TsubasaBin = helperBin
	require.NoError(t, config.Save(paths.NodeJSONPath(), cfg))
	require.NoError(t, os.WriteFile(paths.ServerTOMLPath(), []byte("mode = \"server\"\n"), 0o600))

	certPEM, keyPEM, certInfo1, err := tlsutil.GenerateSelfSigned("edge.example.com", "127.0.0.1", 24*time.Hour)
	require.NoError(t, err)
	_, err = tlsutil.WriteCertPairAtomic(paths.CertPath(), paths.KeyPath(), certPEM, keyPEM)
	require.NoError(t, err)
	certPEM2, keyPEM2, certInfo2, err := tlsutil.GenerateSelfSigned("edge.example.com", "127.0.0.1", 48*time.Hour)
	require.NoError(t, err)
	require.NotEqual(t, certInfo1.SHA256Pin, certInfo2.SHA256Pin)
	store := &peers.Store{
		Path:          paths.PeersTOMLPath(),
		LockPath:      paths.PeersLockPath(),
		ServerTunCIDR: cfg.TunCIDR,
	}
	_, err = store.Add(peers.AddOptions{Name: "default", Password: "supervisor-test-password"})
	require.NoError(t, err)

	fbLn, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	fbAddr := fbLn.Addr().String()
	require.NoError(t, fbLn.Close())

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	var renewCalls atomic.Int32
	var stdout, stderr syncBuffer
	doneCh := make(chan error, 1)
	go func() {
		doneCh <- supervisor.Run(ctx, supervisor.Options{
			Paths:              paths,
			ChildStdout:        &stdout,
			ChildStderr:        &stderr,
			RenewCheckInterval: 80 * time.Millisecond,
			SkipIPForwardCheck: true,
			SkipNFTables:       true,
			FallbackListenAddr: fbAddr,
			RenewHook: func(_ context.Context, _ config.NodeConfig, p config.Paths) (bool, tlsutil.CertInfo, error) {
				if renewCalls.Add(1) == 1 {
					info, werr := tlsutil.WriteCertPairAtomic(p.CertPath(), p.KeyPath(), certPEM2, keyPEM2)
					if werr != nil {
						return false, tlsutil.CertInfo{}, werr
					}
					return true, info, nil
				}
				return false, tlsutil.CertInfo{}, nil
			},
		})
	}()

	// With in-process AnyTLS fallback, tls-alpn-01 pauses only the fallback listener
	// while the UDP tsubasa-tun child stays online uninterrupted (started exactly once),
	// and resuming reloads the newly renewed certificate immediately.
	require.Eventually(t, func() bool {
		if renewCalls.Load() < 1 || strings.Count(stdout.String(), "started") != 1 {
			return false
		}
		reloaded, rerr := config.Load(paths.NodeJSONPath())
		if rerr != nil || reloaded.TLSPin != certInfo2.SHA256Pin {
			return false
		}
		conn, derr := tls.DialWithDialer(&net.Dialer{Timeout: 500 * time.Millisecond}, "tcp", fbAddr, &tls.Config{
			ServerName:         "edge.example.com",
			InsecureSkipVerify: true,
		})
		if derr != nil {
			return false
		}
		defer conn.Close()
		pin, perr := tlsutil.CertSPKISHA256Pin(conn.ConnectionState().PeerCertificates[0])
		return perr == nil && pin == certInfo2.SHA256Pin
	}, 6*time.Second, 50*time.Millisecond)

	cancel()
	require.NoError(t, <-doneCh)

	assert.Equal(t, 1, strings.Count(stdout.String(), "started"))
	reloaded, err := config.Load(paths.NodeJSONPath())
	require.NoError(t, err)
	assert.Equal(t, certInfo2.SHA256Pin, reloaded.TLSPin)
}
