package service_test

import (
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	"github.com/shiyang1026/TsubasaX/server/internal/control/service"
	"github.com/shiyang1026/TsubasaX/server/internal/control/store"
)

func TestResolveSubscriptionCacheIsolationAndInvalidation(t *testing.T) {
	st, err := store.OpenJSON(filepath.Join(t.TempDir(), "state.json"), nil)
	require.NoError(t, err)

	svc, err := service.New(service.Options{Store: st})
	require.NoError(t, err)

	_, err = svc.CreateNode(model.Node{
		ID:         "jp-1",
		Name:       "Tokyo-1",
		Enabled:    true,
		PublicHost: "203.0.113.10",
		UDPPort:    15300,
		UDPPortEnd: 15315,
		TCPPort:    0,
		TLSMode:    "none",
		Obfs:       true,
		ObfsPrefix: "tls",
	})
	require.NoError(t, err)

	_, err = svc.CreateUser(service.CreateUserRequest{
		Name:     "alice",
		Password: "alice-password-12345",
	})
	require.NoError(t, err)

	tok, err := svc.CreateSubToken(service.CreateSubTokenRequest{
		Name:     "phone",
		UserName: "alice",
	})
	require.NoError(t, err)

	first, tokID, err := svc.ResolveSubscription(tok.Plaintext, false)
	require.NoError(t, err)
	require.Equal(t, tok.Token.ID, tokID)
	require.Contains(t, string(first.Body), "203.0.113.10:15300")

	// Mutating the returned slice/body must not corrupt the cached entry.
	first.Body[0] = 'X'
	second, _, err := svc.ResolveSubscription(tok.Plaintext, false)
	require.NoError(t, err)
	require.Equal(t, first.ETag, second.ETag)
	require.True(t, len(second.Body) > 0 && second.Body[0] != 'X')

	// Updating a node advances state.Revision and invalidates the subscription cache.
	_, err = svc.UpdateNode("jp-1", model.Node{
		ID:         "jp-1",
		Name:       "Tokyo-Updated",
		Enabled:    true,
		PublicHost: "203.0.113.20",
		UDPPort:    15300,
		UDPPortEnd: 15315,
		TCPPort:    0,
		TLSMode:    "none",
		Obfs:       true,
		ObfsPrefix: "tls",
	})
	require.NoError(t, err)

	third, _, err := svc.ResolveSubscription(tok.Plaintext, false)
	require.NoError(t, err)
	require.NotEqual(t, second.ETag, third.ETag)
	require.Contains(t, string(third.Body), "203.0.113.20:15300")

	// Base64 and plain variants keep independent cache entries.
	b64, _, err := svc.ResolveSubscription(tok.Plaintext, true)
	require.NoError(t, err)
	require.NotEqual(t, third.ETag, b64.ETag)
	require.NotEqual(t, third.Body, b64.Body)

	// Revoking a cached subscription token must immediately reject requests.
	require.NoError(t, svc.RevokeSubToken(tok.Token.ID))
	_, _, err = svc.ResolveSubscription(tok.Plaintext, false)
	require.ErrorIs(t, err, model.ErrUnauthorized)
}
