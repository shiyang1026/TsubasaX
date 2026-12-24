package auth

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

func TestTokenGenerateParseAndVerify(t *testing.T) {
	id, raw, hash, err := GenerateAPIToken(model.RoleAdmin)
	require.NoError(t, err)
	require.NotEmpty(t, id)
	require.NotEmpty(t, raw)
	require.NotEmpty(t, hash)

	parsed, ok := ParseToken(raw)
	require.True(t, ok)
	require.Equal(t, TokenKindAPIAdmin, parsed.Kind)
	require.Equal(t, id, parsed.ID)
	require.True(t, ConstantTimeHashEqual(parsed.Secret, hash))
	require.False(t, ConstantTimeHashEqual(parsed.Secret+"x", hash))

	roID, roRaw, roHash, err := GenerateAPIToken(model.RoleReadOnly)
	require.NoError(t, err)
	roParsed, ok := ParseToken(roRaw)
	require.True(t, ok)
	require.Equal(t, TokenKindAPIReadOnly, roParsed.Kind)
	require.Equal(t, roID, roParsed.ID)
	require.True(t, ConstantTimeHashEqual(roParsed.Secret, roHash))

	subID, subRaw, subHash, err := GenerateSubToken()
	require.NoError(t, err)
	subParsed, ok := ParseToken(subRaw)
	require.True(t, ok)
	require.Equal(t, TokenKindSub, subParsed.Kind)
	require.Equal(t, subID, subParsed.ID)
	require.True(t, ConstantTimeHashEqual(subParsed.Secret, subHash))

	_, ok = ParseToken("invalid-token")
	require.False(t, ok)
	_, ok = ParseToken("oros_id_short")
	require.False(t, ok)
}

func TestSanitizeLogPath(t *testing.T) {
	require.Equal(t, "/sub/[REDACTED]", SanitizeLogPath("/sub/oros_123456_secretvalue"))
	require.Equal(t, "/sub/[REDACTED]", SanitizeLogPath("//sub/oros_123456_secretvalue"))
	require.Equal(t, "/sub/[REDACTED]", SanitizeLogPath("/./SUB/oros_123456_secretvalue"))
	require.Equal(t, "/api/v1/nodes", SanitizeLogPath("/api/v1/nodes"))
}

func TestSessionLifecycleAndRevokeByTokenID(t *testing.T) {
	now := time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)
	mgr := NewSessionManager(10*time.Minute, func() time.Time { return now })

	sessID, exp, err := mgr.Create(Principal{TokenID: "tok-1", TokenName: "ops", Role: model.RoleAdmin})
	require.NoError(t, err)
	require.Equal(t, now.Add(10*time.Minute), exp)

	p, ok := mgr.Lookup(sessID)
	require.True(t, ok)
	require.Equal(t, "tok-1", p.TokenID)

	mgr.RevokeByTokenID("tok-1")
	_, ok = mgr.Lookup(sessID)
	require.False(t, ok)

	sessID2, _, err := mgr.Create(Principal{TokenID: "tok-2", TokenName: "ro", Role: model.RoleReadOnly})
	require.NoError(t, err)
	now = now.Add(11 * time.Minute)
	_, ok = mgr.Lookup(sessID2)
	require.False(t, ok)
}
