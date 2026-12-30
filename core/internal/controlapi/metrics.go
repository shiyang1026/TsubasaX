package controlapi

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"runtime"
	"runtime/metrics"
	"strings"

	"github.com/sagernet/sing-box/common/trafficcontrol"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing/service"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	MetricsRoutePath      = "/metrics"
	prometheusContentType = "text/plain; version=0.0.4; charset=utf-8"
)

type MetricsProvider func(w io.Writer, deps RouteDeps)

type metricsProvidersContextKey struct{}

func WithMetricsProviders(ctx context.Context, providers []MetricsProvider) context.Context {
	if len(providers) == 0 {
		return ctx
	}
	copied := append([]MetricsProvider(nil), providers...)
	return context.WithValue(ctx, metricsProvidersContextKey{}, copied)
}

func MetricsProvidersFromContext(ctx context.Context) []MetricsProvider {
	if ctx == nil {
		return nil
	}
	providers, _ := ctx.Value(metricsProvidersContextKey{}).([]MetricsProvider)
	return providers
}

var prometheusLabelReplacer = strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)

func EscapePrometheusLabel(raw string) string {
	return prometheusLabelReplacer.Replace(raw)
}

func readHeapAllocBytes() uint64 {
	// Read live heap objects via runtime/metrics to avoid stop-the-world runtime.ReadMemStats.
	samples := [1]metrics.Sample{{Name: "/memory/classes/heap/objects:bytes"}}
	metrics.Read(samples[:])
	if samples[0].Value.Kind() == metrics.KindUint64 {
		return samples[0].Value.Uint64()
	}
	return 0
}

// CountActiveConnections counts tracked connections while excluding internal DNS flows,
// matching ConnectionsSnapshot and Clash API /connections semantics.
func CountActiveConnections(tm *trafficcontrol.Manager) int {
	if tm == nil {
		return 0
	}
	count := 0
	for _, meta := range tm.Connections() {
		if meta == nil || meta.OutboundType == C.TypeDNS {
			continue
		}
		count++
	}
	return count
}

func MetricsHandler(ctx context.Context, deps RouteDeps, providers []MetricsProvider) http.Handler {
	logger := slog.Default().With(logging.KeyComponent, "controlapi/metrics")
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			writeControlJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}

		var buf bytes.Buffer
		heapAlloc := readHeapAllocBytes()

		var (
			activeConns int
			upTotal     int64
			downTotal   int64
		)
		if ctx != nil {
			if tm := service.PtrFromContext[trafficcontrol.Manager](ctx); tm != nil {
				activeConns = CountActiveConnections(tm)
				upTotal, downTotal = tm.Total()
			}
		}
		committed, prewarmFailed, forced := tsubasaxgroup.SelectorSwitchMetrics()

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_core_up Whether the TsubasaX core instance is up.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_core_up gauge")
		_, _ = fmt.Fprintln(&buf, "tsubasax_core_up 1")

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_active_connections Current number of tracked active connections.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_active_connections gauge")
		_, _ = fmt.Fprintf(&buf, "tsubasax_active_connections %d\n", activeConns)

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_traffic_bytes_total Total traffic bytes processed by the core.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_traffic_bytes_total counter")
		_, _ = fmt.Fprintf(&buf, "tsubasax_traffic_bytes_total{direction=\"up\"} %d\n", upTotal)
		_, _ = fmt.Fprintf(&buf, "tsubasax_traffic_bytes_total{direction=\"down\"} %d\n", downTotal)

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_go_mem_alloc_bytes Number of bytes allocated and still in use.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_go_mem_alloc_bytes gauge")
		_, _ = fmt.Fprintf(&buf, "tsubasax_go_mem_alloc_bytes %d\n", heapAlloc)

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_go_goroutines Current number of goroutines.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_go_goroutines gauge")
		_, _ = fmt.Fprintf(&buf, "tsubasax_go_goroutines %d\n", runtime.NumGoroutine())

		_, _ = fmt.Fprintln(&buf, "# HELP tsubasax_selector_switches_total Total selector outbound switch operations by outcome.")
		_, _ = fmt.Fprintln(&buf, "# TYPE tsubasax_selector_switches_total counter")
		_, _ = fmt.Fprintf(&buf, "tsubasax_selector_switches_total{outcome=\"committed\"} %d\n", committed)
		_, _ = fmt.Fprintf(&buf, "tsubasax_selector_switches_total{outcome=\"prewarm_failed\"} %d\n", prewarmFailed)
		_, _ = fmt.Fprintf(&buf, "tsubasax_selector_switches_total{outcome=\"forced\"} %d\n", forced)

		activeProviders := 0
		for _, provider := range providers {
			if provider == nil {
				continue
			}
			activeProviders++
			provider(&buf, deps)
		}

		w.Header().Set("Content-Type", prometheusContentType)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(buf.Bytes())

		logger.Debug("served prometheus metrics",
			logging.KeyEvent, "prometheus_metrics_served",
			"bytes", buf.Len(),
			"providers", activeProviders,
		)
	})
}
