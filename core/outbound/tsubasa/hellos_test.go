package tsubasa

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestHellosPersistenceFormatAtomicWriteAndRestartRecovery(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, hellosFileName)

	initial := map[string]bool{
		"203.0.113.10:443":  true,
		"198.51.100.7:8443": false,
		"[2001:db8::1]:443": true,
	}
	require.NoError(t, saveHellosFile(path, initial))

	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		require.NoError(t, err)
		assert.Equal(t, os.FileMode(hellosFileMode), info.Mode().Perm())
	}

	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	assert.Equal(t, "!198.51.100.7:8443\n203.0.113.10:443\n[2001:db8::1]:443\n", string(raw))

	// Restart recovery: a new relay.Hellos instance loads persisted decisions.
	h, err := newPersistentHellos(path)
	require.NoError(t, err)
	assert.True(t, h.Take("203.0.113.10:443", false))
	assert.False(t, h.Take("198.51.100.7:8443", true))
	assert.True(t, h.Take("[2001:db8::1]:443", false))
	assert.True(t, h.Take("unknown.example:443", true))
	assert.False(t, h.Take("unknown.example:443", false))

	// Atomic replacement via Save callback overwrites previous content cleanly.
	h.Save(map[string]bool{
		"198.51.100.7:8443": true,
	})
	h2, err := newPersistentHellos(path)
	require.NoError(t, err)
	assert.True(t, h2.Take("198.51.100.7:8443", false))
	assert.False(t, h2.Take("203.0.113.10:443", false))
}

func TestHellosParseIgnoresCommentsBlankLinesAndMalformedEntries(t *testing.T) {
	parsed := parseHellosLines("# comment\n\n  203.0.113.1:443  \n!198.51.100.2:443\n! \nbad entry with spaces\n")
	assert.Equal(t, map[string]bool{
		"203.0.113.1:443":  true,
		"198.51.100.2:443": false,
	}, parsed)
}

func TestHellosGracefulDegradationWhenPathUnwritable(t *testing.T) {
	blockingFile := filepath.Join(t.TempDir(), "not-a-dir")
	require.NoError(t, os.WriteFile(blockingFile, []byte("x"), 0o600))

	unwritablePath := filepath.Join(blockingFile, hellosFileName)
	h, err := newPersistentHellos(unwritablePath)
	require.Error(t, err)
	require.NotNil(t, h, "must return usable in-memory relay.Hellos on unwritable path")

	h.Know(map[string]bool{"203.0.113.55:443": true})
	assert.True(t, h.Take("203.0.113.55:443", false))
}

func TestHellosConcurrentKnowTakeAndSave(t *testing.T) {
	path := filepath.Join(t.TempDir(), hellosFileName)
	h, err := newPersistentHellos(path)
	require.NoError(t, err)

	var wg sync.WaitGroup
	for i := range 8 {
		wg.Go(func() {
			for j := range 25 {
				srv := fmt.Sprintf("203.0.113.%d:%d", i+1, 4000+j)
				takes := (i+j)%2 == 0
				h.Know(map[string]bool{srv: takes})
				_ = h.Take(srv, false)
				if j%5 == 0 {
					h.Save(map[string]bool{srv: takes})
				}
			}
		})
	}
	wg.Wait()

	loaded, err := loadHellosFile(path)
	require.NoError(t, err)
	assert.NotEmpty(t, loaded)
}
