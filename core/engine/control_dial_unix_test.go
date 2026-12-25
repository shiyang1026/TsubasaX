//go:build !windows

package engine_test

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func localControlEndpoint(t *testing.T) (listenAddr string, dial func(ctx context.Context, network, addr string) (net.Conn, error), verifyPerms func(t *testing.T)) {
	t.Helper()
	sockPath := filepath.Join(t.TempDir(), "tsubasax-control.sock")
	listenAddr = "unix://" + sockPath
	dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
		var d net.Dialer
		d.Timeout = 3 * time.Second
		return d.DialContext(ctx, "unix", sockPath)
	}
	verifyPerms = func(t *testing.T) {
		t.Helper()
		info, err := os.Stat(sockPath)
		require.NoError(t, err)
		assert.Equal(t, os.FileMode(0o600), info.Mode().Perm(), "unix socket must be 0600")
	}
	return listenAddr, dial, verifyPerms
}
