package engine

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestExtractControlRouteErrorDetail(t *testing.T) {
	t.Run("preserves structured JSON with code, message, suggestion and redacts secrets", func(t *testing.T) {
		raw := []byte(`{"code":"invalid_node_name","message":"invalid mesh node name \"Sia的 MacBook Pro\"","suggestion":"sia-macbook-pro"}`)
		detail := extractControlRouteErrorDetail(raw)

		var parsed struct {
			Code       string `json:"code"`
			Message    string `json:"message"`
			Suggestion string `json:"suggestion"`
		}
		require.NoError(t, json.Unmarshal([]byte(detail), &parsed))
		assert.Equal(t, "invalid_node_name", parsed.Code)
		assert.Equal(t, `invalid mesh node name "Sia的 MacBook Pro"`, parsed.Message)
		assert.Equal(t, "sia-macbook-pro", parsed.Suggestion)
	})

	t.Run("redacts mesh credentials inside structured error message", func(t *testing.T) {
		raw := []byte(`{"code":"invalid_join_line","message":"failed for tsubasa-join:TOPSECRET123456"}`)
		detail := extractControlRouteErrorDetail(raw)
		assert.NotContains(t, detail, "TOPSECRET123456")

		var parsed struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		}
		require.NoError(t, json.Unmarshal([]byte(detail), &parsed))
		assert.Equal(t, "invalid_join_line", parsed.Code)
	})

	t.Run("keeps structured JSON valid even when message exceeds truncation cap with UTF-8", func(t *testing.T) {
		longMsg := strings.Repeat("中文", 200)
		raw, err := json.Marshal(map[string]string{
			"code":       "invalid_node_name",
			"message":    longMsg,
			"suggestion": "machine",
		})
		require.NoError(t, err)
		detail := extractControlRouteErrorDetail(raw)

		var parsed struct {
			Code       string `json:"code"`
			Message    string `json:"message"`
			Suggestion string `json:"suggestion"`
		}
		require.NoError(t, json.Unmarshal([]byte(detail), &parsed))
		assert.Equal(t, "invalid_node_name", parsed.Code)
		assert.Equal(t, "machine", parsed.Suggestion)
		assert.LessOrEqual(t, len(parsed.Message), 256)
	})

	t.Run("unwraps legacy plain message or error JSON without code", func(t *testing.T) {
		assert.Equal(t, "outbound group not found", extractControlRouteErrorDetail([]byte(`{"message":"outbound group not found"}`)))
		assert.Equal(t, "bad request", extractControlRouteErrorDetail([]byte(`{"error":"bad request"}`)))
	})
}
