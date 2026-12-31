package tsubasa

import (
	"context"
	"errors"
	"fmt"
	"net"
	"syscall"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

func TestClassifyOriginatorDialError(t *testing.T) {
	liveSess := &activeSession{ctx: t.Context()}

	deadCtx, deadCancel := context.WithCancel(context.Background())
	deadCancel()
	deadSess := &activeSession{ctx: deadCtx}

	canceledCallerCtx, cancelCaller := context.WithCancel(context.Background())
	cancelCaller()

	cases := []struct {
		name          string
		callerCtx     context.Context
		sess          *activeSession
		err           error
		wantTargetErr bool
		wantUnwrapIs  error
	}{
		{
			name:          "remote connection refused over live session is target error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           &net.OpError{Op: "connect", Net: "tcp", Err: syscall.ECONNREFUSED},
			wantTargetErr: true,
			wantUnwrapIs:  syscall.ECONNREFUSED,
		},
		{
			name:          "remote host unreachable over live session is target error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           &net.OpError{Op: "connect", Net: "tcp", Err: syscall.EHOSTUNREACH},
			wantTargetErr: true,
			wantUnwrapIs:  syscall.EHOSTUNREACH,
		},
		{
			name:          "non-timeout DNS not found error over live session is target error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           fmt.Errorf("resolve example.invalid through tunnel: %w", &net.DNSError{Err: "no such host", Name: "example.invalid", IsNotFound: true}),
			wantTargetErr: true,
		},
		{
			name:          "empty destination sentinel is target error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           errEmptyDestination,
			wantTargetErr: true,
			wantUnwrapIs:  errEmptyDestination,
		},
		{
			name:          "no A record sentinel is target error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           fmt.Errorf("resolve a.test: %w", errNoTunnelARecord),
			wantTargetErr: true,
			wantUnwrapIs:  errNoTunnelARecord,
		},
		{
			name:          "DNS timeout is tunnel candidate error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           &net.DNSError{Err: "i/o timeout", Name: "slow.example", IsTimeout: true},
			wantTargetErr: false,
		},
		{
			name:          "TCP ETIMEDOUT is tunnel candidate error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           &net.OpError{Op: "connect", Net: "tcp", Err: syscall.ETIMEDOUT},
			wantTargetErr: false,
		},
		{
			name:          "net.ErrClosed is tunnel error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           net.ErrClosed,
			wantTargetErr: false,
		},
		{
			name:          "connection refused when session context is dead is tunnel error",
			callerCtx:     context.Background(),
			sess:          deadSess,
			err:           &net.OpError{Op: "connect", Net: "tcp", Err: syscall.ECONNREFUSED},
			wantTargetErr: false,
		},
		{
			name:          "connection refused when caller context canceled is not wrapped",
			callerCtx:     canceledCallerCtx,
			sess:          liveSess,
			err:           &net.OpError{Op: "connect", Net: "tcp", Err: syscall.ECONNREFUSED},
			wantTargetErr: false,
		},
		{
			name:          "generic transport error is tunnel error",
			callerCtx:     context.Background(),
			sess:          liveSess,
			err:           errors.New("udp transport failed"),
			wantTargetErr: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := classifyOriginatorDialError(tc.callerCtx, tc.sess, tc.err)
			require.Error(t, got)
			assert.Equal(t, tc.wantTargetErr, tsubasaxgroup.IsTargetDialError(got))
			if tc.wantUnwrapIs != nil {
				assert.ErrorIs(t, got, tc.wantUnwrapIs)
			}
		})
	}
}
