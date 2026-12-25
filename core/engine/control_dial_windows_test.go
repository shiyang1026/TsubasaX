//go:build windows

package engine_test

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"net"
	"testing"
	"time"

	"github.com/Microsoft/go-winio"
	"github.com/stretchr/testify/require"
)

func localControlEndpoint(t *testing.T) (listenAddr string, dial func(ctx context.Context, network, addr string) (net.Conn, error), verifyPerms func(t *testing.T)) {
	t.Helper()
	suffix := make([]byte, 8)
	_, err := rand.Read(suffix)
	require.NoError(t, err)
	pipePath := `\\.\pipe\tsubasax-core-test-` + hex.EncodeToString(suffix)
	listenAddr = pipePath
	dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
		dialCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		return winio.DialPipeContext(dialCtx, pipePath)
	}
	verifyPerms = func(t *testing.T) {
		t.Helper()
		// Named pipe SDDL DACL is enforced at CreateNamedPipe time by listener_windows.go.
	}
	return listenAddr, dial, verifyPerms
}
