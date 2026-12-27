package controlapi

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/sagernet/sing-box/adapter"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	selectorSwitchRoutePath      = "/tsubasax/selector/switch"
	maxSelectorSwitchBodyBytes   = 16 << 10
	defaultSelectorSwitchTimeout = 5 * time.Second
	minSelectorSwitchTimeoutMS   = 500
	maxSelectorSwitchTimeoutMS   = 30_000
)

type selectorSwitchRequest struct {
	Group     string `json:"group"`
	Target    string `json:"target"`
	Prewarm   *bool  `json:"prewarm,omitempty"`
	Force     bool   `json:"force,omitempty"`
	TimeoutMS int    `json:"timeout_ms,omitempty"`
}

func SelectorSwitchHandler(outbounds adapter.OutboundManager) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			writeControlJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		if outbounds == nil {
			writeControlJSONError(w, http.StatusServiceUnavailable, "outbound manager unavailable")
			return
		}
		raw, err := io.ReadAll(io.LimitReader(r.Body, maxSelectorSwitchBodyBytes+1))
		if err != nil || len(raw) > maxSelectorSwitchBodyBytes {
			writeControlJSONError(w, http.StatusBadRequest, "invalid switch request body")
			return
		}
		var req selectorSwitchRequest
		if err := json.Unmarshal(raw, &req); err != nil {
			writeControlJSONError(w, http.StatusBadRequest, "invalid switch request json")
			return
		}

		groupTag := strings.TrimSpace(req.Group)
		targetTag := strings.TrimSpace(req.Target)
		if groupTag == "" || targetTag == "" {
			writeControlJSONError(w, http.StatusBadRequest, "group and target are required")
			return
		}

		ob, loaded := outbounds.Outbound(groupTag)
		if !loaded || ob == nil {
			writeControlJSONError(w, http.StatusNotFound, "outbound group not found")
			return
		}

		prewarm := req.Prewarm == nil || *req.Prewarm
		timeout := defaultSelectorSwitchTimeout
		if req.TimeoutMS > 0 {
			clamped := min(max(req.TimeoutMS, minSelectorSwitchTimeoutMS), maxSelectorSwitchTimeoutMS)
			timeout = time.Duration(clamped) * time.Millisecond
		}

		if mbb, ok := ob.(tsubasaxgroup.PrewarmSelectable); ok {
			switchCtx, cancel := context.WithTimeout(r.Context(), timeout)
			defer cancel()
			res, switchErr := mbb.SelectOutboundWithPrewarm(switchCtx, targetTag, prewarm, req.Force)
			if switchErr != nil {
				writeControlJSONError(w, http.StatusBadRequest, logging.RedactURI(switchErr.Error()))
				return
			}
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(res)
			return
		}

		if sel, ok := ob.(tsubasaxgroup.Selectable); ok {
			if !sel.SelectOutbound(targetTag) {
				writeControlJSONError(w, http.StatusBadRequest, "target outbound not found in group")
				return
			}
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(tsubasaxgroup.SwitchResult{
				Group:    groupTag,
				Target:   targetTag,
				Switched: true,
			})
			return
		}

		writeControlJSONError(w, http.StatusBadRequest, "outbound is not a selector group")
	})
}

func writeControlJSONError(w http.ResponseWriter, code int, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": logging.RedactURI(message)})
}
