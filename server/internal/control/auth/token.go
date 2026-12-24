package auth

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"path"
	"strings"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

const (
	PrefixAPIAdmin    = "oroc_adm_"
	PrefixAPIReadOnly = "oroc_ro_"
	PrefixSubToken    = "oros_"

	tokenIDBytes     = 9  // 12 base64url chars
	tokenSecretBytes = 32 // 43 base64url chars (~256 bits entropy)
)

type TokenKind string

const (
	TokenKindAPIAdmin    TokenKind = "api_admin"
	TokenKindAPIReadOnly TokenKind = "api_readonly"
	TokenKindSub         TokenKind = "sub"
)

type ParsedToken struct {
	Kind   TokenKind
	ID     string
	Secret string
}

func GenerateAPIToken(role model.Role) (id, rawToken, secretHash string, err error) {
	var prefix string
	switch role {
	case model.RoleAdmin:
		prefix = PrefixAPIAdmin
	case model.RoleReadOnly:
		prefix = PrefixAPIReadOnly
	default:
		return "", "", "", fmt.Errorf("%w: unsupported role %q", model.ErrInvalidInput, role)
	}
	return generatePrefixedToken(prefix)
}

func GenerateSubToken() (id, rawToken, secretHash string, err error) {
	return generatePrefixedToken(PrefixSubToken)
}

func generatePrefixedToken(prefix string) (id, rawToken, secretHash string, err error) {
	idBuf := make([]byte, tokenIDBytes)
	if _, err := rand.Read(idBuf); err != nil {
		return "", "", "", fmt.Errorf("generate token id: %w", err)
	}
	secBuf := make([]byte, tokenSecretBytes)
	if _, err := rand.Read(secBuf); err != nil {
		return "", "", "", fmt.Errorf("generate token secret: %w", err)
	}
	// Replace '_' in base64url (none in RawURLEncoding? RawURLEncoding uses '-' and '_').
	// Use hex for ID so '_' is an unambiguous delimiter between id and secret.
	id = hex.EncodeToString(idBuf)
	secret := base64.RawURLEncoding.EncodeToString(secBuf)
	rawToken = prefix + id + "_" + secret
	secretHash = HashSecret(secret)
	return id, rawToken, secretHash, nil
}

func ParseToken(raw string) (ParsedToken, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.ContainsAny(trimmed, " \t\r\n\x00") {
		return ParsedToken{}, false
	}

	var (
		kind TokenKind
		rest string
	)
	switch {
	case strings.HasPrefix(trimmed, PrefixAPIAdmin):
		kind = TokenKindAPIAdmin
		rest = strings.TrimPrefix(trimmed, PrefixAPIAdmin)
	case strings.HasPrefix(trimmed, PrefixAPIReadOnly):
		kind = TokenKindAPIReadOnly
		rest = strings.TrimPrefix(trimmed, PrefixAPIReadOnly)
	case strings.HasPrefix(trimmed, PrefixSubToken):
		kind = TokenKindSub
		rest = strings.TrimPrefix(trimmed, PrefixSubToken)
	default:
		return ParsedToken{}, false
	}

	id, secret, ok := strings.Cut(rest, "_")
	if !ok || id == "" || len(secret) < 16 {
		return ParsedToken{}, false
	}
	return ParsedToken{
		Kind:   kind,
		ID:     id,
		Secret: secret,
	}, true
}

func HashSecret(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:])
}

func ConstantTimeHashEqual(secret, expectedHashHex string) bool {
	if secret == "" || expectedHashHex == "" {
		return false
	}
	actual := sha256.Sum256([]byte(secret))
	expected, err := hex.DecodeString(expectedHashHex)
	if err != nil || len(expected) != len(actual) {
		return false
	}
	return subtle.ConstantTimeCompare(actual[:], expected) == 1
}

func ConstantTimeRawEqual(candidate, expected string) bool {
	if candidate == "" || expected == "" {
		return false
	}
	// Compare SHA-256 digests so comparison duration does not reveal expected token length.
	a := sha256.Sum256([]byte(candidate))
	b := sha256.Sum256([]byte(expected))
	return subtle.ConstantTimeCompare(a[:], b[:]) == 1
}

// SanitizeLogPath normalizes and redacts secret subscription tokens from request paths before logging.
func SanitizeLogPath(rawPath string) string {
	cleaned := path.Clean("/" + rawPath)
	lower := strings.ToLower(cleaned)
	if idx := strings.Index(lower, "/sub/"); idx >= 0 {
		return cleaned[:idx] + "/sub/" + logging.RedactedPlaceholder
	}
	return rawPath
}
