package group

import (
	"context"
	"crypto/x509"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type stubCertStore struct {
	pool *x509.CertPool
}

func (s *stubCertStore) Name() string                                   { return "stub-cert-store" }
func (s *stubCertStore) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (s *stubCertStore) Close() error                                   { return nil }
func (s *stubCertStore) Pool() *x509.CertPool                           { return s.pool }
func (s *stubCertStore) ExclusiveAnchors() bool                         { return false }

type delayedDialer struct {
	dialDelay time.Duration
	dialCount atomic.Int32
}

func (d *delayedDialer) DialContext(ctx context.Context, network string, dst M.Socksaddr) (net.Conn, error) {
	d.dialCount.Add(1)
	if d.dialDelay > 0 {
		select {
		case <-time.After(d.dialDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	var dialer net.Dialer
	return dialer.DialContext(ctx, network, dst.String())
}

func (d *delayedDialer) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

func TestUnifiedURLTestStripsDialAndTLSHandshake(t *testing.T) {
	t.Run("HTTP keep-alive strips slow dial latency and returns second-probe RTT", func(t *testing.T) {
		var hits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			assert.Equal(t, http.MethodHead, r.Method)
			hits.Add(1)
			w.WriteHeader(http.StatusNoContent)
		}))
		defer srv.Close()

		dialer := &delayedDialer{dialDelay: 180 * time.Millisecond}
		delay, err := UnifiedURLTest(t.Context(), srv.URL, dialer)
		require.NoError(t, err)
		assert.Equal(t, int32(1), dialer.dialCount.Load(), "must reuse single TCP connection")
		assert.Equal(t, int32(2), hits.Load(), "must execute warmup + measurement HEAD requests")
		assert.GreaterOrEqual(t, delay, uint16(1))
		assert.Less(t, delay, uint16(120), "measured delay must exclude 180ms dial handshake")
	})

	t.Run("HTTPS custom URL strips dial and TLS handshake via reused connection", func(t *testing.T) {
		var hits atomic.Int32
		srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			assert.Equal(t, http.MethodHead, r.Method)
			hits.Add(1)
			w.WriteHeader(http.StatusNoContent)
		}))
		defer srv.Close()

		pool := x509.NewCertPool()
		pool.AddCert(srv.Certificate())
		ctx := service.ContextWith[adapter.CertificateStore](service.ContextWithDefaultRegistry(t.Context()), &stubCertStore{pool: pool})

		dialer := &delayedDialer{dialDelay: 180 * time.Millisecond}
		delay, err := UnifiedURLTest(ctx, srv.URL, dialer)
		require.NoError(t, err)
		assert.Equal(t, int32(1), dialer.dialCount.Load(), "must reuse single TLS connection")
		assert.Equal(t, int32(2), hits.Load())
		assert.GreaterOrEqual(t, delay, uint16(1))
		assert.Less(t, delay, uint16(120), "measured delay must exclude dial and TLS handshake")
	})

	t.Run("Connection: close server falls back safely to first probe latency", func(t *testing.T) {
		var hits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			hits.Add(1)
			w.Header().Set("Connection", "close")
			w.WriteHeader(http.StatusNoContent)
		}))
		defer srv.Close()

		dialer := &delayedDialer{dialDelay: 60 * time.Millisecond}
		delay, err := UnifiedURLTest(t.Context(), srv.URL, dialer)
		require.NoError(t, err)
		assert.Equal(t, int32(1), dialer.dialCount.Load())
		assert.Equal(t, int32(1), hits.Load(), "must not retry when server signals Connection: close")
		assert.GreaterOrEqual(t, delay, uint16(50))
	})
}
