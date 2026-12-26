package health

import (
	"context"
	"crypto/subtle"
	"crypto/tls"
	"fmt"
	"log/slog"
	"maps"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sshops"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/tlsutil"
)

const (
	DefaultProbeInterval = 30 * time.Second
	DefaultProbeTimeout  = 10 * time.Second
)

type NodeProber interface {
	Probe(ctx context.Context, node model.Node) model.NodeHealth
}

type SSHNodeProber interface {
	ProbeNode(ctx context.Context, node model.Node) (sshops.ProbeResult, error)
}

type DefaultProber struct {
	SSH         SSHNodeProber
	Timeout     time.Duration
	Now         func() time.Time
	OnNodeUsage func(nodeID string, samples []model.NodeUserUsageSample)
}

func (p *DefaultProber) now() time.Time {
	if p.Now != nil {
		return p.Now().UTC()
	}
	return time.Now().UTC()
}

func (p *DefaultProber) Probe(ctx context.Context, node model.Node) model.NodeHealth {
	timeout := p.Timeout
	if timeout <= 0 {
		timeout = DefaultProbeTimeout
	}
	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	if node.SSH.Configured() && p.SSH != nil {
		return p.probeSSH(probeCtx, node)
	}
	if node.TCPPort > 0 && node.TLSMode != nodeconfig.TLSModeNone {
		return p.probeTLS(probeCtx, node)
	}
	return p.probeTCPOrUnprobed(probeCtx, node)
}

func (p *DefaultProber) probeSSH(ctx context.Context, node model.Node) model.NodeHealth {
	now := p.now()
	res, err := p.SSH.ProbeNode(ctx, node)
	h := model.NodeHealth{
		NodeID:        node.ID,
		NodeName:      node.Name,
		Region:        node.Region,
		Enabled:       node.Enabled,
		ProbeMode:     "ssh",
		LatencyMS:     res.Latency.Milliseconds(),
		CheckedAt:     now,
		LastSyncAt:    node.LastSyncedAt,
		LastSyncError: node.LastSyncError,
	}
	if err != nil {
		h.Status = model.HealthUnhealthy
		h.Error = err.Error()
		return h
	}
	if p.OnNodeUsage != nil && len(res.UserUsage) > 0 {
		samples := make([]model.NodeUserUsageSample, 0, len(res.UserUsage))
		for _, u := range res.UserUsage {
			samples = append(samples, model.NodeUserUsageSample{
				Name:            u.Name,
				BytesFromClient: u.BytesFromClient,
				BytesToClient:   u.BytesToClient,
				Since:           u.Since,
			})
		}
		p.OnNodeUsage(node.ID, samples)
	}

	h.Status = model.HealthHealthy
	if res.Status != nil {
		h.ServiceState = res.Status.ServiceState
		nftActive := res.Status.NFTTableActive
		h.NFTActive = &nftActive
		h.PeerCount = res.Status.PeerCount
		if res.Status.CertInfo != nil {
			days := res.Status.CertInfo.DaysRemaining
			h.CertDaysLeft = &days
			h.ObservedPin = res.Status.CertInfo.SHA256Pin
			if node.TLSPin != "" && subtle.ConstantTimeCompare([]byte(strings.ToLower(res.Status.CertInfo.SHA256Pin)), []byte(strings.ToLower(node.TLSPin))) != 1 {
				h.PinMismatch = true
				h.Status = model.HealthDegraded
			}
			if days <= 0 {
				h.Status = model.HealthUnhealthy
			} else if days < 14 && h.Status == model.HealthHealthy {
				h.Status = model.HealthDegraded
			}
		}
	}
	if res.Doctor != nil && !res.Doctor.Healthy {
		h.Status = model.HealthUnhealthy
		var failed []string
		for _, chk := range res.Doctor.Checks {
			if !chk.OK {
				failed = append(failed, chk.Name)
			}
		}
		if len(failed) > 0 {
			h.Error = "doctor failed: " + strings.Join(failed, ",")
		}
	}
	return h
}

func (p *DefaultProber) probeTLS(ctx context.Context, node model.Node) model.NodeHealth {
	now := p.now()
	start := time.Now()
	addr := net.JoinHostPort(node.PublicHost, strconv.Itoa(int(node.TCPPort)))
	h := model.NodeHealth{
		NodeID:        node.ID,
		NodeName:      node.Name,
		Region:        node.Region,
		Enabled:       node.Enabled,
		ProbeMode:     "tls",
		CheckedAt:     now,
		LastSyncAt:    node.LastSyncedAt,
		LastSyncError: node.LastSyncError,
	}

	sni := node.SNI
	if sni == "" && net.ParseIP(node.PublicHost) == nil {
		sni = node.PublicHost
	}
	if sni == "" {
		sni = nodeconfig.DefaultSelfSignedSNI
	}

	var tlsCfg *tls.Config
	if node.TLSMode == nodeconfig.TLSModeSelfSigned {
		// Self-signed nodes have no public CA chain; VerifyConnection validates
		// leaf certificate expiry and optional SHA-256 tls_pin instead.
		tlsCfg = &tls.Config{
			ServerName:         sni,
			MinVersion:         tls.VersionTLS12,
			InsecureSkipVerify: true, //nolint:gosec // Self-signed node certificate verified via SHA-256 pin below.
		}
	} else {
		tlsCfg = &tls.Config{
			ServerName: sni,
			MinVersion: tls.VersionTLS12,
		}
	}

	dialer := &tls.Dialer{
		NetDialer: &net.Dialer{},
		Config:    tlsCfg,
	}
	conn, err := dialer.DialContext(ctx, "tcp", addr)
	h.LatencyMS = time.Since(start).Milliseconds()
	if err != nil {
		h.Status = model.HealthUnhealthy
		h.Error = err.Error()
		return h
	}
	defer func() { _ = conn.Close() }()

	h.Status = model.HealthHealthy
	if tlsConn, ok := conn.(*tls.Conn); ok {
		state := tlsConn.ConnectionState()
		if len(state.PeerCertificates) > 0 {
			leaf := state.PeerCertificates[0]
			pin, pinErr := tlsutil.CertSPKISHA256Pin(leaf)
			if pinErr != nil {
				h.Status = model.HealthUnhealthy
				h.Error = pinErr.Error()
				return h
			}
			h.ObservedPin = pin
			days := leaf.NotAfter.Sub(now).Hours() / 24
			h.CertDaysLeft = &days
			if node.TLSPin != "" && subtle.ConstantTimeCompare([]byte(pin), []byte(strings.ToLower(node.TLSPin))) != 1 {
				h.PinMismatch = true
				h.Status = model.HealthDegraded
				h.Error = "tls pin mismatch"
			}
			if now.Before(leaf.NotBefore) {
				h.Status = model.HealthUnhealthy
				h.Error = "certificate not yet valid"
			} else if days <= 0 {
				h.Status = model.HealthUnhealthy
				h.Error = "certificate expired"
			} else if days < 14 && h.Status == model.HealthHealthy {
				h.Status = model.HealthDegraded
			}
		}
	}
	return h
}

func (p *DefaultProber) probeTCPOrUnprobed(ctx context.Context, node model.Node) model.NodeHealth {
	now := p.now()
	h := model.NodeHealth{
		NodeID:        node.ID,
		NodeName:      node.Name,
		Region:        node.Region,
		Enabled:       node.Enabled,
		ProbeMode:     "passive",
		CheckedAt:     now,
		LastSyncAt:    node.LastSyncedAt,
		LastSyncError: node.LastSyncError,
		Status:        model.HealthUnknown,
	}
	if node.TCPPort > 0 {
		h.ProbeMode = "tcp"
		start := time.Now()
		addr := net.JoinHostPort(node.PublicHost, strconv.Itoa(int(node.TCPPort)))
		var d net.Dialer
		conn, err := d.DialContext(ctx, "tcp", addr)
		h.LatencyMS = time.Since(start).Milliseconds()
		if err != nil {
			h.Status = model.HealthUnhealthy
			h.Error = err.Error()
			return h
		}
		_ = conn.Close()
		h.Status = model.HealthHealthy
	}
	return h
}

type Aggregator struct {
	stateSource func() model.State
	prober      NodeProber
	logger      *slog.Logger
	interval    time.Duration
	concurrency int
	now         func() time.Time

	mu      sync.RWMutex
	results map[string]model.NodeHealth

	syncSucceeded atomic.Uint64
	syncRolledBk  atomic.Uint64
	syncFailed    atomic.Uint64
	subOK         atomic.Uint64
	subNotMod     atomic.Uint64
	subDenied     atomic.Uint64
}

func NewAggregator(stateSource func() model.State, prober NodeProber, interval time.Duration, logger *slog.Logger) *Aggregator {
	if interval <= 0 {
		interval = DefaultProbeInterval
	}
	if prober == nil {
		prober = &DefaultProber{SSH: sshops.NewOperator(nil), Timeout: DefaultProbeTimeout}
	}
	if logger == nil {
		logger = slog.Default()
	}
	return &Aggregator{
		stateSource: stateSource,
		prober:      prober,
		logger:      logger,
		interval:    interval,
		concurrency: model.DefaultConcurrency,
		now:         func() time.Time { return time.Now().UTC() },
		results:     make(map[string]model.NodeHealth),
	}
}

func (a *Aggregator) RecordSyncResult(status model.SyncStatus) {
	switch status {
	case model.SyncSucceeded:
		a.syncSucceeded.Add(1)
	case model.SyncRolledBack:
		a.syncRolledBk.Add(1)
	case model.SyncFailed:
		a.syncFailed.Add(1)
	}
}

func (a *Aggregator) RecordSubscriptionRequest(statusCode int) {
	switch statusCode {
	case 200:
		a.subOK.Add(1)
	case 304:
		a.subNotMod.Add(1)
	default:
		a.subDenied.Add(1)
	}
}

func (a *Aggregator) Start(ctx context.Context) {
	a.ProbeAll(ctx)
	ticker := time.NewTicker(a.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			a.ProbeAll(ctx)
		}
	}
}

func (a *Aggregator) ProbeAll(ctx context.Context) {
	if a.stateSource == nil {
		return
	}
	st := a.stateSource()
	sem := make(chan struct{}, a.concurrency)
	var wg sync.WaitGroup

	liveIDs := make(map[string]struct{}, len(st.Nodes))
	for _, n := range st.Nodes {
		liveIDs[n.ID] = struct{}{}
		if !n.Enabled {
			continue
		}
		wg.Go(func() {
			sem <- struct{}{}
			defer func() { <-sem }()
			res := a.prober.Probe(ctx, n)
			a.mu.Lock()
			a.results[n.ID] = res
			a.mu.Unlock()
		})
	}
	wg.Wait()

	a.mu.Lock()
	for id := range a.results {
		if _, ok := liveIDs[id]; !ok {
			delete(a.results, id)
		}
	}
	a.mu.Unlock()
}

func (a *Aggregator) ProbeNodeNow(ctx context.Context, node model.Node) model.NodeHealth {
	res := a.prober.Probe(ctx, node)
	a.mu.Lock()
	a.results[node.ID] = res
	a.mu.Unlock()
	a.logger.Info("probed node health",
		logging.KeyEvent, "node_health_probed",
		logging.KeyNodeID, node.ID,
		"status", res.Status,
		"latency_ms", res.LatencyMS,
	)
	return res
}

func (a *Aggregator) Snapshot() model.ClusterHealth {
	st := model.NewState(a.now())
	if a.stateSource != nil {
		st = a.stateSource()
	}

	a.mu.RLock()
	cached := make(map[string]model.NodeHealth, len(a.results))
	maps.Copy(cached, a.results)
	a.mu.RUnlock()

	nodes := slices.Clone(st.Nodes)
	slices.SortFunc(nodes, func(x, y model.Node) int {
		return strings.Compare(x.ID, y.ID)
	})

	rep := model.ClusterHealth{
		Status:      model.HealthHealthy,
		TotalNodes:  len(nodes),
		GeneratedAt: a.now(),
		Nodes:       make([]model.NodeHealth, 0, len(nodes)),
	}

	for _, n := range nodes {
		if n.Enabled {
			rep.EnabledNodes++
		}
		h, ok := cached[n.ID]
		if !ok {
			h = model.NodeHealth{
				NodeID:        n.ID,
				NodeName:      n.Name,
				Region:        n.Region,
				Enabled:       n.Enabled,
				Status:        model.HealthUnknown,
				ProbeMode:     "pending",
				LastSyncAt:    n.LastSyncedAt,
				LastSyncError: n.LastSyncError,
			}
		} else {
			h.NodeName = n.Name
			h.Region = n.Region
			h.Enabled = n.Enabled
			h.LastSyncAt = n.LastSyncedAt
			h.LastSyncError = n.LastSyncError
		}
		rep.Nodes = append(rep.Nodes, h)
		if !n.Enabled {
			continue
		}
		switch h.Status {
		case model.HealthHealthy:
			rep.HealthyNodes++
		case model.HealthDegraded:
			rep.Degraded++
		case model.HealthUnhealthy:
			rep.Unhealthy++
		default:
			rep.Unknown++
		}
	}

	if rep.EnabledNodes > 0 {
		switch {
		case rep.Unhealthy == rep.EnabledNodes:
			rep.Status = model.HealthUnhealthy
		case rep.Unhealthy > 0 || rep.Degraded > 0:
			rep.Status = model.HealthDegraded
		case rep.HealthyNodes == 0:
			rep.Status = model.HealthUnknown
		}
	}
	return rep
}

type MetricsSnapshot struct {
	ControlUp            int                 `json:"control_up"`
	Cluster              model.ClusterHealth `json:"cluster"`
	UsersEnabled         int                 `json:"users_enabled"`
	UsersDisabled        int                 `json:"users_disabled"`
	APITokensActive      int                 `json:"api_tokens_active"`
	SubTokensActive      int                 `json:"sub_tokens_active"`
	SyncRunsSucceeded    uint64              `json:"sync_runs_succeeded"`
	SyncRunsRolledBack   uint64              `json:"sync_runs_rolled_back"`
	SyncRunsFailed       uint64              `json:"sync_runs_failed"`
	SubscriptionRequests map[string]uint64   `json:"subscription_requests"`
}

func (a *Aggregator) MetricsSnapshot() MetricsSnapshot {
	st := model.NewState(a.now())
	if a.stateSource != nil {
		st = a.stateSource()
	}
	now := a.now()
	usersEnabled, usersDisabled := 0, 0
	for _, u := range st.Users {
		if u.Enabled {
			usersEnabled++
		} else {
			usersDisabled++
		}
	}
	apiActive := 0
	for _, t := range st.APITokens {
		if !t.Revoked && (t.ExpiresAt.IsZero() || now.Before(t.ExpiresAt)) {
			apiActive++
		}
	}
	subActive := 0
	for _, t := range st.SubTokens {
		if !t.Revoked && (t.ExpiresAt.IsZero() || now.Before(t.ExpiresAt)) {
			subActive++
		}
	}

	return MetricsSnapshot{
		ControlUp:          1,
		Cluster:            a.Snapshot(),
		UsersEnabled:       usersEnabled,
		UsersDisabled:      usersDisabled,
		APITokensActive:    apiActive,
		SubTokensActive:    subActive,
		SyncRunsSucceeded:  a.syncSucceeded.Load(),
		SyncRunsRolledBack: a.syncRolledBk.Load(),
		SyncRunsFailed:     a.syncFailed.Load(),
		SubscriptionRequests: map[string]uint64{
			"ok":           a.subOK.Load(),
			"not_modified": a.subNotMod.Load(),
			"denied":       a.subDenied.Load(),
		},
	}
}

// RenderPrometheus renders metrics in Prometheus text exposition format 0.0.4.
func (a *Aggregator) RenderPrometheus() string {
	snap := a.MetricsSnapshot()
	var b strings.Builder

	b.WriteString("# HELP tsubasax_control_up Control plane process liveness (1 = up).\n")
	b.WriteString("# TYPE tsubasax_control_up gauge\n")
	fmt.Fprintf(&b, "tsubasax_control_up %d\n", snap.ControlUp)

	b.WriteString("# HELP tsubasax_control_nodes_total Managed nodes grouped by health status.\n")
	b.WriteString("# TYPE tsubasax_control_nodes_total gauge\n")
	fmt.Fprintf(&b, "tsubasax_control_nodes_total{status=\"healthy\"} %d\n", snap.Cluster.HealthyNodes)
	fmt.Fprintf(&b, "tsubasax_control_nodes_total{status=\"degraded\"} %d\n", snap.Cluster.Degraded)
	fmt.Fprintf(&b, "tsubasax_control_nodes_total{status=\"unhealthy\"} %d\n", snap.Cluster.Unhealthy)
	fmt.Fprintf(&b, "tsubasax_control_nodes_total{status=\"unknown\"} %d\n", snap.Cluster.Unknown)

	b.WriteString("# HELP tsubasax_control_users_total Managed users grouped by state.\n")
	b.WriteString("# TYPE tsubasax_control_users_total gauge\n")
	fmt.Fprintf(&b, "tsubasax_control_users_total{status=\"enabled\"} %d\n", snap.UsersEnabled)
	fmt.Fprintf(&b, "tsubasax_control_users_total{status=\"disabled\"} %d\n", snap.UsersDisabled)

	b.WriteString("# HELP tsubasax_control_tokens_active Active non-revoked tokens grouped by type.\n")
	b.WriteString("# TYPE tsubasax_control_tokens_active gauge\n")
	fmt.Fprintf(&b, "tsubasax_control_tokens_active{type=\"api\"} %d\n", snap.APITokensActive)
	fmt.Fprintf(&b, "tsubasax_control_tokens_active{type=\"sub\"} %d\n", snap.SubTokensActive)

	b.WriteString("# HELP tsubasax_control_sync_runs_total Total fleet sync runs grouped by outcome.\n")
	b.WriteString("# TYPE tsubasax_control_sync_runs_total counter\n")
	fmt.Fprintf(&b, "tsubasax_control_sync_runs_total{result=\"succeeded\"} %d\n", snap.SyncRunsSucceeded)
	fmt.Fprintf(&b, "tsubasax_control_sync_runs_total{result=\"rolled_back\"} %d\n", snap.SyncRunsRolledBack)
	fmt.Fprintf(&b, "tsubasax_control_sync_runs_total{result=\"failed\"} %d\n", snap.SyncRunsFailed)

	b.WriteString("# HELP tsubasax_control_subscription_requests_total Total subscription endpoint requests grouped by outcome.\n")
	b.WriteString("# TYPE tsubasax_control_subscription_requests_total counter\n")
	fmt.Fprintf(&b, "tsubasax_control_subscription_requests_total{outcome=\"ok\"} %d\n", snap.SubscriptionRequests["ok"])
	fmt.Fprintf(&b, "tsubasax_control_subscription_requests_total{outcome=\"not_modified\"} %d\n", snap.SubscriptionRequests["not_modified"])
	fmt.Fprintf(&b, "tsubasax_control_subscription_requests_total{outcome=\"denied\"} %d\n", snap.SubscriptionRequests["denied"])

	if len(snap.Cluster.Nodes) > 0 {
		b.WriteString("# HELP tsubasax_node_up Managed node health (1 = healthy or degraded, 0 = unhealthy/unknown).\n")
		b.WriteString("# TYPE tsubasax_node_up gauge\n")
		for _, n := range snap.Cluster.Nodes {
			if !n.Enabled {
				continue
			}
			up := 0
			if n.Status == model.HealthHealthy || n.Status == model.HealthDegraded {
				up = 1
			}
			fmt.Fprintf(&b, "tsubasax_node_up{node=\"%s\",region=\"%s\"} %d\n",
				escapeLabel(n.NodeID), escapeLabel(n.Region), up)
		}

		b.WriteString("# HELP tsubasax_node_probe_latency_seconds Last health probe latency in seconds.\n")
		b.WriteString("# TYPE tsubasax_node_probe_latency_seconds gauge\n")
		for _, n := range snap.Cluster.Nodes {
			fmt.Fprintf(&b, "tsubasax_node_probe_latency_seconds{node=\"%s\"} %.6f\n",
				escapeLabel(n.NodeID), float64(n.LatencyMS)/1000.0)
		}

		b.WriteString("# HELP tsubasax_node_peers_count Observed peers count on managed node.\n")
		b.WriteString("# TYPE tsubasax_node_peers_count gauge\n")
		for _, n := range snap.Cluster.Nodes {
			fmt.Fprintf(&b, "tsubasax_node_peers_count{node=\"%s\"} %d\n",
				escapeLabel(n.NodeID), n.PeerCount)
		}

		b.WriteString("# HELP tsubasax_node_last_sync_success Whether the last sync succeeded (1 = yes, 0 = no).\n")
		b.WriteString("# TYPE tsubasax_node_last_sync_success gauge\n")
		for _, n := range snap.Cluster.Nodes {
			ok := 1
			if n.LastSyncError != "" {
				ok = 0
			}
			fmt.Fprintf(&b, "tsubasax_node_last_sync_success{node=\"%s\"} %d\n",
				escapeLabel(n.NodeID), ok)
		}

		hasCert := false
		for _, n := range snap.Cluster.Nodes {
			if n.CertDaysLeft != nil {
				if !hasCert {
					b.WriteString("# HELP tsubasax_node_cert_expiry_seconds Remaining TLS certificate lifetime in seconds.\n")
					b.WriteString("# TYPE tsubasax_node_cert_expiry_seconds gauge\n")
					hasCert = true
				}
				fmt.Fprintf(&b, "tsubasax_node_cert_expiry_seconds{node=\"%s\"} %.0f\n",
					escapeLabel(n.NodeID), *n.CertDaysLeft*86400)
			}
		}
	}
	return b.String()
}

func escapeLabel(v string) string {
	v = strings.ReplaceAll(v, `\`, `\\`)
	v = strings.ReplaceAll(v, `"`, `\"`)
	v = strings.ReplaceAll(v, "\n", `\n`)
	return v
}
