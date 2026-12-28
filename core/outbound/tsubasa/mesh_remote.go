package tsubasa

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/AFK-in-RL/tsubasa/mesh"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	N "github.com/sagernet/sing/common/network"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	defaultRemoteRollbackTimeout = 60 * time.Second
	remoteHTTPClientTimeout      = 15 * time.Second
	remoteMaxBodyBytes           = 64 << 10
	remoteMaxResponseBytes       = 4 << 20
	remoteMaxConnectionsSummary  = 100
	remoteAuditRingCapacity      = 64
)

type remoteAuditEntry struct {
	Time    string `json:"time"`
	Event   string `json:"event"`
	Message string `json:"message"`
}

type remotePendingCommit struct {
	id       string
	group    string
	previous string
	target   string
	timer    *time.Timer
}

type remoteClientKey struct {
	networkID string
	nodeID    mesh.ID
}

type cachedRemoteClient struct {
	transport *http.Transport
	client    *http.Client
}

type meshRemoteState struct {
	mu              sync.Mutex
	rollbackTimeout time.Duration
	pending         *remotePendingCommit
	clients         map[remoteClientKey]cachedRemoteClient
	auditLogs       []remoteAuditEntry
}

func newMeshRemoteState() *meshRemoteState {
	return &meshRemoteState{
		rollbackTimeout: defaultRemoteRollbackTimeout,
		clients:         make(map[remoteClientKey]cachedRemoteClient),
	}
}

func (s *meshRemoteState) recordAudit(event, message string) {
	entry := remoteAuditEntry{
		Time:    time.Now().UTC().Format(time.RFC3339),
		Event:   event,
		Message: logging.RedactURI(message),
	}
	s.mu.Lock()
	if len(s.auditLogs) >= remoteAuditRingCapacity {
		copy(s.auditLogs, s.auditLogs[1:])
		s.auditLogs[len(s.auditLogs)-1] = entry
	} else {
		s.auditLogs = append(s.auditLogs, entry)
	}
	s.mu.Unlock()
}

func (s *meshRemoteState) snapshotAudit() []remoteAuditEntry {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]remoteAuditEntry, len(s.auditLogs))
	copy(out, s.auditLogs)
	return out
}

func (s *meshRemoteState) getClient(inst *meshInstance, nodeID mesh.ID) *http.Client {
	key := remoteClientKey{networkID: inst.id, nodeID: nodeID}
	s.mu.Lock()
	defer s.mu.Unlock()
	if existing, ok := s.clients[key]; ok {
		return existing.client
	}
	tr := inst.mesh.HTTP(nodeID)
	cli := &http.Client{
		Transport: tr,
		Timeout:   remoteHTTPClientTimeout,
	}
	s.clients[key] = cachedRemoteClient{transport: tr, client: cli}
	return cli
}

func (s *meshRemoteState) evictNetwork(networkID string) {
	s.mu.Lock()
	var transports []*http.Transport
	for k, v := range s.clients {
		if k.networkID == networkID {
			transports = append(transports, v.transport)
			delete(s.clients, k)
		}
	}
	s.mu.Unlock()
	for _, tr := range transports {
		tr.CloseIdleConnections()
	}
}

func (s *meshRemoteState) pruneStaleClients(active map[remoteClientKey]struct{}) {
	s.mu.Lock()
	var stale []*http.Transport
	for k, v := range s.clients {
		if _, alive := active[k]; !alive {
			stale = append(stale, v.transport)
			delete(s.clients, k)
		}
	}
	s.mu.Unlock()
	for _, tr := range stale {
		tr.CloseIdleConnections()
	}
}

func (s *meshRemoteState) closeAll() {
	s.mu.Lock()
	if s.pending != nil && s.pending.timer != nil {
		s.pending.timer.Stop()
	}
	s.pending = nil
	transports := make([]*http.Transport, 0, len(s.clients))
	for k, v := range s.clients {
		transports = append(transports, v.transport)
		delete(s.clients, k)
	}
	s.mu.Unlock()
	for _, tr := range transports {
		tr.CloseIdleConnections()
	}
}

type statusCaptureWriter struct {
	http.ResponseWriter
	code int
}

func (w *statusCaptureWriter) WriteHeader(statusCode int) {
	w.code = statusCode
	w.ResponseWriter.WriteHeader(statusCode)
}

func (e *MeshEndpoint) newRemoteKeeperHandler(networkID string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fromID, _ := relay.AskedBy(r.Context())
		fromLabel := fromID.String()

		if !e.allowRemoteManage {
			e.remote.recordAudit("mesh_remote_manage_denied", fmt.Sprintf("from=%s %s %s", fromLabel, r.Method, r.URL.Path))
			e.logWarn("denied remote mesh management request",
				logging.KeyEvent, "mesh_remote_manage_denied",
				"network", networkID,
				"from_id", fromLabel,
				"method", r.Method,
				"path", r.URL.Path,
				"reason", "remote_manage_disabled",
			)
			writeMeshJSONError(w, http.StatusForbidden, "remote management is disabled on this device")
			return
		}

		cw := &statusCaptureWriter{ResponseWriter: w, code: http.StatusOK}
		cleanPath := "/" + strings.Trim(r.URL.Path, "/")

		switch cleanPath {
		case "/status":
			e.handleKeeperStatus(cw, r)
		case "/proxies":
			e.handleKeeperProxies(cw, r)
		case "/connections":
			e.handleKeeperConnections(cw, r)
		case "/logs":
			e.handleKeeperLogs(cw, r)
		case "/selector/switch":
			controlapi.SelectorSwitchHandler(e.outbounds).ServeHTTP(cw, r)
		case "/remote/apply":
			e.handleKeeperRemoteApply(cw, r, fromLabel)
		case "/remote/confirm":
			e.handleKeeperRemoteConfirm(cw, r, fromLabel)
		default:
			writeMeshJSONError(cw, http.StatusNotFound, "unknown remote management endpoint")
		}

		e.remote.recordAudit("mesh_remote_keeper_served", fmt.Sprintf("from=%s %s %s status=%d", fromLabel, r.Method, cleanPath, cw.code))
		e.logInfo("served remote mesh management request",
			logging.KeyEvent, "mesh_remote_keeper_served",
			"network", networkID,
			"from_id", fromLabel,
			"method", r.Method,
			"path", cleanPath,
			"status", cw.code,
		)
	})
}

func (e *MeshEndpoint) handleKeeperStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	var selfName string
	e.mu.Lock()
	primary := e.primary
	e.mu.Unlock()
	if primary != nil {
		st := primary.mesh.State()
		for _, n := range st.Nodes {
			if n.ID == st.Self {
				selfName = n.Cert.Name
				break
			}
		}
	}

	type groupSummary struct {
		Tag string `json:"tag"`
		Now string `json:"now"`
	}
	groups := make([]groupSummary, 0)
	var selectedDefault string
	if e.outbounds != nil {
		if defOb := e.outbounds.Default(); defOb != nil {
			if grp, ok := defOb.(adapter.OutboundGroup); ok {
				if sel := grp.Selected(N.NetworkTCP); sel != nil {
					selectedDefault = sel.Tag()
				}
			} else {
				selectedDefault = defOb.Tag()
			}
		}
		for _, ob := range e.outbounds.Outbounds() {
			if info, ok := controlapi.BuildGroupInfo(ob, e.outbounds, e.history); ok {
				groups = append(groups, groupSummary{Tag: info.Tag, Now: info.Now})
				if selectedDefault == "" {
					selectedDefault = info.Now
				}
			}
		}
	}

	var mode string
	if e.clashMode != nil {
		mode = e.clashMode.Mode()
	}

	var (
		activeConns int
		upTotal     int64
		downTotal   int64
	)
	if e.trafficMgr != nil {
		activeConns = e.trafficMgr.ConnectionsLen()
		upTotal, downTotal = e.trafficMgr.Total()
	}

	e.remote.mu.Lock()
	var pendingID string
	if e.remote.pending != nil {
		pendingID = e.remote.pending.id
	}
	e.remote.mu.Unlock()

	writeMeshJSONOK(w, map[string]any{
		"configured":          true,
		"running":             primary != nil,
		"allow_remote_manage": e.allowRemoteManage,
		"provider_mode":       e.providerEnabled(),
		"low_memory":          e.lowMemory,
		"version":             engine.Version,
		"self_name":           selfName,
		"mode":                mode,
		"selected_default":    selectedDefault,
		"active_connections":  activeConns,
		"upload_total":        upTotal,
		"download_total":      downTotal,
		"groups":              groups,
		"pending_commit_id":   pendingID,
	})
}

func (e *MeshEndpoint) handleKeeperProxies(w http.ResponseWriter, r *http.Request) {
	controlapi.GroupsHandler(e.outbounds, e.history).ServeHTTP(w, r)
}

func (e *MeshEndpoint) handleKeeperConnections(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	type remoteConnItem struct {
		ID       string   `json:"id"`
		Network  string   `json:"network"`
		Host     string   `json:"host"`
		Upload   int64    `json:"upload"`
		Download int64    `json:"download"`
		Chains   []string `json:"chains"`
	}
	if e.trafficMgr == nil {
		writeMeshJSONOK(w, map[string]any{
			"total_count":    0,
			"upload_total":   0,
			"download_total": 0,
			"connections":    []remoteConnItem{},
		})
		return
	}
	up, down := e.trafficMgr.Total()
	rawConns := e.trafficMgr.Connections()
	items := make([]remoteConnItem, 0, min(len(rawConns), remoteMaxConnectionsSummary))
	total := 0
	for _, meta := range rawConns {
		if meta == nil || meta.OutboundType == C.TypeDNS {
			continue
		}
		total++
		if len(items) >= remoteMaxConnectionsSummary {
			continue
		}
		host := meta.Metadata.Domain
		if host == "" {
			host = meta.Metadata.Destination.Fqdn
		}
		if host == "" && meta.Metadata.Destination.Addr.IsValid() {
			host = meta.Metadata.Destination.Addr.String()
		}
		items = append(items, remoteConnItem{
			ID:       meta.ID.String(),
			Network:  meta.Metadata.Network,
			Host:     host,
			Upload:   meta.Upload.Load(),
			Download: meta.Download.Load(),
			Chains:   append([]string(nil), meta.Chain...),
		})
	}
	writeMeshJSONOK(w, map[string]any{
		"total_count":    total,
		"upload_total":   up,
		"download_total": down,
		"truncated":      total > len(items),
		"connections":    items,
	})
}

func (e *MeshEndpoint) handleKeeperLogs(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	writeMeshJSONOK(w, map[string]any{
		"entries": e.remote.snapshotAudit(),
	})
}

type remoteSwitchRequest struct {
	Group     string `json:"group"`
	Target    string `json:"target"`
	Prewarm   *bool  `json:"prewarm,omitempty"`
	Force     bool   `json:"force,omitempty"`
	TimeoutMS int    `json:"timeout_ms,omitempty"`
}

type remoteApplyResponse struct {
	Applied         bool   `json:"applied"`
	Switched        bool   `json:"switched"`
	CommitID        string `json:"commit_id,omitempty"`
	Group           string `json:"group"`
	Previous        string `json:"previous"`
	Target          string `json:"target"`
	Prewarmed       bool   `json:"prewarmed"`
	Forced          bool   `json:"forced"`
	RollbackSeconds int    `json:"rollback_seconds,omitempty"`
	Reason          string `json:"reason,omitempty"`
}

type remoteConfirmRequest struct {
	CommitID string `json:"commit_id"`
}

func (e *MeshEndpoint) handleKeeperRemoteApply(w http.ResponseWriter, r *http.Request, fromLabel string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if e.outbounds == nil {
		writeMeshJSONError(w, http.StatusServiceUnavailable, "outbound manager unavailable")
		return
	}
	var req remoteSwitchRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		writeMeshJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	groupTag := strings.TrimSpace(req.Group)
	targetTag := strings.TrimSpace(req.Target)
	if groupTag == "" || targetTag == "" {
		writeMeshJSONError(w, http.StatusBadRequest, "group and target are required")
		return
	}

	ob, loaded := e.outbounds.Outbound(groupTag)
	if !loaded || ob == nil {
		writeMeshJSONError(w, http.StatusNotFound, "outbound group not found")
		return
	}
	sel, isSelectable := ob.(tsubasaxgroup.Selectable)
	if !isSelectable {
		writeMeshJSONError(w, http.StatusBadRequest, "outbound is not a selector group")
		return
	}

	e.remote.mu.Lock()
	if e.remote.pending != nil {
		e.remote.mu.Unlock()
		writeMeshJSONError(w, http.StatusConflict, "another remote change is awaiting confirmation")
		return
	}
	rollbackTimeout := e.remote.rollbackTimeout
	e.remote.mu.Unlock()

	var previousTag string
	if grp, ok := ob.(adapter.OutboundGroup); ok {
		if cur := grp.Selected(N.NetworkTCP); cur != nil {
			previousTag = cur.Tag()
		}
	}

	prewarm := req.Prewarm == nil || *req.Prewarm
	timeout := 5 * time.Second
	if req.TimeoutMS > 0 {
		clamped := min(max(req.TimeoutMS, 500), 30_000)
		timeout = time.Duration(clamped) * time.Millisecond
	}

	var switchRes tsubasaxgroup.SwitchResult
	if mbb, ok := ob.(tsubasaxgroup.PrewarmSelectable); ok {
		switchCtx, cancel := context.WithTimeout(r.Context(), timeout)
		res, err := mbb.SelectOutboundWithPrewarm(switchCtx, targetTag, prewarm, req.Force)
		cancel()
		if err != nil {
			writeMeshJSONError(w, http.StatusBadRequest, err.Error())
			return
		}
		switchRes = res
		if switchRes.Previous != "" {
			previousTag = switchRes.Previous
		}
	} else {
		if !sel.SelectOutbound(targetTag) {
			writeMeshJSONError(w, http.StatusBadRequest, "target outbound not found in group")
			return
		}
		switchRes = tsubasaxgroup.SwitchResult{
			Group:    groupTag,
			Previous: previousTag,
			Target:   targetTag,
			Switched: true,
		}
	}

	if !switchRes.Switched {
		writeMeshJSONOK(w, remoteApplyResponse{
			Applied:  false,
			Switched: false,
			Group:    groupTag,
			Previous: previousTag,
			Target:   targetTag,
			Reason:   switchRes.Reason,
		})
		return
	}

	// No rollback needed if target was already selected.
	if previousTag == "" || previousTag == targetTag {
		writeMeshJSONOK(w, remoteApplyResponse{
			Applied:   true,
			Switched:  true,
			Group:     groupTag,
			Previous:  previousTag,
			Target:    targetTag,
			Prewarmed: switchRes.Prewarmed,
			Forced:    switchRes.Forced,
		})
		return
	}

	commitID, err := generateRemoteCommitID()
	if err != nil {
		writeMeshJSONError(w, http.StatusInternalServerError, "failed to allocate remote commit id")
		return
	}

	e.remote.mu.Lock()
	if e.remote.pending != nil {
		e.remote.mu.Unlock()
		_ = sel.SelectOutbound(previousTag)
		writeMeshJSONError(w, http.StatusConflict, "another remote change is awaiting confirmation")
		return
	}
	pending := &remotePendingCommit{
		id:       commitID,
		group:    groupTag,
		previous: previousTag,
		target:   targetTag,
	}
	pending.timer = time.AfterFunc(rollbackTimeout, func() {
		e.executeRemoteRollback(commitID)
	})
	e.remote.pending = pending
	e.remote.mu.Unlock()

	rollbackSec := max(int(rollbackTimeout/time.Second), 1)
	e.remote.recordAudit("mesh_remote_apply_started", fmt.Sprintf("commit=%s group=%s %s->%s from=%s", commitID, groupTag, previousTag, targetTag, fromLabel))
	e.logInfo("applied remote switch awaiting confirmation",
		logging.KeyEvent, "mesh_remote_apply_started",
		"commit_id", commitID,
		"from_id", fromLabel,
		"group", groupTag,
		"previous", previousTag,
		"target", targetTag,
		"rollback_seconds", rollbackSec,
	)

	writeMeshJSONOK(w, remoteApplyResponse{
		Applied:         true,
		Switched:        true,
		CommitID:        commitID,
		Group:           groupTag,
		Previous:        previousTag,
		Target:          targetTag,
		Prewarmed:       switchRes.Prewarmed,
		Forced:          switchRes.Forced,
		RollbackSeconds: rollbackSec,
	})
}

func (e *MeshEndpoint) handleKeeperRemoteConfirm(w http.ResponseWriter, r *http.Request, fromLabel string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req remoteConfirmRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		writeMeshJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	commitID := strings.TrimSpace(req.CommitID)
	if commitID == "" {
		writeMeshJSONError(w, http.StatusBadRequest, "commit_id is required")
		return
	}

	e.remote.mu.Lock()
	pending := e.remote.pending
	if pending == nil || pending.id != commitID {
		e.remote.mu.Unlock()
		writeMeshJSONError(w, http.StatusNotFound, "commit not found or already rolled back")
		return
	}
	if pending.timer != nil {
		pending.timer.Stop()
	}
	e.remote.pending = nil
	e.remote.mu.Unlock()

	e.remote.recordAudit("mesh_remote_apply_confirmed", fmt.Sprintf("commit=%s group=%s target=%s from=%s", commitID, pending.group, pending.target, fromLabel))
	e.logInfo("confirmed remote switch",
		logging.KeyEvent, "mesh_remote_apply_confirmed",
		"commit_id", commitID,
		"from_id", fromLabel,
		"group", pending.group,
		"target", pending.target,
	)

	writeMeshJSONOK(w, map[string]any{
		"confirmed": true,
		"commit_id": commitID,
		"group":     pending.group,
		"target":    pending.target,
	})
}

func (e *MeshEndpoint) executeRemoteRollback(commitID string) {
	e.remote.mu.Lock()
	pending := e.remote.pending
	if pending == nil || pending.id != commitID {
		e.remote.mu.Unlock()
		return
	}
	e.remote.pending = nil
	e.remote.mu.Unlock()

	if e.closedFlag.Load() || e.outbounds == nil {
		return
	}
	reverted := false
	if ob, loaded := e.outbounds.Outbound(pending.group); loaded {
		if sel, ok := ob.(tsubasaxgroup.Selectable); ok {
			reverted = sel.SelectOutbound(pending.previous)
		}
	}
	e.remote.recordAudit("mesh_remote_rollback_triggered", fmt.Sprintf("commit=%s group=%s reverted_to=%s ok=%t", commitID, pending.group, pending.previous, reverted))
	e.logWarn("unconfirmed remote switch rolled back automatically",
		logging.KeyEvent, "mesh_remote_rollback_triggered",
		"commit_id", commitID,
		"group", pending.group,
		"from_target", pending.target,
		"reverted_to", pending.previous,
		"reverted", reverted,
	)
}

func generateRemoteCommitID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw[:]), nil
}

func handleMeshRemote(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint, rest string) {
	rawNode, subPath, ok := strings.Cut(rest, "/")
	if !ok || strings.TrimSpace(rawNode) == "" || strings.TrimSpace(subPath) == "" {
		writeMeshJSONError(w, http.StatusNotFound, "invalid remote mesh control path")
		return
	}
	nodeName, err := url.PathUnescape(rawNode)
	if err != nil || strings.TrimSpace(nodeName) == "" || strings.Contains(nodeName, "/") {
		writeMeshCodedError(w, http.StatusBadRequest, meshErrCodeInvalidNodeName, "invalid mesh node name", profile.NormalizeMeshNodeName(nodeName, profile.DefaultMeshNodeName))
		return
	}

	inst, nodeID, err := ep.findNodeInInstances(nodeName, r.URL.Query().Get("network"))
	if err != nil {
		ep.logWarn("remote mesh control target not found",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"path", subPath,
			"status", http.StatusNotFound,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshJSONError(w, http.StatusNotFound, err.Error())
		return
	}

	client := ep.remote.getClient(inst, nodeID)
	switch subPath {
	case "status", "proxies", "connections", "logs", "v1/users", "v1/flows", "v1/map":
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", http.MethodGet)
			writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		proxyRemoteGET(w, r, ep, client, nodeName, "/"+subPath)
	case "switch":
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		handleRemoteTransactionalSwitch(w, r, ep, client, nodeName)
	default:
		writeMeshJSONError(w, http.StatusNotFound, "unsupported remote mesh action")
	}
}

func proxyRemoteGET(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint, client *http.Client, nodeName, remotePath string) {
	startedAt := time.Now()
	status, body, contentType, err := doRemoteHTTP(r.Context(), client, http.MethodGet, remotePath, nil)
	if err != nil {
		ep.logWarn("remote mesh GET request failed",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodGet,
			"path", remotePath,
			"status", http.StatusBadGateway,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshJSONError(w, http.StatusBadGateway, err.Error())
		return
	}

	if status < http.StatusOK || status >= http.StatusMultipleChoices {
		msg := extractRemoteErrorMessage(body)
		ep.logWarn("remote mesh GET returned error status",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodGet,
			"path", remotePath,
			"status", status,
			logging.KeyErr, msg,
		)
		writeMeshJSONError(w, status, msg)
		return
	}

	ep.logInfo("proxied remote mesh GET request",
		logging.KeyEvent, "mesh_remote_request_proxied",
		"node", nodeName,
		"method", http.MethodGet,
		"path", remotePath,
		"status", status,
		"duration_ms", time.Since(startedAt).Milliseconds(),
	)
	if !strings.HasPrefix(strings.ToLower(contentType), "application/json") {
		contentType = "application/json; charset=utf-8"
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(status)
	_, _ = w.Write(body) //nolint:gosec // G705: JSON API payload with nosniff from authenticated mesh peer
}

func handleRemoteTransactionalSwitch(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint, client *http.Client, nodeName string) {
	startedAt := time.Now()
	rawBody, err := io.ReadAll(io.LimitReader(r.Body, remoteMaxBodyBytes+1))
	if err != nil || len(rawBody) > remoteMaxBodyBytes || len(bytes.TrimSpace(rawBody)) == 0 {
		writeMeshJSONError(w, http.StatusBadRequest, "invalid remote switch request body")
		return
	}
	var req remoteSwitchRequest
	if unmarshalErr := json.Unmarshal(rawBody, &req); unmarshalErr != nil {
		writeMeshJSONError(w, http.StatusBadRequest, "invalid remote switch request json")
		return
	}
	if strings.TrimSpace(req.Group) == "" || strings.TrimSpace(req.Target) == "" {
		writeMeshJSONError(w, http.StatusBadRequest, "group and target are required")
		return
	}

	// Step 1: Apply switch on remote node with automatic rollback timer.
	applyStatus, applyBody, _, err := doRemoteHTTP(r.Context(), client, http.MethodPost, "/remote/apply", rawBody)
	if err != nil {
		ep.logWarn("remote switch apply failed",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodPost,
			"path", "/remote/apply",
			"status", http.StatusBadGateway,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	if applyStatus < http.StatusOK || applyStatus >= http.StatusMultipleChoices {
		msg := extractRemoteErrorMessage(applyBody)
		ep.logWarn("remote switch apply rejected",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodPost,
			"path", "/remote/apply",
			"status", applyStatus,
			logging.KeyErr, msg,
		)
		writeMeshJSONError(w, applyStatus, msg)
		return
	}

	var applyRes remoteApplyResponse
	if err := json.Unmarshal(applyBody, &applyRes); err != nil {
		writeMeshJSONError(w, http.StatusBadGateway, "invalid response from remote apply")
		return
	}
	if !applyRes.Applied || !applyRes.Switched {
		ep.logInfo("remote switch not applied",
			logging.KeyEvent, "mesh_remote_request_proxied",
			"node", nodeName,
			"method", http.MethodPost,
			"path", "/switch",
			"switched", false,
			"duration_ms", time.Since(startedAt).Milliseconds(),
		)
		writeMeshJSONOK(w, map[string]any{
			"switched":  false,
			"confirmed": false,
			"group":     applyRes.Group,
			"previous":  applyRes.Previous,
			"target":    applyRes.Target,
			"reason":    logging.RedactURI(applyRes.Reason),
		})
		return
	}

	if applyRes.CommitID == "" {
		writeMeshJSONOK(w, map[string]any{
			"switched":  true,
			"confirmed": true,
			"group":     applyRes.Group,
			"previous":  applyRes.Previous,
			"target":    applyRes.Target,
			"prewarmed": applyRes.Prewarmed,
			"forced":    applyRes.Forced,
		})
		return
	}

	// Step 2: Verify remote node remains reachable after switch.
	probeStatus, probeBody, _, probeErr := doRemoteHTTP(r.Context(), client, http.MethodGet, "/status", nil)
	if probeErr != nil || probeStatus < http.StatusOK || probeStatus >= http.StatusMultipleChoices {
		errDetail := "status probe failed"
		if probeErr != nil {
			errDetail = logging.RedactURI(probeErr.Error())
		} else if msg := extractRemoteErrorMessage(probeBody); msg != "" {
			errDetail = msg
		}
		ep.logWarn("remote reachability probe failed after apply; awaiting remote auto-rollback",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodGet,
			"path", "/status",
			"commit_id", applyRes.CommitID,
			logging.KeyErr, errDetail,
		)
		const msg = "remote node unreachable after switch; automatic rollback will restore previous state"
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(http.StatusBadGateway)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"code":        meshErrCodeRemoteRolledBack,
			"message":     msg,
			"error":       msg,
			"rolled_back": true,
			"commit_id":   applyRes.CommitID,
		})
		return
	}

	// Step 3: Confirm switch so remote cancels its 60s rollback timer.
	confirmPayload, _ := json.Marshal(remoteConfirmRequest{CommitID: applyRes.CommitID})
	confirmStatus, confirmBody, _, confirmErr := doRemoteHTTP(r.Context(), client, http.MethodPost, "/remote/confirm", confirmPayload)
	if confirmErr != nil || confirmStatus < http.StatusOK || confirmStatus >= http.StatusMultipleChoices {
		errDetail := "confirm failed"
		if confirmErr != nil {
			errDetail = logging.RedactURI(confirmErr.Error())
		} else if msg := extractRemoteErrorMessage(confirmBody); msg != "" {
			errDetail = msg
		}
		ep.logWarn("remote switch confirm failed; remote will auto-rollback",
			logging.KeyEvent, "mesh_remote_request_failed",
			"node", nodeName,
			"method", http.MethodPost,
			"path", "/remote/confirm",
			"commit_id", applyRes.CommitID,
			logging.KeyErr, errDetail,
		)
		const msg = "remote switch confirmation failed; automatic rollback will restore previous state"
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(http.StatusBadGateway)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"code":        meshErrCodeRemoteRolledBack,
			"message":     msg,
			"error":       msg,
			"rolled_back": true,
			"commit_id":   applyRes.CommitID,
		})
		return
	}

	ep.logInfo("completed remote transactional switch",
		logging.KeyEvent, "mesh_remote_request_proxied",
		"node", nodeName,
		"method", http.MethodPost,
		"path", "/switch",
		"commit_id", applyRes.CommitID,
		"group", applyRes.Group,
		"target", applyRes.Target,
		"duration_ms", time.Since(startedAt).Milliseconds(),
	)
	writeMeshJSONOK(w, map[string]any{
		"switched":  true,
		"confirmed": true,
		"commit_id": applyRes.CommitID,
		"group":     applyRes.Group,
		"previous":  applyRes.Previous,
		"target":    applyRes.Target,
		"prewarmed": applyRes.Prewarmed,
		"forced":    applyRes.Forced,
	})
}

func doRemoteHTTP(ctx context.Context, client *http.Client, method, remotePath string, payload []byte) (int, []byte, string, error) {
	var bodyReader io.Reader
	if len(payload) > 0 {
		bodyReader = bytes.NewReader(payload)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://mesh.remote"+remotePath, bodyReader) //nolint:gosec // G704: dials strictly over encrypted mesh.HTTP(nodeID) stream to allowlisted path
	if err != nil {
		return 0, nil, "", err
	}
	if len(payload) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req) //nolint:gosec // G704: client transport is bound to authenticated mesh peer stream
	if err != nil {
		return 0, nil, "", err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, remoteMaxResponseBytes+1))
	if err != nil {
		return 0, nil, "", err
	}
	if len(body) > remoteMaxResponseBytes {
		return 0, nil, "", errors.New("remote response exceeds size limit")
	}
	return resp.StatusCode, body, resp.Header.Get("Content-Type"), nil
}

func extractRemoteErrorMessage(body []byte) string {
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return "remote management request failed"
	}
	var doc struct {
		Message string `json:"message"`
		Error   string `json:"error"`
	}
	if err := json.Unmarshal(trimmed, &doc); err == nil {
		if msg := strings.TrimSpace(doc.Message); msg != "" {
			return logging.RedactURI(msg)
		}
		if msg := strings.TrimSpace(doc.Error); msg != "" {
			return logging.RedactURI(msg)
		}
	}
	text := logging.RedactURI(string(trimmed))
	if len(text) > 256 {
		return text[:256]
	}
	return text
}
