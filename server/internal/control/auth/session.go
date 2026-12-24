package auth

import (
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"sync"
	"time"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

const (
	DefaultSessionTTL   = 12 * time.Hour
	maxActiveSessions   = 1024
	maxSessionsPerToken = 32
)

type Principal struct {
	TokenID   string     `json:"token_id"`
	TokenName string     `json:"token_name"`
	Role      model.Role `json:"role"`
	Bootstrap bool       `json:"bootstrap,omitempty"`
	ExpiresAt time.Time  `json:"expires_at,omitzero"`
}

type sessionEntry struct {
	principal Principal
	expiresAt time.Time
}

type SessionManager struct {
	mu       sync.Mutex
	ttl      time.Duration
	now      func() time.Time
	sessions map[string]sessionEntry
}

func NewSessionManager(ttl time.Duration, now func() time.Time) *SessionManager {
	if ttl <= 0 {
		ttl = DefaultSessionTTL
	}
	if now == nil {
		now = func() time.Time { return time.Now().UTC() }
	}
	return &SessionManager{
		ttl:      ttl,
		now:      now,
		sessions: make(map[string]sessionEntry),
	}
}

func (m *SessionManager) Create(p Principal) (rawSessionID string, expiresAt time.Time, err error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", time.Time{}, fmt.Errorf("generate session id: %w", err)
	}
	rawSessionID = base64.RawURLEncoding.EncodeToString(buf)
	hash := HashSecret(rawSessionID)
	now := m.now().UTC()
	expiresAt = now.Add(m.ttl)
	if !p.ExpiresAt.IsZero() {
		if !now.Before(p.ExpiresAt) {
			return "", time.Time{}, model.ErrUnauthorized
		}
		if p.ExpiresAt.Before(expiresAt) {
			expiresAt = p.ExpiresAt.UTC()
		}
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	m.purgeExpiredLocked(now)

	// Cap sessions per token ID so a single low-privilege token cannot evict admin sessions.
	if p.TokenID != "" {
		var perTokCount int
		var oldestTokKey string
		var oldestTokExp time.Time
		for k, v := range m.sessions {
			if v.principal.TokenID == p.TokenID {
				perTokCount++
				if oldestTokKey == "" || v.expiresAt.Before(oldestTokExp) {
					oldestTokKey = k
					oldestTokExp = v.expiresAt
				}
			}
		}
		if perTokCount >= maxSessionsPerToken && oldestTokKey != "" {
			delete(m.sessions, oldestTokKey)
		}
	}

	if len(m.sessions) >= maxActiveSessions {
		// Evict the oldest expiring session to bound memory.
		var oldestKey string
		var oldestExp time.Time
		for k, v := range m.sessions {
			if oldestKey == "" || v.expiresAt.Before(oldestExp) {
				oldestKey = k
				oldestExp = v.expiresAt
			}
		}
		if oldestKey != "" {
			delete(m.sessions, oldestKey)
		}
	}
	m.sessions[hash] = sessionEntry{
		principal: p,
		expiresAt: expiresAt,
	}
	return rawSessionID, expiresAt, nil
}

func (m *SessionManager) Lookup(rawSessionID string) (Principal, bool) {
	if rawSessionID == "" {
		return Principal{}, false
	}
	hash := HashSecret(rawSessionID)
	now := m.now().UTC()

	m.mu.Lock()
	defer m.mu.Unlock()
	entry, ok := m.sessions[hash]
	if !ok {
		return Principal{}, false
	}
	if !now.Before(entry.expiresAt) {
		delete(m.sessions, hash)
		return Principal{}, false
	}
	return entry.principal, true
}

func (m *SessionManager) Revoke(rawSessionID string) {
	if rawSessionID == "" {
		return
	}
	hash := HashSecret(rawSessionID)
	m.mu.Lock()
	delete(m.sessions, hash)
	m.mu.Unlock()
}

func (m *SessionManager) RevokeByTokenID(tokenID string) {
	if tokenID == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for k, v := range m.sessions {
		if v.principal.TokenID == tokenID {
			delete(m.sessions, k)
		}
	}
}

func (m *SessionManager) purgeExpiredLocked(now time.Time) {
	for k, v := range m.sessions {
		if !now.Before(v.expiresAt) {
			delete(m.sessions, k)
		}
	}
}
