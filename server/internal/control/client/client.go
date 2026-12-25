package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/sub"
)

const (
	defaultTimeout   = 120 * time.Second
	maxResponseBytes = 8 << 20
	maxSubFetchBytes = 4 << 20
)

type APIError struct {
	StatusCode int
	Message    string
}

func (e *APIError) Error() string {
	return fmt.Sprintf("tsubasax-control API HTTP %d: %s", e.StatusCode, e.Message)
}

type Client struct {
	baseURL    string
	token      string
	httpClient *http.Client
}

func New(baseURL, token string, httpClient *http.Client) (*Client, error) {
	trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if trimmed == "" {
		return nil, errors.New("control server URL must not be empty")
	}
	u, err := url.Parse(trimmed)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("invalid control server URL %q", baseURL)
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: defaultTimeout}
	}
	return &Client{
		baseURL:    trimmed,
		token:      strings.TrimSpace(token),
		httpClient: httpClient,
	}, nil
}

func (c *Client) doJSON(ctx context.Context, method, path string, reqBody, respOut any) error {
	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return fmt.Errorf("marshal request: %w", err)
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return fmt.Errorf("build request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("request %s %s: %w", method, path, err)
	}
	defer func() { _ = resp.Body.Close() }()

	data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes))
	if err != nil {
		return fmt.Errorf("read response: %w", err)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errPayload struct {
			Error string `json:"error"`
		}
		msg := strings.TrimSpace(string(data))
		if json.Unmarshal(data, &errPayload) == nil && errPayload.Error != "" {
			msg = errPayload.Error
		}
		return &APIError{StatusCode: resp.StatusCode, Message: msg}
	}
	if respOut != nil && len(data) > 0 {
		if err := json.Unmarshal(data, respOut); err != nil {
			return fmt.Errorf("decode response: %w", err)
		}
	}
	return nil
}

func (c *Client) ListNodes(ctx context.Context) ([]model.NodeView, error) {
	var out []model.NodeView
	err := c.doJSON(ctx, http.MethodGet, "/api/v1/nodes", nil, &out)
	return out, err
}

func (c *Client) CreateNode(ctx context.Context, n model.Node) (model.NodeView, error) {
	var out model.NodeView
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/nodes", n, &out)
	return out, err
}

func (c *Client) DeleteNode(ctx context.Context, id string) error {
	return c.doJSON(ctx, http.MethodDelete, "/api/v1/nodes/"+url.PathEscape(id), nil, nil)
}

func (c *Client) ProbeNode(ctx context.Context, id string) (model.NodeHealth, error) {
	var out model.NodeHealth
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/nodes/"+url.PathEscape(id)+"/probe", nil, &out)
	return out, err
}

func (c *Client) ListUsers(ctx context.Context) ([]model.UserView, error) {
	var out []model.UserView
	err := c.doJSON(ctx, http.MethodGet, "/api/v1/users", nil, &out)
	return out, err
}

func (c *Client) CreateUser(ctx context.Context, req service.CreateUserRequest) (model.UserView, error) {
	var out model.UserView
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/users", req, &out)
	return out, err
}

func (c *Client) SetUserEnabled(ctx context.Context, name string, enabled bool, reason string) (model.UserView, error) {
	payload := map[string]any{"enabled": enabled}
	if !enabled && reason != "" {
		payload["refuse_reason"] = reason
	}
	var out model.UserView
	err := c.doJSON(ctx, http.MethodPut, "/api/v1/users/"+url.PathEscape(name), payload, &out)
	return out, err
}

func (c *Client) DeleteUser(ctx context.Context, name string) error {
	return c.doJSON(ctx, http.MethodDelete, "/api/v1/users/"+url.PathEscape(name), nil, nil)
}

func (c *Client) RotateUser(ctx context.Context, name string, req service.RotateUserRequest) (service.RotateUserResult, error) {
	var out service.RotateUserResult
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/users/"+url.PathEscape(name)+"/rotate", req, &out)
	return out, err
}

func (c *Client) UserLinks(ctx context.Context, name, transport string) ([]sub.RenderedLink, error) {
	p := "/api/v1/users/" + url.PathEscape(name) + "/links"
	if transport != "" {
		p += "?transport=" + url.QueryEscape(transport)
	}
	var out []sub.RenderedLink
	err := c.doJSON(ctx, http.MethodGet, p, nil, &out)
	return out, err
}

func (c *Client) ListAPITokens(ctx context.Context) ([]model.APITokenView, error) {
	var out []model.APITokenView
	err := c.doJSON(ctx, http.MethodGet, "/api/v1/tokens/api", nil, &out)
	return out, err
}

func (c *Client) CreateAPIToken(ctx context.Context, req service.CreateAPITokenRequest) (service.CreatedAPIToken, error) {
	var out service.CreatedAPIToken
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/tokens/api", req, &out)
	return out, err
}

func (c *Client) RevokeAPIToken(ctx context.Context, id string) error {
	return c.doJSON(ctx, http.MethodDelete, "/api/v1/tokens/api/"+url.PathEscape(id), nil, nil)
}

func (c *Client) ListSubTokens(ctx context.Context) ([]model.SubTokenView, error) {
	var out []model.SubTokenView
	err := c.doJSON(ctx, http.MethodGet, "/api/v1/tokens/sub", nil, &out)
	return out, err
}

func (c *Client) CreateSubToken(ctx context.Context, req service.CreateSubTokenRequest) (service.CreatedSubToken, error) {
	var out service.CreatedSubToken
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/tokens/sub", req, &out)
	return out, err
}

func (c *Client) RotateSubToken(ctx context.Context, id string) (service.CreatedSubToken, error) {
	var out service.CreatedSubToken
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/tokens/sub/"+url.PathEscape(id)+"/rotate", nil, &out)
	return out, err
}

func (c *Client) RevokeSubToken(ctx context.Context, id string) error {
	return c.doJSON(ctx, http.MethodDelete, "/api/v1/tokens/sub/"+url.PathEscape(id), nil, nil)
}

func (c *Client) Sync(ctx context.Context, req service.SyncRequest) (model.SyncRecord, error) {
	var out model.SyncRecord
	err := c.doJSON(ctx, http.MethodPost, "/api/v1/sync", req, &out)
	return out, err
}

func (c *Client) Health(ctx context.Context) (model.ClusterHealth, error) {
	var out model.ClusterHealth
	err := c.doJSON(ctx, http.MethodGet, "/api/v1/health", nil, &out)
	return out, err
}

func (c *Client) FetchSubscription(ctx context.Context, subToken string, base64Format bool) ([]byte, string, error) {
	p := c.baseURL + "/sub/" + url.PathEscape(strings.TrimSpace(subToken))
	if base64Format {
		p += "?format=base64"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p, nil)
	if err != nil {
		return nil, "", err
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		if uerr, ok := errors.AsType[*url.Error](err); ok {
			uerr.URL = logging.RedactURI(uerr.URL)
		}
		return nil, "", err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("fetch subscription: HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxSubFetchBytes+1))
	if err != nil {
		return nil, "", err
	}
	if len(body) > maxSubFetchBytes {
		return nil, "", fmt.Errorf("subscription response exceeds %d bytes", maxSubFetchBytes)
	}
	return body, resp.Header.Get("ETag"), nil
}
