package tsubasa

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"

	"github.com/AFK-in-RL/tsubasa/mesh"
	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing-box/adapter"

	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	maxMeshControlBodyBytes = 64 << 10

	meshErrCodeInvalidNodeName   = "invalid_node_name"
	meshErrCodeNameConflict      = "name_conflict"
	meshErrCodeAlreadyJoined     = "already_joined"
	meshErrCodeNotJoined         = "not_joined"
	meshErrCodeNetworkNotFound   = "network_not_found"
	meshErrCodeInvalidJoinLine   = "invalid_join_line"
	meshErrCodeMeshNotConfigured = "mesh_not_configured"
	meshErrCodeOwnerKeyRequired  = "owner_key_required"
	meshErrCodeInvalidRequest    = "invalid_request"
	meshErrCodeIOError           = "io_error"
	meshErrCodeMethodNotAllowed  = "method_not_allowed"
	meshErrCodeNotFound          = "not_found"
	meshErrCodeForbidden         = "forbidden"
	meshErrCodeConflict          = "conflict"
	meshErrCodeUpstreamFailed    = "upstream_failed"
	meshErrCodeRemoteRolledBack  = "remote_rolled_back"
)

type meshAPIErrorResponse struct {
	Code       string `json:"code"`
	Message    string `json:"message"`
	Suggestion string `json:"suggestion,omitempty"`
}

type meshCreateRequest struct {
	Name string `json:"name,omitempty"`
	Can  string `json:"can,omitempty"`
}

type meshJoinRequest struct {
	Line string `json:"line"`
	Name string `json:"name,omitempty"`
}

type meshInviteRequest struct {
	Can      string   `json:"can,omitempty"`
	At       []string `json:"at,omitempty"`
	OwnerKey string   `json:"owner_key,omitempty"`
}

type meshGivenInput struct {
	Of   string `json:"of"`
	What string `json:"what"`
}

type meshShareRequest struct {
	Targets  []string         `json:"targets,omitempty"`
	Only     []meshGivenInput `json:"only,omitempty"`
	OwnerKey string           `json:"owner_key,omitempty"`
}

type meshChangeRequest struct {
	Who      string           `json:"who"`
	Name     string           `json:"name,omitempty"`
	Can      string           `json:"can,omitempty"`
	Behind   []string         `json:"behind,omitempty"`
	At       []string         `json:"at,omitempty"`
	Only     []meshGivenInput `json:"only,omitempty"`
	OwnerKey string           `json:"owner_key,omitempty"`
}

type meshRevokeRequest struct {
	Who      string   `json:"who"`
	Stay     []string `json:"stay,omitempty"`
	OwnerKey string   `json:"owner_key,omitempty"`
	DryRun   bool     `json:"dry_run,omitempty"`
}

type meshLeaveRequest struct {
	ID string `json:"id,omitempty"`
}

type meshExitSummary struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	Network       string `json:"network"`
	RelayEligible bool   `json:"relay_eligible"`
}

func MeshControlHandler(endpoints adapter.EndpointManager) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rel := strings.TrimPrefix(r.URL.Path, MeshControlPrefix)
		rel = strings.Trim(rel, "/")

		ep := resolveMeshEndpoint(endpoints, r.URL.Query().Get("endpoint"))
		if rel == "status" {
			handleMeshStatus(w, r, ep)
			return
		}
		if ep == nil {
			writeMeshCodedError(w, http.StatusServiceUnavailable, meshErrCodeMeshNotConfigured, "tsubasa-mesh endpoint is not configured", "")
			return
		}

		switch {
		case rel == "create":
			//nolint:contextcheck // mesh instance lifecycle is bound to endpoint lifecycleCtx, not the HTTP request ctx
			handleMeshCreate(w, r, ep)
		case rel == "join":
			//nolint:contextcheck // mesh instance lifecycle is bound to endpoint lifecycleCtx, not the HTTP request ctx
			handleMeshJoin(w, r, ep)
		case rel == "invite":
			handleMeshInvite(w, r, ep)
		case rel == "share":
			handleMeshShare(w, r, ep)
		case rel == "change":
			handleMeshChange(w, r, ep)
		case rel == "revoke":
			handleMeshRevoke(w, r, ep)
		case rel == "leave":
			handleMeshLeave(w, r, ep)
		case strings.HasPrefix(rel, "nodes/") && strings.HasSuffix(rel, "/things"):
			rawName := strings.TrimSuffix(strings.TrimPrefix(rel, "nodes/"), "/things")
			nodeName, err := url.PathUnescape(rawName)
			if err != nil || strings.TrimSpace(nodeName) == "" || strings.Contains(nodeName, "/") {
				writeMeshCodedError(w, http.StatusBadRequest, meshErrCodeInvalidNodeName, "invalid mesh node name", profile.NormalizeMeshNodeName(nodeName, profile.DefaultMeshNodeName))
				return
			}
			handleMeshNodeThings(w, r, ep, nodeName)
		case strings.HasPrefix(rel, "remote/"):
			handleMeshRemote(w, r, ep, strings.TrimPrefix(rel, "remote/"))
		default:
			writeMeshJSONError(w, http.StatusNotFound, "unknown mesh control endpoint")
		}
	})
}

func resolveMeshEndpoint(endpoints adapter.EndpointManager, requestedTag string) *MeshEndpoint {
	if endpoints == nil {
		return nil
	}
	if tag := strings.TrimSpace(requestedTag); tag != "" {
		if raw, loaded := endpoints.Get(tag); loaded {
			if ep, ok := raw.(*MeshEndpoint); ok {
				return ep
			}
		}
		return nil
	}
	for _, raw := range endpoints.Endpoints() {
		if ep, ok := raw.(*MeshEndpoint); ok {
			return ep
		}
	}
	return nil
}

func handleMeshStatus(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if ep == nil {
		writeMeshJSONOK(w, map[string]any{
			"configured":          false,
			"running":             false,
			"provider_mode":       false,
			"allow_remote_manage": false,
			"low_memory":          isLowMemoryMode(),
			"enable_dht":          false,
			"shares":              []any{},
			"exits":               []meshExitSummary{},
		})
		return
	}

	snap := ep.routeSnap.Load()
	var (
		primaryView map[string]any
		shareViews  = make([]map[string]any, 0)
		exits       = make([]meshExitSummary, 0)
	)
	if snap != nil {
		for _, inst := range snap.instances {
			view, instExits := buildMeshInstanceStatusView(inst)
			exits = append(exits, instExits...)
			if inst.isShare {
				shareViews = append(shareViews, view)
			} else {
				primaryView = view
			}
		}
	}

	writeMeshJSONOK(w, map[string]any{
		"configured":          true,
		"endpoint":            ep.Tag(),
		"running":             primaryView != nil || len(shareViews) > 0,
		"provider_mode":       ep.providerEnabled(),
		"allow_remote_manage": ep.allowRemoteManage,
		"low_memory":          ep.lowMemory,
		"enable_dht":          ep.enableDHT,
		"primary":             primaryView,
		"shares":              shareViews,
		"exits":               exits,
	})
}

func buildMeshInstanceStatusView(inst *meshInstance) (map[string]any, []meshExitSummary) {
	st := inst.mesh.State()
	exits := make([]meshExitSummary, 0)
	for _, n := range st.Nodes {
		if n.ID == st.Self {
			continue
		}
		if n.Cert.Can&(mesh.Exit|mesh.Revoked|mesh.Invited) == mesh.Exit && inst.mesh.MayLeaveBy(n.ID) {
			exits = append(exits, meshExitSummary{
				ID:            n.ID.String(),
				Name:          n.Cert.Name,
				Network:       inst.id,
				RelayEligible: n.Cert.Can&mesh.Relay != 0,
			})
		}
	}
	return buildMeshStateStatusView(inst.id, inst.isShare, st, exits), exits
}

func buildMeshStateStatusView(id string, isShare bool, st relay.MeshState, exits []meshExitSummary) map[string]any {
	view := st.View()
	view["id"] = id
	view["is_share"] = isShare
	view["in"] = st.In
	view["late"] = st.Late

	hasPublicAnchor, canManage, pendingPeerCount := summarizeMeshStateDiagnostics(st)
	view["has_public_anchor"] = hasPublicAnchor
	view["can_manage"] = canManage
	view["pending_peer_count"] = pendingPeerCount

	inside := make([]string, 0, len(st.Inside))
	for _, pfx := range st.Inside {
		inside = append(inside, pfx.String())
	}
	view["inside"] = inside

	revokedByID := make(map[string]bool, len(st.Nodes))
	for _, n := range st.Nodes {
		if n.ID == st.Self {
			view["self_name"] = n.Cert.Name
		}
		revokedByID[n.ID.String()] = n.Cert.Can&mesh.Revoked != 0
	}
	if rawNodes, ok := view["nodes"].([]map[string]any); ok {
		for _, item := range rawNodes {
			if nodeID, ok := item["id"].(string); ok {
				item["revoked"] = revokedByID[nodeID]
			}
		}
	}

	if exits == nil {
		exits = make([]meshExitSummary, 0)
	}
	view["exits"] = exits
	return view
}

// summarizeMeshStateDiagnostics computes read-only status diagnostics from MeshState.
// Upstream mesh/order.go (Map.signs) requires st.In && self.Can&mesh.Admit != 0 to issue
// invitations or mutate peer certificates without supplying the network owner key.
func summarizeMeshStateDiagnostics(st relay.MeshState) (hasPublicAnchor, canManage bool, pendingPeerCount int) {
	for _, n := range st.Nodes {
		active := n.Cert.Can&(mesh.Revoked|mesh.Invited) == 0
		if active && len(n.Cert.At) > 0 {
			hasPublicAnchor = true
		}
		if n.ID == st.Self {
			if st.In && n.Cert.Can&(mesh.Admit|mesh.Revoked|mesh.Invited) == mesh.Admit {
				canManage = true
			}
			continue
		}
		if active && (strings.TrimSpace(n.Cert.Name) == "" || !n.In.IsValid()) {
			pendingPeerCount++
		}
	}
	return hasPublicAnchor, canManage, pendingPeerCount
}

func handleMeshCreate(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshCreateRequest
	if err := decodeMeshJSONBody(r.Body, &req, true); err != nil {
		writeMeshJSONError(w, http.StatusBadRequest, err.Error())
		return
	}
	ownerKey, networkID, nodeName, selfID, err := ep.CreateNetwork(req.Name, req.Can)
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh network create failed",
			logging.KeyEvent, "mesh_network_create_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.logInfo("mesh network created",
		logging.KeyEvent, "mesh_network_created",
		"network", networkID,
		"name", nodeName,
		"self", selfID,
	)
	writeMeshJSONOK(w, map[string]any{
		"owner_key": ownerKey,
		"network":   networkID,
		"name":      nodeName,
		"self":      selfID,
	})
}

func handleMeshJoin(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshJoinRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		ep.logWarn("mesh network join rejected: invalid body",
			logging.KeyEvent, "mesh_network_join_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh join request")
		return
	}
	kind, id, nodeName, err := ep.Join(req.Line, req.Name)
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh network join failed",
			logging.KeyEvent, "mesh_network_join_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.logInfo("mesh network joined",
		logging.KeyEvent, "mesh_network_joined",
		"kind", kind,
		"id", id,
		"name", nodeName,
	)
	writeMeshJSONOK(w, map[string]any{
		"kind": kind,
		"id":   id,
		"name": nodeName,
	})
}

func handleMeshInvite(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshInviteRequest
	if err := decodeMeshJSONBody(r.Body, &req, true); err != nil {
		ep.logWarn("mesh invite rejected: invalid body",
			logging.KeyEvent, "mesh_invite_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh invite request")
		return
	}
	inst, err := ep.primaryInstance()
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh invite failed",
			logging.KeyEvent, "mesh_invite_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ans, err := inst.mesh.Do(mesh.Ask{
		Do:  "invite",
		Can: strings.TrimSpace(req.Can),
		At:  req.At,
		Key: strings.TrimSpace(req.OwnerKey),
	})
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh invite failed",
			logging.KeyEvent, "mesh_invite_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.refreshRouteSnapshot()
	ep.logInfo("mesh invite issued",
		logging.KeyEvent, "mesh_invite_issued",
		"can", strings.TrimSpace(req.Can),
	)
	writeMeshJSONOK(w, map[string]any{
		"line": ans.Line,
	})
}

func handleMeshShare(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshShareRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		ep.logWarn("mesh share rejected: invalid body",
			logging.KeyEvent, "mesh_share_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh share request")
		return
	}
	inst, err := ep.primaryInstance()
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh share failed",
			logging.KeyEvent, "mesh_share_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	only, err := buildMeshGivenList(req.Targets, req.Only)
	if err != nil {
		ep.logWarn("mesh share failed: invalid targets",
			logging.KeyEvent, "mesh_share_failed",
			"status", http.StatusBadRequest,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshCodedError(w, http.StatusBadRequest, meshErrCodeInvalidRequest, err.Error(), "")
		return
	}
	if len(only) == 0 {
		ep.logWarn("mesh share rejected: no targets",
			logging.KeyEvent, "mesh_share_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshCodedError(w, http.StatusBadRequest, meshErrCodeInvalidRequest, "at least one share target is required", "")
		return
	}
	ans, err := inst.mesh.Do(mesh.Ask{
		Do:   "share",
		Only: only,
		Key:  strings.TrimSpace(req.OwnerKey),
	})
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh share failed",
			logging.KeyEvent, "mesh_share_failed",
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.refreshRouteSnapshot()
	ep.logInfo("mesh share issued",
		logging.KeyEvent, "mesh_share_issued",
		"grant_count", len(only),
	)
	writeMeshJSONOK(w, map[string]any{
		"line": ans.Line,
	})
}

func handleMeshChange(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshChangeRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		ep.logWarn("mesh node change rejected: invalid body",
			logging.KeyEvent, "mesh_node_change_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh change request")
		return
	}
	who := strings.TrimSpace(req.Who)
	if who == "" {
		writeMeshCodedError(w, http.StatusBadRequest, meshErrCodeInvalidRequest, "who is required", "")
		return
	}
	trimmedName := strings.TrimSpace(req.Name)
	if trimmedName != "" {
		if err := profile.ValidateMeshNodeName(trimmedName); err != nil {
			invalidErr := newInvalidMeshNodeNameError(trimmedName)
			status, code, msg, suggestion := classifyMeshError(invalidErr)
			ep.logWarn("mesh node change rejected: invalid name",
				logging.KeyEvent, "mesh_node_change_failed",
				"who", who,
				"status", status,
				"code", code,
				logging.KeyErr, logging.RedactURI(msg),
			)
			writeMeshCodedError(w, status, code, msg, suggestion)
			return
		}
	}
	inst, err := ep.primaryInstance()
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh node change failed",
			logging.KeyEvent, "mesh_node_change_failed",
			"who", who,
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	var only []mesh.Given
	if req.Only != nil {
		only = make([]mesh.Given, 0, len(req.Only))
		for _, g := range req.Only {
			only = append(only, mesh.Given{Of: strings.TrimSpace(g.Of), What: strings.TrimSpace(g.What)})
		}
	}
	_, err = inst.mesh.Do(mesh.Ask{
		Do:     "change",
		Who:    who,
		Name:   trimmedName,
		Can:    strings.TrimSpace(req.Can),
		Behind: req.Behind,
		At:     req.At,
		Only:   only,
		Key:    strings.TrimSpace(req.OwnerKey),
	})
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh node change failed",
			logging.KeyEvent, "mesh_node_change_failed",
			"who", who,
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.refreshRouteSnapshot()
	ep.logInfo("mesh node changed",
		logging.KeyEvent, "mesh_node_changed",
		"who", who,
		"name", trimmedName,
		"can", strings.TrimSpace(req.Can),
	)
	writeMeshJSONOK(w, map[string]any{"ok": true})
}

func handleMeshRevoke(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshRevokeRequest
	if err := decodeMeshJSONBody(r.Body, &req, false); err != nil {
		ep.logWarn("mesh revoke rejected: invalid body",
			logging.KeyEvent, "mesh_revoke_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh revoke request")
		return
	}
	who := strings.TrimSpace(req.Who)
	if who == "" {
		writeMeshJSONError(w, http.StatusBadRequest, "who is required")
		return
	}
	inst, err := ep.primaryInstance()
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh revoke failed",
			logging.KeyEvent, "mesh_revoke_failed",
			"who", who,
			"dry_run", req.DryRun,
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	action := "out"
	if req.DryRun {
		action = "with"
	}
	ans, err := inst.mesh.Do(mesh.Ask{
		Do:   action,
		Who:  who,
		Stay: req.Stay,
		Key:  strings.TrimSpace(req.OwnerKey),
	})
	if err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh revoke failed",
			logging.KeyEvent, "mesh_revoke_failed",
			"who", who,
			"dry_run", req.DryRun,
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.refreshRouteSnapshot()
	ep.logInfo("mesh revoke completed",
		logging.KeyEvent, "mesh_revoked",
		"who", who,
		"dry_run", req.DryRun,
		"affected_count", len(ans.With),
	)
	writeMeshJSONOK(w, map[string]any{
		"ok":   true,
		"with": ans.With,
	})
}

func handleMeshLeave(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var req meshLeaveRequest
	if err := decodeMeshJSONBody(r.Body, &req, true); err != nil {
		ep.logWarn("mesh leave rejected: invalid body",
			logging.KeyEvent, "mesh_leave_failed",
			"status", http.StatusBadRequest,
		)
		writeMeshJSONError(w, http.StatusBadRequest, "invalid mesh leave request")
		return
	}
	targetID := strings.TrimSpace(req.ID)
	if targetID == "" {
		targetID = meshPrimaryDirName
	}
	if err := ep.Leave(targetID); err != nil {
		status, code, msg, suggestion := classifyMeshError(err)
		ep.logWarn("mesh leave failed",
			logging.KeyEvent, "mesh_leave_failed",
			"id", targetID,
			"status", status,
			"code", code,
			logging.KeyErr, logging.RedactURI(msg),
		)
		writeMeshCodedError(w, status, code, msg, suggestion)
		return
	}
	ep.logInfo("mesh network left",
		logging.KeyEvent, "mesh_left",
		"id", targetID,
	)
	writeMeshJSONOK(w, map[string]any{
		"ok": true,
		"id": targetID,
	})
}

func handleMeshNodeThings(w http.ResponseWriter, r *http.Request, ep *MeshEndpoint, nodeName string) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		writeMeshJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	inst, nodeID, err := ep.findNodeInInstances(nodeName, r.URL.Query().Get("network"))
	if err != nil {
		code := meshErrCodeNetworkNotFound
		if errors.Is(err, errMeshNotJoined) {
			code = meshErrCodeNotJoined
		}
		ep.logWarn("mesh node things query failed: node not found",
			logging.KeyEvent, "mesh_things_query_failed",
			"node", nodeName,
			"status", http.StatusNotFound,
			"code", code,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshCodedError(w, http.StatusNotFound, code, err.Error(), "")
		return
	}
	if nodeID == inst.mesh.State().Self && !ep.providerEnabled() {
		ep.logInfo("mesh node things queried",
			logging.KeyEvent, "mesh_things_queried",
			"node", nodeName,
			"self", true,
			"count", 0,
		)
		writeMeshJSONOK(w, map[string]any{
			"node":   nodeName,
			"things": []any{},
		})
		return
	}
	things, err := inst.mesh.ThingsOf(r.Context(), nodeID)
	if err != nil {
		ep.logWarn("mesh node things query failed",
			logging.KeyEvent, "mesh_things_query_failed",
			"node", nodeName,
			"status", http.StatusBadGateway,
			logging.KeyErr, logging.RedactURI(err.Error()),
		)
		writeMeshJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	ep.logInfo("mesh node things queried",
		logging.KeyEvent, "mesh_things_queried",
		"node", nodeName,
		"count", len(things),
	)
	if things == nil {
		writeMeshJSONOK(w, map[string]any{
			"node":   nodeName,
			"things": []any{},
		})
		return
	}
	writeMeshJSONOK(w, map[string]any{
		"node":   nodeName,
		"things": things,
	})
}

func buildMeshGivenList(targets []string, structured []meshGivenInput) ([]mesh.Given, error) {
	out := make([]mesh.Given, 0, len(targets)+len(structured))
	for _, raw := range targets {
		g, err := parseMeshShareTarget(raw)
		if err != nil {
			return nil, err
		}
		out = append(out, g)
	}
	for _, s := range structured {
		of := strings.TrimSpace(s.Of)
		what := strings.TrimSpace(s.What)
		if of == "" || what == "" {
			return nil, errors.New("share grant requires non-empty of and what")
		}
		out = append(out, mesh.Given{Of: of, What: what})
	}
	return out, nil
}

func parseMeshShareTarget(raw string) (mesh.Given, error) {
	trimmed := strings.TrimSpace(raw)
	of, rest, ok := strings.Cut(trimmed, ":")
	if !ok || strings.TrimSpace(of) == "" || strings.TrimSpace(rest) == "" {
		return mesh.Given{}, fmt.Errorf("invalid share target %q (expected node:port or node:*)", raw)
	}
	of = strings.TrimSpace(of)
	rest = strings.TrimSpace(rest)
	switch {
	case rest == mesh.Anywhere:
		return mesh.Given{Of: of, What: mesh.Anywhere}, nil
	case strings.HasPrefix(rest, "udp:"):
		afterUDP := strings.TrimPrefix(rest, "udp:")
		if !strings.Contains(afterUDP, ":") {
			return mesh.Given{Of: of, What: "udp::" + afterUDP}, nil
		}
		return mesh.Given{Of: of, What: rest}, nil
	case strings.Contains(rest, ":"):
		return mesh.Given{Of: of, What: rest}, nil
	default:
		return mesh.Given{Of: of, What: ":" + rest}, nil
	}
}

func decodeMeshJSONBody(body io.Reader, dst any, allowEmpty bool) error {
	if body == nil {
		if allowEmpty {
			return nil
		}
		return errors.New("request body is required")
	}
	raw, err := io.ReadAll(io.LimitReader(body, maxMeshControlBodyBytes+1))
	if err != nil {
		return errors.New("read request body failed")
	}
	if len(raw) > maxMeshControlBodyBytes {
		return errors.New("request body too large")
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		if allowEmpty {
			return nil
		}
		return errors.New("request body is required")
	}
	if err := json.Unmarshal(raw, dst); err != nil {
		return errors.New("invalid JSON request body")
	}
	return nil
}

func writeMeshJSONOK(w http.ResponseWriter, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeMeshJSONError(w http.ResponseWriter, status int, message string) {
	writeMeshCodedError(w, status, defaultMeshErrorCode(status), message, "")
}

func writeMeshCodedError(w http.ResponseWriter, status int, code, message, suggestion string) {
	if code == "" {
		code = defaultMeshErrorCode(status)
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(meshAPIErrorResponse{
		Code:       code,
		Message:    logging.RedactURI(message),
		Suggestion: suggestion,
	})
}

func defaultMeshErrorCode(status int) string {
	switch status {
	case http.StatusBadRequest:
		return meshErrCodeInvalidRequest
	case http.StatusForbidden:
		return meshErrCodeForbidden
	case http.StatusNotFound:
		return meshErrCodeNotFound
	case http.StatusMethodNotAllowed:
		return meshErrCodeMethodNotAllowed
	case http.StatusConflict:
		return meshErrCodeConflict
	case http.StatusBadGateway:
		return meshErrCodeUpstreamFailed
	case http.StatusServiceUnavailable:
		return meshErrCodeMeshNotConfigured
	case http.StatusInternalServerError:
		return meshErrCodeIOError
	default:
		return meshErrCodeInvalidRequest
	}
}

func classifyMeshError(err error) (status int, code, message, suggestion string) {
	if err == nil {
		return http.StatusOK, "", "", ""
	}
	if invalidNameErr, ok := errors.AsType[*invalidMeshNodeNameError](err); ok {
		return http.StatusBadRequest, meshErrCodeInvalidNodeName, invalidNameErr.Error(), invalidNameErr.suggestion
	}
	switch {
	case errors.Is(err, mesh.ErrName):
		return http.StatusConflict, meshErrCodeNameConflict, err.Error(), ""
	case errors.Is(err, errMeshAlreadyJoined):
		return http.StatusConflict, meshErrCodeAlreadyJoined, err.Error(), ""
	case errors.Is(err, errMeshNotJoined):
		return http.StatusNotFound, meshErrCodeNotJoined, err.Error(), ""
	case errors.Is(err, errMeshNetworkNotFound):
		return http.StatusNotFound, meshErrCodeNetworkNotFound, err.Error(), ""
	case errors.Is(err, errMeshInvalidJoinLine), errors.Is(err, errMeshInvalidShareLine):
		return http.StatusBadRequest, meshErrCodeInvalidJoinLine, err.Error(), ""
	case errors.Is(err, net.ErrClosed):
		return http.StatusServiceUnavailable, meshErrCodeMeshNotConfigured, "tsubasa-mesh endpoint is closed", ""
	case errors.Is(err, errMeshIO), isMeshIOError(err):
		return http.StatusInternalServerError, meshErrCodeIOError, err.Error(), ""
	}
	msg := err.Error()
	if isMeshOwnerKeyError(msg) {
		return http.StatusBadRequest, meshErrCodeOwnerKeyRequired, msg, ""
	}
	if strings.Contains(msg, "the network has no machine") {
		return http.StatusNotFound, meshErrCodeNetworkNotFound, msg, ""
	}
	return http.StatusBadRequest, meshErrCodeInvalidRequest, msg, ""
}

func isMeshOwnerKeyError(msg string) bool {
	return strings.Contains(msg, "came before this machine") ||
		strings.Contains(msg, "for one that came before it to say") ||
		strings.Contains(msg, "may not say who is in the network") ||
		strings.Contains(msg, "another network's key") ||
		strings.Contains(msg, `begins with "tsubasa-owner`) ||
		strings.Contains(msg, "network's key is cut short")
}
