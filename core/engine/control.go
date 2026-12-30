package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"runtime"
	"runtime/metrics"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/gofrs/uuid/v5"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	"github.com/sagernet/sing-box/common/urltest"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/experimental/clashmode"
	sgroup "github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/common/batch"
	F "github.com/sagernet/sing/common/format"
	"github.com/sagernet/sing/common/memory"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/internal/registry"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	defaultControlURLTest        = tsubasaxgroup.DefaultUnifiedURLTest
	defaultControlURLTestTimeout = 5 * time.Second
	maxGroupURLTestBudget        = 45 * time.Second
	minDelegatedGroupBudget      = 30 * time.Second
	maxConnectionsSnapshotLimit  = 500
	lowMemManualProbeConcurrency = 2
	defaultManualProbeWorkers    = 6
)

type StatusMemory struct {
	ProcessFootprint uint64 `json:"process_footprint"`
	AvailableMemory  uint64 `json:"available_memory"`
	HeapAlloc        uint64 `json:"heap_alloc"`
	HeapInuse        uint64 `json:"heap_inuse"`
	HeapIdle         uint64 `json:"heap_idle"`
	HeapReleased     uint64 `json:"heap_released"`
	NumGoroutine     int    `json:"num_goroutine"`
}

type StatusSnapshot struct {
	Mode              string                     `json:"mode"`
	UploadTotal       int64                      `json:"upload_total"`
	DownloadTotal     int64                      `json:"download_total"`
	ActiveConnections int                        `json:"active_connections"`
	SelectedDefault   string                     `json:"selected_default,omitempty"`
	Memory            StatusMemory               `json:"memory"`
	Plugins           map[string]json.RawMessage `json:"plugins,omitempty"`
	TrafficHistory    *TrafficHistorySnapshot    `json:"traffic_history,omitempty"`
}

type ConnectionSnapshotItem struct {
	ID              string   `json:"id"`
	Network         string   `json:"network"`
	Inbound         string   `json:"inbound"`
	Host            string   `json:"host"`
	SourceIP        string   `json:"source_ip"`
	SourcePort      uint16   `json:"source_port"`
	DestinationIP   string   `json:"destination_ip"`
	DestinationPort uint16   `json:"destination_port"`
	Upload          int64    `json:"upload"`
	Download        int64    `json:"download"`
	Start           string   `json:"start"`
	Chains          []string `json:"chains"`
	Rule            string   `json:"rule"`
}

type ConnectionsSnapshot struct {
	UploadTotal   int64                    `json:"upload_total"`
	DownloadTotal int64                    `json:"download_total"`
	TotalCount    int                      `json:"total_count"`
	Truncated     bool                     `json:"truncated"`
	Connections   []ConnectionSnapshotItem `json:"connections"`
}

func (i *Instance) activeContextAndBox() (context.Context, *box.Box, func(), error) {
	i.mu.Lock()
	if i.state != stateStarted || i.box == nil {
		i.mu.Unlock()
		return nil, nil, nil, errors.New("core instance is not running")
	}
	runCtx := i.runCtx
	b := i.box
	i.opWG.Add(1)
	i.mu.Unlock()
	return runCtx, b, i.opWG.Done, nil
}

func (i *Instance) ResetNetwork() error {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	if nm := service.FromContext[adapter.NetworkManager](runCtx); nm != nil {
		nm.ResetNetwork(runCtx)
	}
	return nil
}

func (i *Instance) CloseIdleConnections() {
	_, b, release, err := i.activeContextAndBox()
	if err != nil {
		return
	}
	defer release()
	b.CloseIdleConnections()
}

func (i *Instance) OutboundMode() string {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return ""
	}
	defer release()
	if cm := service.PtrFromContext[clashmode.Manager](runCtx); cm != nil {
		return cm.Mode()
	}
	return ""
}

func (i *Instance) SetOutboundMode(mode string) error {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	cm := service.PtrFromContext[clashmode.Manager](runCtx)
	if cm == nil {
		return errors.New("clash mode manager not available")
	}
	canonical, ok := resolveCanonicalMode(mode, cm.ModeList())
	if !ok {
		return fmt.Errorf("unsupported outbound mode %q", mode)
	}
	cm.SetMode(canonical)
	if cf := service.FromContext[adapter.CacheFile](runCtx); cf != nil {
		_ = cf.StoreMode(canonical)
	}
	return nil
}

func resolveCanonicalMode(raw string, allowed []string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", false
	}
	for _, candidate := range allowed {
		if strings.EqualFold(candidate, trimmed) {
			return candidate, true
		}
	}
	return "", false
}

func (i *Instance) SelectOutbound(groupTag, outboundTag string) error {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	trimmedGroup := strings.TrimSpace(groupTag)
	ob, loaded := b.Outbound().Outbound(trimmedGroup)
	if !loaded {
		return fmt.Errorf("outbound group %q not found", groupTag)
	}
	selector, ok := ob.(tsubasaxgroup.Selectable)
	if !ok {
		return fmt.Errorf("outbound %q is not a selector group", groupTag)
	}
	target := strings.TrimSpace(outboundTag)
	if !selector.SelectOutbound(target) {
		return fmt.Errorf("outbound %q not found in group %q", outboundTag, groupTag)
	}
	if cf := service.FromContext[adapter.CacheFile](runCtx); cf != nil {
		_ = cf.StoreSelected(trimmedGroup, target)
	}
	return nil
}

func (i *Instance) StatusSnapshot() (StatusSnapshot, error) {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return StatusSnapshot{}, err
	}
	defer release()

	// Use lock-free runtime/metrics instead of STW runtime.ReadMemStats on the polling path.
	memSamples := [4]metrics.Sample{
		{Name: "/memory/classes/heap/objects:bytes"},
		{Name: "/memory/classes/heap/unused:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
	}
	metrics.Read(memSamples[:])
	sampleUint64 := func(s metrics.Sample) uint64 {
		if s.Value.Kind() == metrics.KindUint64 {
			return s.Value.Uint64()
		}
		return 0
	}
	heapObjects := sampleUint64(memSamples[0])
	heapUnused := sampleUint64(memSamples[1])
	heapFree := sampleUint64(memSamples[2])
	heapReleased := sampleUint64(memSamples[3])

	snap := StatusSnapshot{
		Memory: StatusMemory{
			ProcessFootprint: memory.Total(),
			AvailableMemory:  memory.Available(),
			HeapAlloc:        heapObjects,
			HeapInuse:        heapObjects + heapUnused,
			HeapIdle:         heapFree + heapReleased,
			HeapReleased:     heapReleased,
			NumGoroutine:     runtime.NumGoroutine(),
		},
	}

	if cm := service.PtrFromContext[clashmode.Manager](runCtx); cm != nil {
		snap.Mode = cm.Mode()
	}
	if tm := service.PtrFromContext[trafficcontrol.Manager](runCtx); tm != nil {
		snap.UploadTotal, snap.DownloadTotal = tm.Total()
		snap.ActiveConnections = controlapi.CountActiveConnections(tm)
	}
	if defTag := defaultOutboundRealTag(b.Outbound()); defTag != "" {
		snap.SelectedDefault = defTag
	}
	if plugins := i.collectPluginTelemetry(runCtx, snap.SelectedDefault); len(plugins) > 0 {
		snap.Plugins = plugins
	}
	if i.trafficHistory != nil {
		history := i.trafficHistory.Snapshot()
		snap.TrafficHistory = &history
	}
	return snap, nil
}

func defaultOutboundRealTag(mgr adapter.OutboundManager) string {
	if mgr == nil {
		return ""
	}
	defOb := mgr.Default()
	if defOb == nil {
		return ""
	}
	var realTag string
	if grp, isGrp := defOb.(adapter.OutboundGroup); isGrp {
		if selected := grp.Selected(N.NetworkTCP); selected != nil {
			realTag = sgroup.RealTag(selected, N.NetworkTCP)
		}
	}
	if realTag == "" {
		realTag = sgroup.RealTag(defOb, N.NetworkTCP)
	}
	return normalizeLogicalOutboundTag(mgr, realTag)
}

func normalizeLogicalOutboundTag(mgr adapter.OutboundManager, tag string) string {
	if mgr == nil {
		return tag
	}
	for _, suffix := range []string{"::tsubasa", "::anytls"} {
		if logical, ok := strings.CutSuffix(tag, suffix); ok && logical != "" {
			if parent, exists := mgr.Outbound(logical); exists && controlapi.IsInternalNodeFallbackGroup(parent) {
				return logical
			}
		}
	}
	return tag
}

func (i *Instance) collectPluginTelemetry(ctx context.Context, selectedTag string) map[string]json.RawMessage {
	plugins := i.activePlugins()
	var result map[string]json.RawMessage
	for _, p := range plugins {
		if p.TelemetryPath == "" {
			continue
		}
		var raw []byte
		var err error
		if selectedTag != "" {
			raw, err = i.invokeControlRoute(ctx, http.MethodGet, p.TelemetryPath+"?tag="+url.QueryEscape(selectedTag), nil)
		}
		if err != nil || len(raw) == 0 {
			raw, err = i.invokeControlRoute(ctx, http.MethodGet, p.TelemetryPath, nil)
		}
		if trimmed := bytes.TrimSpace(raw); err == nil && len(trimmed) > 0 && json.Valid(trimmed) {
			if result == nil {
				result = make(map[string]json.RawMessage)
			}
			result[p.Name] = trimmed
		}
	}
	return result
}

func (i *Instance) activePlugins() []OutboundPlugin {
	i.mu.Lock()
	extra := slices.Clone(i.extraPlugins)
	i.mu.Unlock()
	base := registry.RegisteredPlugins()
	seen := make(map[string]struct{}, len(base)+len(extra))
	merged := make([]OutboundPlugin, 0, len(base)+len(extra))
	for _, p := range base {
		seen[p.Name] = struct{}{}
		merged = append(merged, p)
	}
	for _, p := range extra {
		if _, dup := seen[p.Name]; dup {
			continue
		}
		seen[p.Name] = struct{}{}
		merged = append(merged, p)
	}
	return merged
}

func (i *Instance) GroupsSnapshot() ([]controlapi.GroupInfo, error) {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return nil, err
	}
	defer release()
	history := service.PtrFromContext[urltest.HistoryStorage](runCtx)
	outbounds := b.Outbound()
	items := make([]controlapi.GroupInfo, 0)
	for _, ob := range outbounds.Outbounds() {
		if info, ok := controlapi.BuildGroupInfo(ob, outbounds, history); ok {
			items = append(items, info)
		}
	}
	return items, nil
}

func (i *Instance) ConnectionsSnapshot(limit int) (ConnectionsSnapshot, error) {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return ConnectionsSnapshot{}, err
	}
	defer release()
	tm := service.PtrFromContext[trafficcontrol.Manager](runCtx)
	if tm == nil {
		return ConnectionsSnapshot{Connections: []ConnectionSnapshotItem{}}, nil
	}

	up, down := tm.Total()
	rawConns := tm.Connections()
	filtered := make([]*trafficcontrol.TrackerMetadata, 0, len(rawConns))
	for _, meta := range rawConns {
		if meta == nil || meta.OutboundType == C.TypeDNS {
			continue
		}
		filtered = append(filtered, meta)
	}

	if limit <= 0 || limit > maxConnectionsSnapshotLimit {
		limit = maxConnectionsSnapshotLimit
	}
	totalCount := len(filtered)
	truncated := totalCount > limit
	if truncated {
		filtered = filtered[:limit]
	}

	items := make([]ConnectionSnapshotItem, 0, len(filtered))
	for _, meta := range filtered {
		items = append(items, toConnectionSnapshotItem(meta))
	}
	return ConnectionsSnapshot{
		UploadTotal:   up,
		DownloadTotal: down,
		TotalCount:    totalCount,
		Truncated:     truncated,
		Connections:   items,
	}, nil
}

func toConnectionSnapshotItem(meta *trafficcontrol.TrackerMetadata) ConnectionSnapshotItem {
	inbound := meta.Metadata.InboundType
	if meta.Metadata.Inbound != "" {
		inbound = meta.Metadata.InboundType + "/" + meta.Metadata.Inbound
	}
	host := meta.Metadata.Domain
	if host == "" {
		host = meta.Metadata.Destination.Fqdn
	}
	ruleText := "final"
	if meta.Rule != nil {
		ruleText = F.ToString(meta.Rule, " => ", meta.Rule.Action())
	}
	var srcIP, dstIP string
	if meta.Metadata.Source.Addr.IsValid() {
		srcIP = meta.Metadata.Source.Addr.String()
	}
	if meta.Metadata.Destination.Addr.IsValid() {
		dstIP = meta.Metadata.Destination.Addr.String()
	}
	return ConnectionSnapshotItem{
		ID:              meta.ID.String(),
		Network:         meta.Metadata.Network,
		Inbound:         inbound,
		Host:            host,
		SourceIP:        srcIP,
		SourcePort:      meta.Metadata.Source.Port,
		DestinationIP:   dstIP,
		DestinationPort: meta.Metadata.Destination.Port,
		Upload:          meta.Upload.Load(),
		Download:        meta.Download.Load(),
		Start:           meta.CreatedAt.UTC().Format(time.RFC3339),
		Chains:          slices.Clone(meta.Chain),
		Rule:            ruleText,
	}
}

func (i *Instance) CloseConnection(id string) error {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	tm := service.PtrFromContext[trafficcontrol.Manager](runCtx)
	if tm == nil {
		return errors.New("traffic manager not available")
	}
	parsedID, err := uuid.FromString(strings.TrimSpace(id))
	if err != nil {
		return fmt.Errorf("invalid connection id %q: %w", id, err)
	}
	tracker := tm.Connection(parsedID)
	if tracker == nil {
		return nil
	}
	return tracker.Close()
}

func (i *Instance) CloseAllConnections() error {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return err
	}
	defer release()
	if tm := service.PtrFromContext[trafficcontrol.Manager](runCtx); tm != nil {
		tm.CloseAllConnections()
	}
	return nil
}

func (i *Instance) QueryControlRoute(pathAndQuery string) ([]byte, error) {
	return i.InvokeControlRoute(http.MethodGet, pathAndQuery, nil)
}

func (i *Instance) InvokeControlRoute(method, pathAndQuery string, body []byte) ([]byte, error) {
	runCtx, _, release, err := i.activeContextAndBox()
	if err != nil {
		return nil, err
	}
	defer release()
	return i.invokeControlRoute(runCtx, method, pathAndQuery, body)
}

func (i *Instance) invokeControlRoute(ctx context.Context, method, pathAndQuery string, body []byte) ([]byte, error) {
	handler := i.ControlAPIHandler()
	if handler == nil {
		return nil, errors.New("control api handler not available")
	}
	normalizedMethod := strings.ToUpper(strings.TrimSpace(method))
	switch normalizedMethod {
	case http.MethodGet, http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
	default:
		return nil, fmt.Errorf("unsupported control route method %q", method)
	}
	target := strings.TrimSpace(pathAndQuery)
	if !strings.HasPrefix(target, "/") || strings.HasPrefix(target, "//") || strings.ContainsAny(target, "\r\n") {
		return nil, fmt.Errorf("control route path must start with '/': %q", logging.RedactURI(pathAndQuery))
	}
	var bodyReader io.Reader
	if len(body) > 0 {
		bodyReader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, normalizedMethod, "http://control.local"+target, bodyReader)
	if err != nil {
		return nil, fmt.Errorf("build control route request %s %q: %s", normalizedMethod, logging.RedactURI(target), logging.RedactURI(err.Error()))
	}
	if len(body) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	if secret := i.ControlAPISecret(); secret != "" {
		req.Header.Set("Authorization", "Bearer "+secret)
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code < http.StatusOK || rec.Code >= http.StatusMultipleChoices {
		redactedTarget := logging.RedactURI(target)
		if detail := extractControlRouteErrorDetail(rec.Body.Bytes()); detail != "" {
			return nil, fmt.Errorf("control route %s %q failed with status %d: %s", normalizedMethod, redactedTarget, rec.Code, detail)
		}
		return nil, fmt.Errorf("control route %s %q failed with status %d", normalizedMethod, redactedTarget, rec.Code)
	}
	return rec.Body.Bytes(), nil
}

func extractControlRouteErrorDetail(body []byte) string {
	const (
		maxDetailLen         = 256
		maxStructuredCodeLen = 64
		maxStructuredMsgLen  = 256
		maxStructuredSugLen  = 63
	)
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return ""
	}
	var payload struct {
		Code       string `json:"code"`
		Error      string `json:"error"`
		Message    string `json:"message"`
		Suggestion string `json:"suggestion"`
	}
	if err := json.Unmarshal(trimmed, &payload); err == nil {
		code := strings.TrimSpace(payload.Code)
		msg := strings.TrimSpace(payload.Message)
		if msg == "" {
			msg = strings.TrimSpace(payload.Error)
		}
		if code != "" {
			structured := struct {
				Code       string `json:"code"`
				Message    string `json:"message,omitempty"`
				Suggestion string `json:"suggestion,omitempty"`
			}{
				Code:       truncateUTF8(logging.RedactURI(code), maxStructuredCodeLen),
				Message:    truncateUTF8(logging.RedactURI(msg), maxStructuredMsgLen),
				Suggestion: truncateUTF8(logging.RedactURI(strings.TrimSpace(payload.Suggestion)), maxStructuredSugLen),
			}
			if encoded, mErr := json.Marshal(structured); mErr == nil {
				return string(encoded)
			}
		}
		if msg != "" {
			return truncateUTF8(logging.RedactURI(msg), maxDetailLen)
		}
	}
	return truncateUTF8(logging.RedactURI(string(trimmed)), maxDetailLen)
}

func truncateUTF8(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	end := 0
	for i := range s {
		if i > maxBytes {
			break
		}
		end = i
	}
	return s[:end]
}

func (i *Instance) URLTestOutbound(tag, testURL string, timeout time.Duration) (uint16, error) {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return 0, err
	}
	defer release()
	trimmedTag := strings.TrimSpace(tag)
	ob, loaded := b.Outbound().Outbound(trimmedTag)
	if !loaded {
		return 0, fmt.Errorf("outbound %q not found", tag)
	}
	if strings.TrimSpace(testURL) == "" {
		testURL = defaultControlURLTest
	}
	if timeout <= 0 {
		timeout = defaultControlURLTestTimeout
	}
	probeCtx, cancel := context.WithTimeout(runCtx, timeout)
	defer cancel()

	delay, err := tsubasaxgroup.UnifiedURLTest(probeCtx, testURL, ob)
	history := service.PtrFromContext[urltest.HistoryStorage](runCtx)
	realTag := sgroup.RealTag(ob, N.NetworkTCP)
	if err != nil {
		if history != nil {
			history.DeleteURLTestHistory(realTag)
		}
		reclaimOutboundAfterProbe(b.Outbound(), ob)
		return 0, err
	}
	if history != nil {
		history.StoreURLTestHistory(realTag, &adapter.URLTestHistory{
			Time:  time.Now(),
			Delay: delay,
		})
	}
	reclaimOutboundAfterProbe(b.Outbound(), ob)
	return delay, nil
}

func (i *Instance) URLTestGroup(groupTag, testURL string, timeout time.Duration) (map[string]uint16, error) {
	runCtx, b, release, err := i.activeContextAndBox()
	if err != nil {
		return nil, err
	}
	defer release()
	ob, loaded := b.Outbound().Outbound(strings.TrimSpace(groupTag))
	if !loaded {
		return nil, fmt.Errorf("outbound group %q not found", groupTag)
	}
	perProbeTimeout := timeout
	if perProbeTimeout <= 0 {
		perProbeTimeout = defaultControlURLTestTimeout
	}

	if testable, ok := ob.(tsubasaxgroup.DelayTestable); ok {
		groupBudget := min(max(perProbeTimeout*3, minDelegatedGroupBudget), maxGroupURLTestBudget)
		groupCtx, cancel := context.WithTimeout(runCtx, groupBudget)
		defer cancel()
		return testable.URLTest(groupCtx)
	}
	if urlGrp, ok := ob.(adapter.URLTestGroup); ok {
		groupBudget := min(max(perProbeTimeout*3, minDelegatedGroupBudget), maxGroupURLTestBudget)
		groupCtx, cancel := context.WithTimeout(runCtx, groupBudget)
		defer cancel()
		return urlGrp.URLTest(groupCtx)
	}
	grp, ok := ob.(adapter.OutboundGroup)
	if !ok {
		return nil, fmt.Errorf("outbound %q is not a group", groupTag)
	}

	if strings.TrimSpace(testURL) == "" {
		testURL = defaultControlURLTest
	}
	concurrency := defaultManualProbeWorkers
	if IsLowMemory() {
		concurrency = lowMemManualProbeConcurrency
	}

	type probeTarget struct {
		tag string
		ob  adapter.Outbound
	}
	var targets []probeTarget
	for _, memberTag := range grp.All() {
		member, exists := b.Outbound().Outbound(memberTag)
		if !exists || member == nil {
			continue
		}
		if _, isNested := member.(adapter.OutboundGroup); isNested && !controlapi.IsInternalNodeFallbackGroup(member) {
			continue
		}
		if member.Type() == C.TypeDirect || member.Type() == C.TypeBlock {
			continue
		}
		targets = append(targets, probeTarget{tag: memberTag, ob: member})
	}
	if len(targets) == 0 {
		return map[string]uint16{}, nil
	}

	batches := (len(targets) + concurrency - 1) / concurrency
	groupBudget := min(max(time.Duration(batches)*perProbeTimeout, perProbeTimeout), maxGroupURLTestBudget)
	groupCtx, cancel := context.WithTimeout(runCtx, groupBudget)
	defer cancel()

	history := service.PtrFromContext[urltest.HistoryStorage](runCtx)
	workers, _ := batch.New(groupCtx, batch.WithConcurrencyNum[any](concurrency))
	var (
		mu      sync.Mutex
		delays  = make(map[string]uint16)
		stored  = make(map[string]*adapter.URLTestHistory)
		deleted []string
	)
	for _, entry := range targets {
		target := entry.ob
		tTag := entry.tag
		workers.Go(tTag, func() (any, error) {
			oneCtx, oneCancel := context.WithTimeout(groupCtx, perProbeTimeout)
			defer oneCancel()
			defer reclaimOutboundAfterProbe(b.Outbound(), target)
			d, probeErr := tsubasaxgroup.UnifiedURLTest(oneCtx, testURL, target)
			realTag := sgroup.RealTag(target, N.NetworkTCP)
			mu.Lock()
			defer mu.Unlock()
			if probeErr != nil {
				deleted = append(deleted, realTag)
				return nil, nil
			}
			delays[tTag] = d
			stored[realTag] = &adapter.URLTestHistory{Time: time.Now(), Delay: d}
			return nil, nil
		})
	}
	_ = workers.Wait()
	if history != nil {
		history.UpdateURLTestHistory(stored, deleted)
		history.NotifyUpdated()
	}
	return delays, nil
}

func reclaimOutboundAfterProbe(mgr adapter.OutboundManager, target adapter.Outbound) {
	if !IsLowMemory() || target == nil {
		return
	}
	if defTag := defaultOutboundRealTag(mgr); defTag != "" && defTag == normalizeLogicalOutboundTag(mgr, target.Tag()) {
		return
	}
	if controlapi.IsInternalNodeFallbackGroup(target) {
		if grp, ok := target.(adapter.OutboundGroup); ok && mgr != nil {
			for _, memberTag := range grp.All() {
				if member, loaded := mgr.Outbound(memberTag); loaded && member != nil {
					if keeper, ok := member.(adapter.IdleConnectionKeeper); ok {
						keeper.CloseIdleConnections()
					}
				}
			}
		}
		return
	}
	if keeper, ok := target.(adapter.IdleConnectionKeeper); ok {
		keeper.CloseIdleConnections()
	}
}
