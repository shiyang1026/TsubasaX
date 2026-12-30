package api

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
)

func (s *Server) handleLivez(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) handleReadyz(w http.ResponseWriter, _ *http.Request) {
	if err := s.svc.Ready(); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "not_ready", "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *Server) handleMetrics(w http.ResponseWriter, r *http.Request) {
	if !s.metricsPublic {
		if _, err := s.authenticateRequest(r); err != nil {
			writeAPIError(w, http.StatusUnauthorized, "authentication required")
			return
		}
	}
	wantJSON := strings.EqualFold(r.URL.Query().Get("format"), "json") ||
		strings.Contains(strings.ToLower(r.Header.Get("Accept")), "application/json")
	if wantJSON {
		writeJSON(w, http.StatusOK, s.svc.HealthAggregator().MetricsSnapshot())
		return
	}
	body := s.svc.HealthAggregator().RenderPrometheus()
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, body)
}

func (s *Server) handleSubscription(w http.ResponseWriter, r *http.Request) {
	rawToken := r.PathValue("token")
	asBase64 := strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("format")), "base64")

	rendered, tokenID, err := s.svc.ResolveSubscription(rawToken, asBase64)
	if err != nil {
		status := http.StatusInternalServerError
		switch {
		case errors.Is(err, model.ErrUnauthorized):
			status = http.StatusUnauthorized
		case errors.Is(err, model.ErrForbidden):
			status = http.StatusForbidden
		}
		s.svc.HealthAggregator().RecordSubscriptionRequest(status)
		if status == http.StatusInternalServerError {
			s.logger.Error("subscription render failed",
				logging.KeyEvent, "subscription_render_failed",
				"token_id", tokenID,
				logging.KeyErr, err,
			)
		} else {
			s.logger.Warn("subscription request rejected",
				logging.KeyEvent, "subscription_rejected",
				"token_id", tokenID,
				"status", status,
			)
		}
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("Pragma", "no-cache")
		http.Error(w, http.StatusText(status), status)
		return
	}

	w.Header().Set("Content-Type", rendered.ContentType)
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Pragma", "no-cache")
	w.Header().Set("ETag", rendered.ETag)
	if rendered.UserInfoHeader != "" {
		w.Header().Set("Subscription-Userinfo", rendered.UserInfoHeader)
	}

	if etagMatches(r.Header.Get("If-None-Match"), rendered.ETag) {
		s.svc.HealthAggregator().RecordSubscriptionRequest(http.StatusNotModified)
		w.WriteHeader(http.StatusNotModified)
		return
	}

	s.svc.HealthAggregator().RecordSubscriptionRequest(http.StatusOK)
	s.logger.Info("subscription rendered",
		logging.KeyEvent, "subscription_served",
		"token_id", tokenID,
		"user", rendered.UserName,
		"nodes", len(rendered.Links),
		"base64", asBase64,
	)
	w.WriteHeader(http.StatusOK)
	if r.Method != http.MethodHead {
		_, _ = w.Write(rendered.Body)
	}
}

func etagMatches(ifNoneMatch, currentETag string) bool {
	if strings.TrimSpace(ifNoneMatch) == "" || currentETag == "" {
		return false
	}
	for part := range strings.SplitSeq(ifNoneMatch, ",") {
		cand := strings.TrimSpace(part)
		if cand == "*" || cand == currentETag || strings.TrimPrefix(cand, "W/") == currentETag {
			return true
		}
	}
	return false
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string `json:"token"`
	}
	if err := decodeJSONBody(w, r, &body); err != nil {
		s.writeDomainError(w, err)
		return
	}
	principal, err := s.svc.AuthenticateAPI(body.Token)
	if err != nil {
		writeAPIError(w, http.StatusUnauthorized, "invalid api token")
		return
	}
	sessID, exp, err := s.svc.Sessions().Create(principal)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, "failed to create session")
		return
	}

	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    sessID,
		Path:     "/",
		Expires:  exp,
		MaxAge:   int(time.Until(exp).Seconds()),
		HttpOnly: true,
		Secure:   true,
		SameSite: http.SameSiteStrictMode,
	})
	writeJSON(w, http.StatusOK, principal)
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if c, err := r.Cookie(sessionCookieName); err == nil && c.Value != "" {
		s.svc.Sessions().Revoke(c.Value)
	}
	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    "",
		Path:     "/",
		MaxAge:   -1,
		HttpOnly: true,
		Secure:   true,
		SameSite: http.SameSiteStrictMode,
	})
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleMe(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, principalFromContext(r.Context()))
}

func (s *Server) handleListNodes(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.ListNodes())
}

func (s *Server) handleGetNode(w http.ResponseWriter, r *http.Request) {
	node, err := s.svc.GetNode(r.PathValue("id"))
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, node)
}

func (s *Server) handleCreateNode(w http.ResponseWriter, r *http.Request) {
	var node model.Node
	if err := decodeJSONBody(w, r, &node); err != nil {
		s.writeDomainError(w, err)
		return
	}
	created, err := s.svc.CreateNode(node)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleUpdateNode(w http.ResponseWriter, r *http.Request) {
	var node model.Node
	if err := decodeJSONBody(w, r, &node); err != nil {
		s.writeDomainError(w, err)
		return
	}
	updated, err := s.svc.UpdateNode(r.PathValue("id"), node)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleDeleteNode(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteNode(r.PathValue("id")); err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"deleted": true})
}

func (s *Server) handleProbeNode(w http.ResponseWriter, r *http.Request) {
	res, err := s.svc.ProbeNode(r.Context(), r.PathValue("id"))
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleListUsers(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.ListUsers())
}

func (s *Server) handleGetUser(w http.ResponseWriter, r *http.Request) {
	u, err := s.svc.GetUser(r.PathValue("name"))
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) handleCreateUser(w http.ResponseWriter, r *http.Request) {
	var req service.CreateUserRequest
	if err := decodeJSONBody(w, r, &req); err != nil {
		s.writeDomainError(w, err)
		return
	}
	created, err := s.svc.CreateUser(req)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleUpdateUser(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxJSONBodyBytes)
	dec := json.NewDecoder(r.Body)
	var raw map[string]json.RawMessage
	if err := dec.Decode(&raw); err != nil || raw == nil {
		writeAPIError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeAPIError(w, http.StatusBadRequest, "unexpected trailing json content")
		return
	}
	var req service.UpdateUserRequest
	for k, v := range raw {
		switch k {
		case "enabled":
			var b bool
			if err := json.Unmarshal(v, &b); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid enabled field")
				return
			}
			req.Enabled = &b
		case "refuse_reason":
			var sVal string
			if err := json.Unmarshal(v, &sVal); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid refuse_reason field")
				return
			}
			req.RefuseReason = &sVal
		case "ips":
			var ips []string
			if err := json.Unmarshal(v, &ips); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid ips field")
				return
			}
			req.IPs = ips
			req.HasIPs = true
		case "streams_only":
			var so bool
			if err := json.Unmarshal(v, &so); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid streams_only field")
				return
			}
			req.StreamsOnly = &so
		case "to":
			trimmed := strings.TrimSpace(string(v))
			if trimmed == "null" {
				empty := ""
				req.To = &empty
			} else {
				var to string
				if err := json.Unmarshal(v, &to); err != nil {
					writeAPIError(w, http.StatusBadRequest, "invalid to field")
					return
				}
				req.To = &to
			}
		case "node_tags":
			var tags []string
			if err := json.Unmarshal(v, &tags); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid node_tags field")
				return
			}
			req.NodeTags = tags
			req.HasNodeTags = true
		case "traffic_quota_bytes":
			var quota uint64
			if err := json.Unmarshal(v, &quota); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid traffic_quota_bytes field")
				return
			}
			req.TrafficQuotaBytes = &quota
		case "expires_at":
			trimmed := strings.TrimSpace(string(v))
			if trimmed == "null" || trimmed == `""` {
				req.ClearExpiresAt = true
			} else {
				var ts time.Time
				if err := json.Unmarshal(v, &ts); err != nil {
					writeAPIError(w, http.StatusBadRequest, "invalid expires_at field")
					return
				}
				req.ExpiresAt = &ts
			}
		case "reset_traffic":
			var reset bool
			if err := json.Unmarshal(v, &reset); err != nil {
				writeAPIError(w, http.StatusBadRequest, "invalid reset_traffic field")
				return
			}
			req.ResetTraffic = reset
		default:
			writeAPIError(w, http.StatusBadRequest, "unknown field "+k)
			return
		}
	}

	updated, err := s.svc.UpdateUser(r.PathValue("name"), req)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleDeleteUser(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteUser(r.PathValue("name")); err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"deleted": true})
}

func (s *Server) handleRotateUser(w http.ResponseWriter, r *http.Request) {
	var req service.RotateUserRequest
	if err := decodeJSONBody(w, r, &req); err != nil {
		// Allow empty body for default two-phase rotation.
		if !strings.Contains(err.Error(), "must not be empty") {
			s.writeDomainError(w, err)
			return
		}
	}
	principal := principalFromContext(r.Context())
	res, err := s.svc.RotateUserPassword(r.Context(), r.PathValue("name"), principal.TokenID, req)
	if err != nil {
		if res.Sync != nil {
			status := http.StatusBadGateway
			if errors.Is(err, model.ErrConflict) {
				status = http.StatusConflict
			}
			writeJSON(w, status, map[string]any{
				"error":     err.Error(),
				"committed": res.Committed,
				"sync":      res.Sync,
			})
			return
		}
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleUserLinks(w http.ResponseWriter, r *http.Request) {
	links, err := s.svc.UserLinks(r.PathValue("name"), r.URL.Query().Get("transport"))
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, links)
}

func (s *Server) handleListAPITokens(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.ListAPITokens())
}

func (s *Server) handleCreateAPIToken(w http.ResponseWriter, r *http.Request) {
	var req service.CreateAPITokenRequest
	if err := decodeJSONBody(w, r, &req); err != nil {
		s.writeDomainError(w, err)
		return
	}
	created, err := s.svc.CreateAPIToken(req)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleRevokeAPIToken(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RevokeAPIToken(r.PathValue("id")); err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"revoked": true})
}

func (s *Server) handleListSubTokens(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.ListSubTokens())
}

func (s *Server) handleCreateSubToken(w http.ResponseWriter, r *http.Request) {
	var req service.CreateSubTokenRequest
	if err := decodeJSONBody(w, r, &req); err != nil {
		s.writeDomainError(w, err)
		return
	}
	created, err := s.svc.CreateSubToken(req)
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (s *Server) handleRevokeSubToken(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RevokeSubToken(r.PathValue("id")); err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"revoked": true})
}

func (s *Server) handleRotateSubToken(w http.ResponseWriter, r *http.Request) {
	created, err := s.svc.RotateSubToken(r.PathValue("id"))
	if err != nil {
		s.writeDomainError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, created)
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request) {
	var req service.SyncRequest
	if err := decodeJSONBody(w, r, &req); err != nil {
		if !strings.Contains(err.Error(), "must not be empty") {
			s.writeDomainError(w, err)
			return
		}
	}
	principal := principalFromContext(r.Context())
	rec, err := s.svc.SyncFleet(r.Context(), principal.TokenID, req)
	if err != nil {
		if errors.Is(err, model.ErrNotFound) || errors.Is(err, model.ErrInvalidInput) {
			s.writeDomainError(w, err)
			return
		}
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error": err.Error(),
			"sync":  rec,
		})
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

func (s *Server) handleSyncHistory(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.SyncHistory())
}

func (s *Server) handleClusterHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.HealthAggregator().Snapshot())
}
