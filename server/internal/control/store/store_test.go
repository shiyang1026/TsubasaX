package store

import (
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
)

func TestJSONStoreReloadsExternalProcessMutationsWithoutClobber(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.json")

	daemonStore, err := OpenJSON(path, nil)
	require.NoError(t, err)

	// Seed an active admin token via daemon store.
	require.NoError(t, daemonStore.Mutate(func(st *model.State) error {
		st.APITokens = append(st.APITokens, model.APIToken{
			ID:         "tok-admin-1",
			Name:       "ops",
			Role:       model.RoleAdmin,
			SecretHash: "deadbeef",
		})
		return nil
	}))
	rev1 := daemonStore.Snapshot().Revision
	require.Equal(t, uint64(1), rev1)

	// Simulate an external CLI process (`tsubasax-control token revoke`) opening the same file.
	cliStore, err := OpenJSON(path, nil)
	require.NoError(t, err)
	require.NoError(t, cliStore.Mutate(func(st *model.State) error {
		st.APITokens[0].Revoked = true
		return nil
	}))

	// Daemon Snapshot must immediately observe the external revocation.
	snap := daemonStore.Snapshot()
	require.Len(t, snap.APITokens, 1)
	require.True(t, snap.APITokens[0].Revoked)
	require.Equal(t, uint64(2), snap.Revision)

	// Subsequent daemon Mutate must preserve the external revocation rather than resurrecting it.
	require.NoError(t, daemonStore.Mutate(func(st *model.State) error {
		st.Users = append(st.Users, model.User{
			Name:     "alice",
			Password: "alice-password-123",
			Enabled:  true,
		})
		return nil
	}))

	finalSnap := cliStore.Snapshot()
	require.True(t, finalSnap.APITokens[0].Revoked)
	require.Len(t, finalSnap.Users, 1)
	require.Equal(t, uint64(3), finalSnap.Revision)
}
