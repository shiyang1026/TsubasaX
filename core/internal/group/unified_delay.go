package group

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"strings"
	"time"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/common/ntp"
)

const (
	DefaultUnifiedURLTest    = "http://www.gstatic.com/generate_204"
	unifiedURLTestBodyDrain  = 4 << 10
	unifiedURLTestMinDelayMS = 1
)

// UnifiedURLTest measures pure single-RTT HTTP latency across detour by warming up the
// tunnel/TCP/TLS connection on a first HEAD request and timing a second HEAD request
// over the same keep-alive connection. If the server closes the connection or the second
// probe fails after the first succeeded, it falls back safely to the first probe latency.
func UnifiedURLTest(ctx context.Context, link string, detour N.Dialer) (uint16, error) {
	if detour == nil {
		return 0, errors.New("unified urltest: detour dialer is nil")
	}
	targetURL := strings.TrimSpace(link)
	if targetURL == "" {
		targetURL = DefaultUnifiedURLTest
	}
	parsed, err := url.Parse(targetURL)
	if err != nil {
		return 0, fmt.Errorf("unified urltest: invalid url %q: %w", targetURL, err)
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return 0, fmt.Errorf("unified urltest: unsupported scheme %q", parsed.Scheme)
	}
	if parsed.Hostname() == "" {
		return 0, fmt.Errorf("unified urltest: missing host in %q", targetURL)
	}

	transport := &http.Transport{
		DialContext: func(dialCtx context.Context, _, addr string) (net.Conn, error) {
			return detour.DialContext(dialCtx, N.NetworkTCP, M.ParseSocksaddr(addr))
		},
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			Time:       ntp.TimeFuncFromContext(ctx),
			RootCAs:    adapter.RootPoolFromContext(ctx),
		},
		DisableKeepAlives:   false,
		MaxIdleConns:        1,
		MaxIdleConnsPerHost: 1,
	}
	defer transport.CloseIdleConnections()

	client := http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
		Timeout: C.TCPTimeout,
	}

	req1, err := http.NewRequestWithContext(ctx, http.MethodHead, targetURL, nil)
	if err != nil {
		return 0, err
	}
	firstStart := time.Now()
	resp1, err := client.Do(req1)
	if err != nil {
		return 0, err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp1.Body, unifiedURLTestBodyDrain))
	_ = resp1.Body.Close()
	firstElapsed := time.Since(firstStart)

	if resp1.Close || ctx.Err() != nil {
		return durationToDelayMS(firstElapsed), nil
	}

	var reused bool
	trace := &httptrace.ClientTrace{
		GotConn: func(info httptrace.GotConnInfo) {
			reused = info.Reused
		},
	}
	req2, err := http.NewRequestWithContext(httptrace.WithClientTrace(ctx, trace), http.MethodHead, targetURL, nil)
	if err != nil {
		return durationToDelayMS(firstElapsed), nil
	}
	secondStart := time.Now()
	resp2, err := client.Do(req2)
	if err != nil {
		return durationToDelayMS(firstElapsed), nil
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp2.Body, unifiedURLTestBodyDrain))
	_ = resp2.Body.Close()
	secondElapsed := time.Since(secondStart)

	if reused {
		return durationToDelayMS(secondElapsed), nil
	}
	return durationToDelayMS(min(firstElapsed, secondElapsed)), nil
}

func durationToDelayMS(d time.Duration) uint16 {
	ms := d / time.Millisecond
	if ms < unifiedURLTestMinDelayMS {
		return unifiedURLTestMinDelayMS
	}
	if ms > math.MaxUint16 {
		return math.MaxUint16
	}
	return uint16(ms)
}
