package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

var (
	ErrFlowsUnsupported   = errors.New("tsubasa-tun control socket does not support GET /v1/flows (requires tsubasa-tun v313+)")
	ErrMeshMapUnsupported = errors.New("tsubasa-tun control socket does not support GET /v1/map (requires mesh enabled and tsubasa-tun v313.05+)")
)

type ControlFlow struct {
	User            string    `json:"user"`
	Kind            string    `json:"kind"`
	To              string    `json:"to"`
	BytesFromClient uint64    `json:"bytes_from_client"`
	BytesToClient   uint64    `json:"bytes_to_client"`
	Opened          time.Time `json:"opened,omitzero"`
}

type ControlMeshLink struct {
	To       string  `json:"to"`
	Name     string  `json:"name"`
	RTTMS    float64 `json:"rtt_ms"`
	Loss     float64 `json:"loss"`
	RateMbps float64 `json:"rate_mbps"`
	Via      bool    `json:"via"`
	By       string  `json:"by,omitempty"`
}

type ControlMeshGrant struct {
	Of   string `json:"of"`
	What string `json:"what"`
}

type ControlMeshNode struct {
	ID       string             `json:"id"`
	Name     string             `json:"name"`
	Can      string             `json:"can"`
	Rank     uint32             `json:"rank"`
	By       string             `json:"by,omitempty"`
	Inside   string             `json:"inside,omitempty"`
	Behind   []string           `json:"behind,omitempty"`
	SignedAt []string           `json:"signed_at,omitempty"`
	At       []string           `json:"at,omitempty"`
	Runs     string             `json:"runs,omitempty"`
	Said     uint32             `json:"said,omitempty"`
	Links    []ControlMeshLink  `json:"links,omitempty"`
	Guest    bool               `json:"guest,omitempty"`
	Only     []ControlMeshGrant `json:"only,omitempty"`
}

type ControlMeshInvitation struct {
	ID    string             `json:"id"`
	Can   string             `json:"can"`
	Until string             `json:"until,omitempty"`
	Guest bool               `json:"guest,omitempty"`
	Only  []ControlMeshGrant `json:"only,omitempty"`
}

type ControlMeshMap struct {
	Self          string                  `json:"self"`
	Digest        string                  `json:"digest"`
	Sent          uint64                  `json:"sent"`
	HandedOnBytes uint64                  `json:"handed_on_bytes"`
	Nodes         []ControlMeshNode       `json:"nodes"`
	Invitations   []ControlMeshInvitation `json:"invitations"`
}

// Flows queries GET /v1/flows on tsubasa-tun's local Unix control socket.
func (a *App) Flows(ctx context.Context) ([]ControlFlow, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return nil, err
	}
	sock := strings.TrimSpace(cfg.ControlSocket)
	if sock == "" || !fileExists(sock) {
		a.logger().Warn("control socket unavailable for flows query",
			logging.KeyEvent, "flows_query_failed",
			"control_socket", sock,
			"reason", "socket_unavailable",
		)
		return nil, errors.New("tsubasa control socket is unavailable")
	}
	a.logger().Info("querying active flows via tsubasa control socket",
		logging.KeyEvent, "flows_query_started",
		"control_socket", sock,
	)

	flows, err := fetchFlowsViaControlSocket(ctx, sock)
	if err != nil {
		safeErr := RedactMeshSecrets(err.Error())
		reason := "request_failed"
		if errors.Is(err, ErrFlowsUnsupported) {
			reason = "unsupported_endpoint"
		}
		a.logger().Warn("failed to query flows via tsubasa control socket",
			logging.KeyEvent, "flows_query_failed",
			"control_socket", sock,
			"reason", reason,
			logging.KeyErr, safeErr,
		)
		return nil, err
	}

	a.logger().Info("queried active flows via tsubasa control socket",
		logging.KeyEvent, "flows_query_succeeded",
		"control_socket", sock,
		"flow_count", len(flows),
	)
	return flows, nil
}

// MeshMap queries GET /v1/map on tsubasa-tun's local Unix control socket (falling back
// to <mesh_dir>/control.sock when the main control socket is unset or unavailable).
func (a *App) MeshMap(ctx context.Context) (ControlMeshMap, error) {
	cfg, err := config.Load(a.paths().NodeJSONPath())
	if err != nil {
		return ControlMeshMap{}, err
	}
	sock := strings.TrimSpace(cfg.ControlSocket)
	if (sock == "" || !fileExists(sock)) && strings.TrimSpace(cfg.MeshDir) != "" {
		meshSock := filepath.Join(strings.TrimSpace(cfg.MeshDir), "control.sock")
		if fileExists(meshSock) {
			sock = meshSock
		}
	}
	if sock == "" || !fileExists(sock) {
		a.logger().Warn("control socket unavailable for mesh map query",
			logging.KeyEvent, "mesh_map_query_failed",
			"control_socket", sock,
			"mesh_dir", cfg.MeshDir,
			"reason", "socket_unavailable",
		)
		return ControlMeshMap{}, errors.New("tsubasa control socket is unavailable")
	}
	a.logger().Info("querying mesh topology map via tsubasa control socket",
		logging.KeyEvent, "mesh_map_query_started",
		"control_socket", sock,
	)

	got, err := fetchMeshMapViaControlSocket(ctx, sock, strings.TrimSpace(cfg.MeshDir) != "")
	if err != nil {
		safeErr := RedactMeshSecrets(err.Error())
		reason := "request_failed"
		if errors.Is(err, ErrMeshMapUnsupported) {
			reason = "unsupported_endpoint"
		}
		a.logger().Warn("failed to query mesh topology map via tsubasa control socket",
			logging.KeyEvent, "mesh_map_query_failed",
			"control_socket", sock,
			"reason", reason,
			logging.KeyErr, safeErr,
		)
		return ControlMeshMap{}, err
	}

	a.logger().Info("queried mesh topology map via tsubasa control socket",
		logging.KeyEvent, "mesh_map_query_succeeded",
		"control_socket", sock,
		"self", got.Self,
		"node_count", len(got.Nodes),
		"invitation_count", len(got.Invitations),
	)
	return got, nil
}

func fetchFlowsViaControlSocket(ctx context.Context, socketPath string) ([]ControlFlow, error) {
	const maxControlFlowsBody = 4 << 20
	body, statusCode, err := getControlSocketEndpoint(ctx, socketPath, "/v1/flows", maxControlFlowsBody)
	if err != nil {
		return nil, err
	}
	if statusCode == http.StatusNotFound {
		return nil, ErrFlowsUnsupported
	}
	if statusCode != http.StatusOK {
		return nil, &controlReloadHTTPError{
			StatusCode: statusCode,
			Body:       RedactMeshSecrets(strings.TrimSpace(string(body))),
		}
	}

	var raw []struct {
		User            string `json:"user"`
		Kind            string `json:"kind"`
		To              string `json:"to"`
		BytesFromClient uint64 `json:"bytes_from_client"`
		BytesToClient   uint64 `json:"bytes_to_client"`
		Opened          string `json:"opened"`
	}
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil, fmt.Errorf("decode control /v1/flows: %w", err)
	}
	out := make([]ControlFlow, 0, len(raw))
	for _, entry := range raw {
		var opened time.Time
		if ts := strings.TrimSpace(entry.Opened); ts != "" {
			if parsed, perr := time.Parse(time.RFC3339, ts); perr == nil {
				opened = parsed.UTC()
			}
		}
		out = append(out, ControlFlow{
			User:            entry.User,
			Kind:            entry.Kind,
			To:              entry.To,
			BytesFromClient: entry.BytesFromClient,
			BytesToClient:   entry.BytesToClient,
			Opened:          opened,
		})
	}
	return out, nil
}

func fetchMeshMapViaControlSocket(ctx context.Context, socketPath string, meshConfigured bool) (ControlMeshMap, error) {
	const maxControlMapBody = 4 << 20
	body, statusCode, err := getControlSocketEndpoint(ctx, socketPath, "/v1/map", maxControlMapBody)
	if err != nil {
		return ControlMeshMap{}, err
	}
	if statusCode == http.StatusNotFound {
		if !meshConfigured {
			return ControlMeshMap{}, fmt.Errorf("%w: mesh_dir is not configured on this node", ErrMeshMapUnsupported)
		}
		return ControlMeshMap{}, ErrMeshMapUnsupported
	}
	if statusCode != http.StatusOK {
		return ControlMeshMap{}, &controlReloadHTTPError{
			StatusCode: statusCode,
			Body:       RedactMeshSecrets(strings.TrimSpace(string(body))),
		}
	}

	var got ControlMeshMap
	if err := json.Unmarshal(body, &got); err != nil {
		return ControlMeshMap{}, fmt.Errorf("decode control /v1/map: %w", err)
	}
	if got.Nodes == nil {
		got.Nodes = []ControlMeshNode{}
	}
	if got.Invitations == nil {
		got.Invitations = []ControlMeshInvitation{}
	}
	return got, nil
}

func getControlSocketEndpoint(ctx context.Context, socketPath, path string, maxBody int64) ([]byte, int, error) {
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(dialCtx, "unix", socketPath)
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, "http://localhost"+path, nil)
	if err != nil {
		return nil, 0, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, resp.StatusCode, err
	}
	if int64(len(body)) > maxBody {
		return nil, resp.StatusCode, fmt.Errorf("control %s response exceeds %d bytes", path, maxBody)
	}
	return body, resp.StatusCode, nil
}
