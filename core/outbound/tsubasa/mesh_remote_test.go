package tsubasa

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/profile"
)

func startMeshRemoteTestInstance(t *testing.T, allowRemoteManage bool) (*engine.Instance, *MeshEndpoint) {
	t.Helper()
	cfg := fmt.Sprintf(`{
		"log": {"disabled": true},
		"endpoints": [{
			"type": "tsubasa-mesh",
			"tag": "mesh",
			"state_dir": %q,
			"enable_dht": false,
			"allow_remote_manage": %t
		}],
		"outbounds": [
			{"type": "direct", "tag": "direct"},
			{"type": "block", "tag": "block"},
			{"type": "selector", "tag": "默认出口", "outbounds": ["direct", "block"], "default": "direct"}
		],
		"route": {"final": "默认出口"},
		"experimental": {"clash_api": {"default_mode": "Rule"}}
	}`, t.TempDir(), allowRemoteManage)

	inst, err := engine.New(context.Background(), engine.Options{
		ConfigJSON:           []byte(cfg),
		WorkingDir:           t.TempDir(),
		TempDir:              t.TempDir(),
		ExtraOutboundPlugins: []engine.OutboundPlugin{Plugin()},
	})
	require.NoError(t, err)
	require.NoError(t, inst.Start())
	t.Cleanup(func() { _ = inst.Close() })

	rawEP, loaded := inst.Box().Endpoint().Get(profile.MeshEndpointTag)
	require.True(t, loaded)
	return inst, rawEP.(*MeshEndpoint)
}

func reserveFreeLoopbackUDPPortInternal(t *testing.T) int {
	t.Helper()
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	require.NoError(t, err)
	port := pc.LocalAddr().(*net.UDPAddr).Port
	require.NoError(t, pc.Close())
	return port
}

func doControlHTTP(t *testing.T, inst *engine.Instance, method, path string, body any) (int, []byte) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		require.NoError(t, json.NewEncoder(&buf).Encode(body))
	}
	req := httptest.NewRequest(method, path, &buf)
	if secret := inst.ControlAPISecret(); secret != "" {
		req.Header.Set("Authorization", "Bearer "+secret)
	}
	rec := httptest.NewRecorder()
	inst.ControlAPIHandler().ServeHTTP(rec, req)
	return rec.Code, rec.Body.Bytes()
}

func pairTwoMeshInstancesForRemote(t *testing.T, adminInst *engine.Instance, targetInst *engine.Instance) {
	t.Helper()

	code, rawCreate := doControlHTTP(t, adminInst, http.MethodPost, "/tsubasax/mesh/create", map[string]any{
		"name": "admin-node",
		"can":  "own,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawCreate))
	var createResp struct {
		OwnerKey string `json:"owner_key"`
	}
	require.NoError(t, json.Unmarshal(rawCreate, &createResp))

	portA := reserveFreeLoopbackUDPPortInternal(t)
	code, rawChange := doControlHTTP(t, adminInst, http.MethodPost, "/tsubasax/mesh/change", map[string]any{
		"who":       "admin-node",
		"owner_key": createResp.OwnerKey,
		"at":        []string{fmt.Sprintf("127.0.0.1:%d", portA)},
	})
	require.Equal(t, http.StatusOK, code, string(rawChange))

	code, rawInvite := doControlHTTP(t, adminInst, http.MethodPost, "/tsubasax/mesh/invite", map[string]any{
		"owner_key": createResp.OwnerKey,
		"can":       "open,relay",
	})
	require.Equal(t, http.StatusOK, code, string(rawInvite))
	var inv struct {
		Line string `json:"line"`
	}
	require.NoError(t, json.Unmarshal(rawInvite, &inv))

	code, rawJoin := doControlHTTP(t, targetInst, http.MethodPost, "/tsubasax/mesh/join", map[string]any{
		"line": inv.Line,
		"name": "managed-node",
	})
	require.Equal(t, http.StatusOK, code, string(rawJoin))

	require.Eventually(t, func() bool {
		c1, b1 := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/status", nil)
		c2, b2 := doControlHTTP(t, targetInst, http.MethodGet, "/tsubasax/mesh/status", nil)
		return c1 == http.StatusOK && c2 == http.StatusOK &&
			bytes.Contains(b1, []byte(`"managed-node"`)) &&
			bytes.Contains(b2, []byte(`"admin-node"`))
	}, 15*time.Second, 100*time.Millisecond)
}

func TestMeshRemoteManageDeniedByDefault(t *testing.T) {
	adminInst, _ := startMeshRemoteTestInstance(t, false)
	targetInst, targetEP := startMeshRemoteTestInstance(t, false)

	pairTwoMeshInstancesForRemote(t, adminInst, targetInst)

	// Even though admin-node holds full owner/manage cert, target defaults to allow_remote_manage=false -> 403.
	code, body := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/remote/managed-node/status", nil)
	assert.Equal(t, http.StatusForbidden, code, string(body))
	assert.Contains(t, string(body), "disabled")

	code, body = doControlHTTP(t, adminInst, http.MethodPost, "/tsubasax/mesh/remote/managed-node/switch", map[string]any{
		"group":  "默认出口",
		"target": "block",
	})
	assert.Equal(t, http.StatusForbidden, code, string(body))

	audit := targetEP.remote.snapshotAudit()
	require.NotEmpty(t, audit)
	assert.Equal(t, "mesh_remote_manage_denied", audit[0].Event)
}

func TestMeshRemoteManageObserveSwitchConfirmAndAutoRollback(t *testing.T) {
	adminInst, adminEP := startMeshRemoteTestInstance(t, false)
	targetInst, targetEP := startMeshRemoteTestInstance(t, true)

	// Use a short rollback window for deterministic millisecond-level rollback verification.
	targetEP.remote.mu.Lock()
	targetEP.remote.rollbackTimeout = 200 * time.Millisecond
	targetEP.remote.mu.Unlock()

	pairTwoMeshInstancesForRemote(t, adminInst, targetInst)

	// 1. Remote status, proxies, connections, and logs succeed (including mode and selected_default).
	code, statusBody := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/remote/managed-node/status", nil)
	require.Equal(t, http.StatusOK, code, string(statusBody))
	assert.Contains(t, string(statusBody), `"managed-node"`)
	assert.Contains(t, string(statusBody), `"allow_remote_manage":true`)
	assert.Contains(t, string(statusBody), `"mode":"Rule"`)
	assert.Contains(t, string(statusBody), `"selected_default":"direct"`)

	code, proxiesBody := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/remote/managed-node/proxies", nil)
	require.Equal(t, http.StatusOK, code, string(proxiesBody))
	assert.Contains(t, string(proxiesBody), `"默认出口"`)

	code, connsBody := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/remote/managed-node/connections", nil)
	require.Equal(t, http.StatusOK, code, string(connsBody))
	assert.Contains(t, string(connsBody), `"connections"`)

	// 2. Transactional switch (apply -> status probe -> confirm) persists on target without rolling back.
	code, switchBody := doControlHTTP(t, adminInst, http.MethodPost, "/tsubasax/mesh/remote/managed-node/switch", map[string]any{
		"group":   "默认出口",
		"target":  "block",
		"prewarm": true,
	})
	require.Equal(t, http.StatusOK, code, string(switchBody))
	var switchResp struct {
		Switched  bool   `json:"switched"`
		Confirmed bool   `json:"confirmed"`
		CommitID  string `json:"commit_id"`
		Previous  string `json:"previous"`
		Target    string `json:"target"`
	}
	require.NoError(t, json.Unmarshal(switchBody, &switchResp))
	assert.True(t, switchResp.Switched)
	assert.True(t, switchResp.Confirmed)
	assert.NotEmpty(t, switchResp.CommitID)
	assert.Equal(t, "direct", switchResp.Previous)
	assert.Equal(t, "block", switchResp.Target)

	// Wait past rollback timeout to ensure confirmed change stays committed.
	time.Sleep(300 * time.Millisecond)
	groups, err := targetInst.GroupsSnapshot()
	require.NoError(t, err)
	require.Len(t, groups, 1)
	assert.Equal(t, "block", groups[0].Now)

	// 3. Unconfirmed /remote/apply triggers automatic rollback back to "block" after rollbackTimeout.
	inst, targetNodeID, err := adminEP.findNodeInInstances("managed-node", "")
	require.NoError(t, err)
	remoteCli := adminEP.remote.getClient(inst, targetNodeID)

	applyPayload := []byte(`{"group":"默认出口","target":"direct","prewarm":true}`)
	applyStatus, applyBody, _, err := doRemoteHTTP(context.Background(), remoteCli, http.MethodPost, "/remote/apply", applyPayload)
	require.NoError(t, err)
	require.Equal(t, http.StatusOK, applyStatus, string(applyBody))
	var applyRes remoteApplyResponse
	require.NoError(t, json.Unmarshal(applyBody, &applyRes))
	require.True(t, applyRes.Applied)
	require.NotEmpty(t, applyRes.CommitID)

	// Immediately after apply, target switched to "direct".
	groups, err = targetInst.GroupsSnapshot()
	require.NoError(t, err)
	assert.Equal(t, "direct", groups[0].Now)

	// Without confirm, target automatically rolls back to "block" once rollbackTimeout elapses.
	require.Eventually(t, func() bool {
		g, gerr := targetInst.GroupsSnapshot()
		return gerr == nil && len(g) == 1 && g[0].Now == "block"
	}, 3*time.Second, 30*time.Millisecond)

	// Late confirm after rollback must return 404.
	confirmPayload, _ := json.Marshal(remoteConfirmRequest{CommitID: applyRes.CommitID})
	confirmStatus, _, _, err := doRemoteHTTP(context.Background(), remoteCli, http.MethodPost, "/remote/confirm", confirmPayload)
	require.NoError(t, err)
	assert.Equal(t, http.StatusNotFound, confirmStatus)

	// 4. Remote audit logs contain rollback event and redact secrets.
	targetEP.remote.recordAudit("test_redact", "secret txlan_SuperSecretKey123456 and tsubasa-owner:OwnerKey999")
	code, logsBody := doControlHTTP(t, adminInst, http.MethodGet, "/tsubasax/mesh/remote/managed-node/logs", nil)
	require.Equal(t, http.StatusOK, code, string(logsBody))
	assert.Contains(t, string(logsBody), "mesh_remote_rollback_triggered")
	assert.NotContains(t, string(logsBody), "SuperSecretKey123456")
	assert.NotContains(t, string(logsBody), "OwnerKey999")
	assert.Contains(t, string(logsBody), "txlan_[REDACTED]")
	assert.Contains(t, string(logsBody), "tsubasa-owner:[REDACTED]")
}
