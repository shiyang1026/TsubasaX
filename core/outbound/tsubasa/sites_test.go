package tsubasa

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestSitesPersistenceFormatAtomicWriteAndRestartRecovery(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, sitesFileName)
	now := time.Now().UTC().Truncate(time.Second)

	initial := relay.SitesKnown{
		Cut: map[string]time.Time{
			"www.blocked.example": now.Add(-10 * time.Minute),
			"www.expired.example": now.Add(-25 * time.Hour),
		},
		Ports: map[string][]uint16{
			"203.0.113.10:443":  {443, 8443, 443, 0},
			"[2001:db8::1]:443": {15300, 443},
		},
		Thirds: map[string]string{
			"203.0.113.10:443": "198.51.100.7",
		},
		Far: map[string]relay.Far{
			"203.0.113.10|udp|quic": {
				Cuts: []int{24, 25, 0, -1},
				At:   now.Add(-5 * time.Minute),
				On: map[string]time.Time{
					"good.example.org":    now.Add(-3 * time.Minute),
					"expired.example.org": now.Add(-8 * 24 * time.Hour),
				},
				Off: map[string]time.Time{
					"cut.example.org": now.Add(-4 * time.Minute),
				},
			},
			"stale.server|udp|quic": {
				Cuts: []int{20},
				At:   now.Add(-8 * 24 * time.Hour),
			},
		},
	}
	require.NoError(t, saveSitesFile(path, initial))

	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		require.NoError(t, err)
		assert.Equal(t, os.FileMode(sitesFileMode), info.Mode().Perm())
	}

	loaded, err := loadSitesFile(path)
	require.NoError(t, err)
	assert.Contains(t, loaded.Cut, "www.blocked.example")
	assert.NotContains(t, loaded.Cut, "www.expired.example")
	assert.Equal(t, []uint16{443, 8443}, loaded.Ports["203.0.113.10:443"])
	assert.Equal(t, []uint16{15300, 443}, loaded.Ports["[2001:db8::1]:443"])
	assert.Equal(t, "198.51.100.7", loaded.Thirds["203.0.113.10:443"])
	require.Contains(t, loaded.Far, "203.0.113.10|udp|quic")
	assert.NotContains(t, loaded.Far, "stale.server|udp|quic")
	assert.Equal(t, []int{24, 25}, loaded.Far["203.0.113.10|udp|quic"].Cuts)
	assert.Contains(t, loaded.Far["203.0.113.10|udp|quic"].On, "good.example.org")
	assert.NotContains(t, loaded.Far["203.0.113.10|udp|quic"].On, "expired.example.org")
	assert.Contains(t, loaded.Far["203.0.113.10|udp|quic"].Off, "cut.example.org")

	// Restart recovery: a new relay.Sites instance loads persisted cutoffs and ports.
	s, err := newPersistentSites(path)
	require.NoError(t, err)
	assert.Equal(t, []string{"www.blocked.example"}, sortedCutSites(s))

	// Atomic replacement via Save callback overwrites previous content cleanly.
	s.Save(relay.SitesKnown{
		Cut: map[string]time.Time{
			"www.another.example": now,
		},
	})
	s2, err := newPersistentSites(path)
	require.NoError(t, err)
	assert.Equal(t, []string{"www.another.example"}, sortedCutSites(s2))
}

func TestSitesSanitizeFiltersMalformedAndBoundsPorts(t *testing.T) {
	now := time.Now().UTC()
	in := relay.SitesKnown{
		Cut: map[string]time.Time{
			"  www.valid.example  ": now.Add(-time.Hour),
			"bad host":              now,
			"":                      now,
			"zero.time.example":     {},
			"old.example":           now.Add(-25 * time.Hour),
		},
		Ports: map[string][]uint16{
			" 198.51.100.1:443 ": {0, 8443, 443, 8443},
			"bad server":         {443},
			"198.51.100.2:443":   {0},
		},
	}

	cleaned := sanitizeSitesKnown(in, now)
	require.Len(t, cleaned.Cut, 1)
	assert.Contains(t, cleaned.Cut, "www.valid.example")
	assert.Equal(t, map[string][]uint16{
		"198.51.100.1:443": {8443, 443},
	}, cleaned.Ports)

	// Port cache must stay bounded at sitesMaxPortsEntries.
	oversized := relay.SitesKnown{Ports: make(map[string][]uint16, sitesMaxPortsEntries+20)}
	for i := range sitesMaxPortsEntries + 20 {
		oversized.Ports[fmt.Sprintf("198.51.%d.%d:443", i/250, i%250+1)] = []uint16{443}
	}
	bounded := sanitizeSitesKnown(oversized, now)
	assert.Len(t, bounded.Ports, sitesMaxPortsEntries)
}

func TestSitesGracefulDegradationOnCorruptOrUnwritablePath(t *testing.T) {
	corruptPath := filepath.Join(t.TempDir(), sitesFileName)
	require.NoError(t, os.WriteFile(corruptPath, []byte("{not-json"), 0o600))
	s, err := newPersistentSites(corruptPath)
	require.Error(t, err)
	require.NotNil(t, s)

	blockingFile := filepath.Join(t.TempDir(), "not-a-dir")
	require.NoError(t, os.WriteFile(blockingFile, []byte("x"), 0o600))
	unwritablePath := filepath.Join(blockingFile, sitesFileName)
	s2, err := newPersistentSites(unwritablePath)
	require.Error(t, err)
	require.NotNil(t, s2, "must return usable in-memory relay.Sites on unwritable path")

	now := time.Now().UTC()
	s2.Know(relay.SitesKnown{Cut: map[string]time.Time{"www.mem-only.example": now}})
	assert.Equal(t, []string{"www.mem-only.example"}, sortedCutSites(s2))
}

func TestSitesConcurrentKnowCutAndSave(t *testing.T) {
	path := filepath.Join(t.TempDir(), sitesFileName)
	s, err := newPersistentSites(path)
	require.NoError(t, err)

	var wg sync.WaitGroup
	for i := range 8 {
		wg.Go(func() {
			for j := range 25 {
				host := fmt.Sprintf("site-%d-%d.example", i, j)
				srv := fmt.Sprintf("203.0.113.%d:%d", i+1, 4000+j)
				known := relay.SitesKnown{
					Cut:   map[string]time.Time{host: time.Now().UTC()},
					Ports: map[string][]uint16{srv: {443, uint16(5000 + j)}},
				}
				s.Know(known)
				_ = sortedCutSites(s)
				if j%5 == 0 {
					s.Save(known)
				}
			}
		})
	}
	wg.Wait()

	loaded, err := loadSitesFile(path)
	require.NoError(t, err)
	assert.NotEmpty(t, loaded.Cut)
	assert.NotEmpty(t, loaded.Ports)
}
