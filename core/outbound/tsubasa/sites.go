package tsubasa

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/AFK-in-RL/tsubasa/relay"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

const (
	sitesFileName        = "tsubasa-sites.json"
	sitesFileMode        = 0o600
	sitesDirMode         = 0o700
	sitesCutMaxAge       = 24 * time.Hour
	sitesMaxPortsEntries = 256
)

var (
	// Share learned SNI cutoffs and server spare ports across outbound sessions and quiesce/wake cycles.
	// Save is wired once at package initialization to avoid racing with relay.Sites.changed().
	sharedRelaySites = &relay.Sites{
		Save: persistSharedRelaySites,
	}

	sharedSitesMu     sync.Mutex
	sharedSitesPath   string
	sharedSitesLogger *slog.Logger
)

func configureSharedRelaySites(ctx context.Context, logger *slog.Logger) {
	if logger == nil {
		logger = slog.Default().With(logging.KeyComponent, "outbound/tsubasa/sites")
	}
	if ctx == nil || service.FromContext[filemanager.Manager](ctx) == nil {
		logger.Debug("filemanager unavailable; keeping relay sites cache in memory",
			logging.KeyEvent, "sites_cache_fallback_memory",
			"reason", "no_working_dir",
		)
		return
	}
	targetPath := strings.TrimSpace(filemanager.BasePath(ctx, sitesFileName))
	if targetPath == "" {
		logger.Debug("empty sites cache path; keeping relay sites cache in memory",
			logging.KeyEvent, "sites_cache_fallback_memory",
			"reason", "empty_path",
		)
		return
	}
	if abs, err := filepath.Abs(targetPath); err == nil {
		targetPath = abs
	}

	sharedSitesMu.Lock()
	if sharedSitesPath == targetPath {
		sharedSitesLogger = logger
		sharedSitesMu.Unlock()
		return
	}
	sharedSitesMu.Unlock()

	if err := ensureSitesDirWritable(filepath.Dir(targetPath)); err != nil {
		logger.Warn("sites cache directory not writable; falling back to in-memory cache",
			logging.KeyEvent, "sites_cache_fallback_memory",
			"path", targetPath,
			logging.KeyErr, err,
		)
		return
	}

	known, err := loadSitesFile(targetPath)
	if err != nil {
		logger.Warn("failed to load persisted sites cache; continuing with in-memory cache",
			logging.KeyEvent, "sites_cache_load_failed",
			"path", targetPath,
			logging.KeyErr, err,
		)
	} else if hasSitesKnown(known) {
		sharedRelaySites.Know(known)
		logger.Info("loaded persisted relay sites cache",
			logging.KeyEvent, "sites_cache_loaded",
			"path", targetPath,
			"cut_entries", len(known.Cut),
			"port_servers", len(known.Ports),
			"thirds_entries", len(known.Thirds),
		)
	}

	sharedSitesMu.Lock()
	sharedSitesPath = targetPath
	sharedSitesLogger = logger
	sharedSitesMu.Unlock()
}

func persistSharedRelaySites(known relay.SitesKnown) {
	sharedSitesMu.Lock()
	path := sharedSitesPath
	logger := sharedSitesLogger
	sharedSitesMu.Unlock()

	if path == "" {
		return
	}
	if logger == nil {
		logger = slog.Default().With(logging.KeyComponent, "outbound/tsubasa/sites")
	}
	if err := saveSitesFile(path, known); err != nil {
		logger.Warn("failed to persist relay sites cache",
			logging.KeyEvent, "sites_cache_save_failed",
			"path", path,
			"cut_entries", len(known.Cut),
			"port_servers", len(known.Ports),
			logging.KeyErr, err,
		)
		return
	}
	logger.Debug("persisted relay sites cache",
		logging.KeyEvent, "sites_cache_saved",
		"path", path,
		"cut_entries", len(known.Cut),
		"port_servers", len(known.Ports),
	)
}

func newPersistentSites(path string) (*relay.Sites, error) {
	logger := slog.Default().With(logging.KeyComponent, "outbound/tsubasa/sites")
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return new(relay.Sites), nil
	}
	if err := ensureSitesDirWritable(filepath.Dir(cleanPath)); err != nil {
		logger.Warn("sites cache directory not writable; falling back to in-memory cache",
			logging.KeyEvent, "sites_cache_fallback_memory",
			"path", cleanPath,
			logging.KeyErr, err,
		)
		return new(relay.Sites), err
	}

	s := &relay.Sites{
		Save: func(known relay.SitesKnown) {
			if saveErr := saveSitesFile(cleanPath, known); saveErr != nil {
				logger.Warn("failed to persist relay sites cache",
					logging.KeyEvent, "sites_cache_save_failed",
					"path", cleanPath,
					"cut_entries", len(known.Cut),
					"port_servers", len(known.Ports),
					logging.KeyErr, saveErr,
				)
				return
			}
			logger.Debug("persisted relay sites cache",
				logging.KeyEvent, "sites_cache_saved",
				"path", cleanPath,
				"cut_entries", len(known.Cut),
				"port_servers", len(known.Ports),
			)
		},
	}

	known, err := loadSitesFile(cleanPath)
	if err != nil {
		logger.Warn("failed to load persisted sites cache",
			logging.KeyEvent, "sites_cache_load_failed",
			"path", cleanPath,
			logging.KeyErr, err,
		)
		return s, err
	}
	if hasSitesKnown(known) {
		s.Know(known)
		logger.Info("loaded persisted relay sites cache",
			logging.KeyEvent, "sites_cache_loaded",
			"path", cleanPath,
			"cut_entries", len(known.Cut),
			"port_servers", len(known.Ports),
			"thirds_entries", len(known.Thirds),
		)
	}
	return s, nil
}

func ensureSitesDirWritable(dir string) error {
	if err := os.MkdirAll(dir, sitesDirMode); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tsubasa-sites-probe-*")
	if err != nil {
		return err
	}
	probeName := tmp.Name()
	_ = tmp.Close()
	_ = os.Remove(probeName)
	return nil
}

func sanitizeSitesKnown(in relay.SitesKnown, now time.Time) relay.SitesKnown {
	var out relay.SitesKnown
	if len(in.Cut) > 0 {
		cut := make(map[string]time.Time, len(in.Cut))
		for rawName, at := range in.Cut {
			name := strings.TrimSpace(rawName)
			if name == "" || strings.ContainsAny(name, " \t\r\n\x00") {
				continue
			}
			if at.IsZero() || now.Sub(at) > sitesCutMaxAge {
				continue
			}
			cut[name] = at.UTC()
		}
		if len(cut) > 0 {
			out.Cut = cut
		}
	}
	if len(in.Ports) > 0 {
		type portEntry struct {
			server string
			ports  []uint16
		}
		entries := make([]portEntry, 0, len(in.Ports))
		for rawServer, rawPorts := range in.Ports {
			server := strings.TrimSpace(rawServer)
			if server == "" || strings.ContainsAny(server, " \t\r\n\x00") || len(rawPorts) == 0 {
				continue
			}
			cleaned := make([]uint16, 0, len(rawPorts))
			for _, port := range rawPorts {
				if port == 0 || slices.Contains(cleaned, port) {
					continue
				}
				cleaned = append(cleaned, port)
			}
			if len(cleaned) > 0 {
				entries = append(entries, portEntry{server: server, ports: cleaned})
			}
		}
		slices.SortFunc(entries, func(a, b portEntry) int {
			return strings.Compare(a.server, b.server)
		})
		portsMap := make(map[string][]uint16, min(len(entries), sitesMaxPortsEntries))
		for _, e := range entries {
			if _, exists := portsMap[e.server]; exists {
				continue
			}
			if len(portsMap) >= sitesMaxPortsEntries {
				break
			}
			portsMap[e.server] = e.ports
		}
		if len(portsMap) > 0 {
			out.Ports = portsMap
		}
	}
	if len(in.Thirds) > 0 {
		type thirdEntry struct {
			server string
			local  string
		}
		entries := make([]thirdEntry, 0, len(in.Thirds))
		for rawServer, rawLocal := range in.Thirds {
			server := strings.TrimSpace(rawServer)
			local := strings.TrimSpace(rawLocal)
			if server == "" || local == "" || strings.ContainsAny(server, " \t\r\n\x00") || strings.ContainsAny(local, " \t\r\n\x00") {
				continue
			}
			entries = append(entries, thirdEntry{server: server, local: local})
		}
		slices.SortFunc(entries, func(a, b thirdEntry) int {
			return strings.Compare(a.server, b.server)
		})
		thirdsMap := make(map[string]string, min(len(entries), sitesMaxPortsEntries))
		for _, e := range entries {
			if _, exists := thirdsMap[e.server]; exists {
				continue
			}
			if len(thirdsMap) >= sitesMaxPortsEntries {
				break
			}
			thirdsMap[e.server] = e.local
		}
		if len(thirdsMap) > 0 {
			out.Thirds = thirdsMap
		}
	}
	return out
}

func hasSitesKnown(k relay.SitesKnown) bool {
	return len(k.Cut) > 0 || len(k.Ports) > 0 || len(k.Thirds) > 0
}

func loadSitesFile(path string) (relay.SitesKnown, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return relay.SitesKnown{}, nil
		}
		return relay.SitesKnown{}, err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return relay.SitesKnown{}, nil
	}
	var parsed relay.SitesKnown
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return relay.SitesKnown{}, fmt.Errorf("decode sites cache json: %w", err)
	}
	return sanitizeSitesKnown(parsed, time.Now()), nil
}

func saveSitesFile(path string, known relay.SitesKnown) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, sitesDirMode); err != nil {
		return fmt.Errorf("mkdir sites dir: %w", err)
	}
	cleaned := sanitizeSitesKnown(known, time.Now())
	payload, err := json.MarshalIndent(cleaned, "", "  ")
	if err != nil {
		return fmt.Errorf("encode sites cache json: %w", err)
	}
	payload = append(payload, '\n')

	tmp, err := os.CreateTemp(dir, ".tsubasa-sites-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp sites file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(sitesFileMode); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp sites file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp sites file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp sites file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp sites file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("rename temp sites file: %w", err)
	}
	cleanup = false
	return nil
}

func sortedCutSites(s *relay.Sites) []string {
	if s == nil {
		return nil
	}
	cut := s.Cut()
	if len(cut) == 0 {
		return nil
	}
	names := make([]string, 0, len(cut))
	for name := range cut {
		names = append(names, name)
	}
	slices.Sort(names)
	return names
}
