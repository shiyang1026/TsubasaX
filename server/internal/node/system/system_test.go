package system_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

func TestTransactionRollsBackInReverseOrder(t *testing.T) {
	tx := system.NewTransaction(nil)
	var order []string
	tx.AddRollback("step-1", func() error {
		order = append(order, "step-1")
		return nil
	})
	tx.AddRollback("step-2", func() error {
		order = append(order, "step-2")
		return errors.New("step-2 failed")
	})
	tx.AddRollback("step-3", func() error {
		order = append(order, "step-3")
		return nil
	})

	err := tx.Rollback()
	require.Error(t, err)
	assert.Equal(t, []string{"step-3", "step-2", "step-1"}, order)

	// Subsequent rollback is a no-op.
	require.NoError(t, tx.Rollback())
}

func TestDownloadAndVerifyChecksumAndRollbackBackup(t *testing.T) {
	payload := []byte("precompiled-binary-v2")
	sum := sha256.Sum256(payload)
	sumHex := hex.EncodeToString(sum[:])

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/bin":
			_, _ = w.Write(payload)
		case "/sums":
			_, _ = w.Write([]byte(sumHex + "  tsubasax-node-v2-linux-amd64\n"))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	rawSums, err := system.FetchBytes(context.Background(), srv.Client(), srv.URL+"/sums", system.MaxChecksumBytes)
	require.NoError(t, err)
	parsed, err := system.ParseChecksums(rawSums)
	require.NoError(t, err)
	assert.Equal(t, sumHex, parsed["tsubasax-node-v2-linux-amd64"])

	dir := t.TempDir()
	staged := filepath.Join(dir, "staged-bin")
	require.NoError(t, system.DownloadAndVerify(context.Background(), srv.Client(), srv.URL+"/bin", sumHex, staged, 0o755))

	// Wrong checksum must fail without writing destination.
	badDest := filepath.Join(dir, "bad-bin")
	err = system.DownloadAndVerify(context.Background(), srv.Client(), srv.URL+"/bin", hex.EncodeToString(make([]byte, 32)), badDest, 0o755)
	require.Error(t, err)
	_, statErr := os.Stat(badDest)
	assert.True(t, errors.Is(statErr, os.ErrNotExist))

	// Non-loopback plain HTTP URL must be rejected.
	_, err = system.FetchBytes(context.Background(), srv.Client(), "http://example.com/SHA256SUMS", system.MaxChecksumBytes)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "insecure plain http")

	// Replace with backup and verify rollback restores v1, then cleanup removes .bak.
	target := filepath.Join(dir, "tsubasax-node")
	require.NoError(t, os.WriteFile(target, []byte("old-v1"), 0o755))

	rollback, cleanup, err := system.ReplaceBinaryWithBackup(staged, target, 0o755)
	require.NoError(t, err)
	gotV2, err := os.ReadFile(target)
	require.NoError(t, err)
	assert.Equal(t, payload, gotV2)

	require.NoError(t, rollback())
	gotV1, err := os.ReadFile(target)
	require.NoError(t, err)
	assert.Equal(t, []byte("old-v1"), gotV1)

	_, cleanup2, err := system.ReplaceBinaryWithBackup(staged, target, 0o755)
	require.NoError(t, err)
	cleanup()
	cleanup2()
	_, bakErr := os.Stat(target + ".bak")
	assert.True(t, errors.Is(bakErr, os.ErrNotExist))
}

func TestRenderSystemdUnitsIncludeHardeningDirectives(t *testing.T) {
	mainUnit := system.RenderMainService(system.MainUnitOptions{
		TsubasaBin:     "/usr/local/bin/tsubasa-tun",
		ServerTOMLPath: "/etc/tsubasax-node/server.toml",
		GoGC:           100,
		GoMemLimit:     "2048MiB",
	})
	assert.Contains(t, mainUnit, `Environment="GOGC=100"`)
	assert.Contains(t, mainUnit, `Environment="GOMEMLIMIT=2048MiB"`)
	assert.Contains(t, mainUnit, "ExecReload=/bin/kill -HUP $MAINPID")
	assert.Contains(t, mainUnit, "RuntimeDirectory=tsubasax-node")
	assert.Contains(t, mainUnit, "RuntimeDirectoryMode=0750")
	assert.Contains(t, mainUnit, "ProtectSystem=strict")
	assert.Contains(t, mainUnit, "ProtectKernelTunables=yes")
	assert.Contains(t, mainUnit, "DeviceAllow=/dev/net/tun rw")
	assert.Contains(t, mainUnit, "AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE")
	assert.Contains(t, mainUnit, "CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_CHOWN")
	assert.NotContains(t, mainUnit, "AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_CHOWN")
	assert.NotContains(t, mainUnit, "CAP_NET_RAW")
	assert.NotContains(t, mainUnit, "ReadWritePaths=")

	meshUnit := system.RenderMainService(system.MainUnitOptions{
		TsubasaBin:     "/usr/local/bin/tsubasa-tun",
		ServerTOMLPath: "/etc/tsubasax-node/server.toml",
		MeshDir:        "/var/lib/tsubasax-node/mesh",
	})
	assert.Contains(t, meshUnit, "ProtectSystem=strict")
	assert.Contains(t, meshUnit, "ReadWritePaths=/var/lib/tsubasax-node/mesh")

	fakeTCPUnit := system.RenderMainService(system.MainUnitOptions{
		TsubasaBin:     "/usr/local/bin/tsubasa-tun",
		ServerTOMLPath: "/etc/tsubasax-node/server.toml",
		EnableFakeTCP:  true,
	})
	assert.Contains(t, fakeTCPUnit, "AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW")
	assert.Contains(t, fakeTCPUnit, "CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_CHOWN")

	nftUnit := system.RenderNFTService("/usr/sbin/nft", "/etc/tsubasax-node/nftables.nft", "tsubasax_node")
	assert.Contains(t, nftUnit, "Type=oneshot")
	assert.Contains(t, nftUnit, "RemainAfterExit=yes")
	assert.Contains(t, nftUnit, "ExecStop=-/usr/sbin/nft delete table inet tsubasax_node")

	timer := system.RenderRenewTimer()
	assert.Contains(t, timer, "RandomizedDelaySec=1h")

	fbUnit := system.RenderFallbackService(system.FallbackUnitOptions{
		NodeBin:    "/usr/local/bin/tsubasax-node",
		ConfigDir:  "/etc/tsubasax-node",
		StateDir:   "/var/lib/tsubasax-node",
		GoGC:       75,
		GoMemLimit: "512MiB",
	})
	assert.Contains(t, fbUnit, "ExecStart=/usr/local/bin/tsubasax-node fallback --config-dir /etc/tsubasax-node --state-dir /var/lib/tsubasax-node --log-format json")
	assert.Contains(t, fbUnit, "ExecReload=/bin/kill -HUP $MAINPID")
	assert.Contains(t, fbUnit, "AmbientCapabilities=CAP_NET_BIND_SERVICE")
	assert.Contains(t, fbUnit, "PrivateDevices=yes")
	assert.Contains(t, fbUnit, "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX")
	assert.NotContains(t, fbUnit, "CAP_NET_ADMIN")
	assert.NotContains(t, mainUnit, "PrivateDevices=yes")
}
