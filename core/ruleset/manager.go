package ruleset

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"

	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

type Cadence string

const (
	CadenceManual Cadence = "manual"
	CadenceDaily  Cadence = "daily"
	CadenceWeekly Cadence = "weekly"
)

type Origin string

const (
	OriginBaseline Origin = "baseline"
	OriginRemote   Origin = "remote"
)

const (
	defaultMaxBodyBytes   int64 = 32 << 20
	defaultRequestTimeout       = 30 * time.Second
	manifestFileName            = "manifest.json"
	maxChecksumBodyBytes  int64 = 4096
	initialRetryBackoff         = time.Minute
	maxRetryBackoff             = time.Hour
	maxHTTPRedirects            = 5
)

type SourceSpec struct {
	Tag              string
	URL              string
	Format           string
	SHA256           string
	SHA256URL        string
	FallbackBaseline []byte
	Custom           bool
}

type Record struct {
	Tag           string    `json:"tag"`
	Path          string    `json:"path"`
	URL           string    `json:"url"`
	Format        string    `json:"format,omitempty"`
	Custom        bool      `json:"custom,omitempty"`
	Origin        Origin    `json:"origin"`
	SHA256        string    `json:"sha256"`
	ETag          string    `json:"etag,omitempty"`
	Size          int64     `json:"size"`
	UpdatedAt     time.Time `json:"updated_at"`
	LastAttemptAt time.Time `json:"last_attempt_at,omitzero"`
	LastError     string    `json:"last_error,omitempty"`
}

type Config struct {
	Dir            string
	Cadence        Cadence
	Sources        []SourceSpec
	HTTPClient     *http.Client
	MaxBodyBytes   int64
	RequestTimeout time.Duration
	Logger         *slog.Logger
	OnUpdated      func(Record)
}

func DefaultSources() []SourceSpec {
	return []SourceSpec{
		{
			Tag: TagGeositeCN,
			URL: "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs",
		},
		{
			Tag: TagGeoIPCN,
			URL: "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs",
		},
		{
			Tag: TagGeositeAI,
			URL: "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/category-ai-!cn.srs",
		},
	}
}

func ParseCadence(raw string) (Cadence, error) {
	switch Cadence(strings.ToLower(strings.TrimSpace(raw))) {
	case "", CadenceWeekly:
		return CadenceWeekly, nil
	case CadenceDaily:
		return CadenceDaily, nil
	case CadenceManual:
		return CadenceManual, nil
	default:
		return "", fmt.Errorf("unsupported ruleset update cadence %q", raw)
	}
}

func (c Cadence) Interval() time.Duration {
	switch c {
	case CadenceDaily:
		return 24 * time.Hour
	case CadenceWeekly:
		return 7 * 24 * time.Hour
	default:
		return 0
	}
}

type Manager struct {
	dir            string
	cadence        Cadence
	httpClient     *http.Client
	requireHTTPS   bool
	maxBodyBytes   int64
	requestTimeout time.Duration
	logger         *slog.Logger
	onUpdated      func(Record)

	mu          sync.RWMutex
	sources     []SourceSpec
	sourceByTag map[string]SourceSpec
	tagMu       map[string]*sync.Mutex
	records     map[string]Record
	failCounts  map[string]int

	manifestMu sync.Mutex

	schedMu   sync.Mutex
	schedStop context.CancelFunc
	schedDone chan struct{}
}

func NewManager(cfg Config) (*Manager, error) {
	dir := strings.TrimSpace(cfg.Dir)
	if dir == "" {
		return nil, errors.New("ruleset directory must not be empty")
	}
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("resolve ruleset directory: %w", err)
	}

	cadence, err := ParseCadence(string(cfg.Cadence))
	if err != nil {
		return nil, err
	}

	sources := cfg.Sources
	if len(sources) == 0 {
		sources = DefaultSources()
	}

	requireHTTPS := cfg.HTTPClient == nil
	copied := make([]SourceSpec, 0, len(sources))
	byTag := make(map[string]SourceSpec, len(sources))
	tagMu := make(map[string]*sync.Mutex, len(sources))
	for _, src := range sources {
		tag := strings.TrimSpace(src.Tag)
		if !isValidTag(tag) {
			return nil, fmt.Errorf("invalid ruleset tag %q", src.Tag)
		}
		if _, dup := byTag[tag]; dup {
			return nil, fmt.Errorf("duplicate ruleset tag %q", tag)
		}
		norm := src
		norm.Tag = tag
		norm.URL = strings.TrimSpace(src.URL)
		normFormat, fmtErr := NormalizeFormat(src.Format)
		if fmtErr != nil {
			return nil, fmt.Errorf("ruleset %q invalid format: %w", tag, fmtErr)
		}
		norm.Format = normFormat
		norm.SHA256 = strings.ToLower(strings.TrimSpace(src.SHA256))
		norm.SHA256URL = strings.TrimSpace(src.SHA256URL)
		if norm.URL != "" {
			if urlErr := validateRemoteURL(norm.URL, requireHTTPS); urlErr != nil {
				return nil, fmt.Errorf("ruleset %q invalid url: %w", tag, urlErr)
			}
		}
		if norm.SHA256URL != "" {
			if urlErr := validateRemoteURL(norm.SHA256URL, requireHTTPS); urlErr != nil {
				return nil, fmt.Errorf("ruleset %q invalid sha256_url: %w", tag, urlErr)
			}
		}
		if norm.SHA256 != "" {
			if hexErr := validateSHA256Hex(norm.SHA256); hexErr != nil {
				return nil, fmt.Errorf("ruleset %q invalid sha256: %w", tag, hexErr)
			}
		}
		copied = append(copied, norm)
		byTag[tag] = norm
		tagMu[tag] = &sync.Mutex{}
	}

	timeout := cfg.RequestTimeout
	if timeout <= 0 {
		timeout = defaultRequestTimeout
	}
	httpClient := cfg.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{
			Timeout: timeout,
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if len(via) >= maxHTTPRedirects {
					return errors.New("stopped after too many redirects")
				}
				if req.URL.Scheme != "https" {
					return fmt.Errorf("refusing redirect to non-https URL %q", req.URL.Redacted())
				}
				return nil
			},
		}
	}
	maxBody := cfg.MaxBodyBytes
	if maxBody <= 0 {
		maxBody = defaultMaxBodyBytes
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}

	return &Manager{
		dir:            absDir,
		cadence:        cadence,
		sources:        copied,
		sourceByTag:    byTag,
		tagMu:          tagMu,
		httpClient:     httpClient,
		requireHTTPS:   requireHTTPS,
		maxBodyBytes:   maxBody,
		requestTimeout: timeout,
		logger:         logger,
		onUpdated:      cfg.OnUpdated,
		records:        make(map[string]Record, len(copied)),
		failCounts:     make(map[string]int, len(copied)),
	}, nil
}

func (m *Manager) Cadence() Cadence {
	return m.cadence
}

func (m *Manager) Dir() string {
	return m.dir
}

func (m *Manager) EnsureBaseline(ctx context.Context) ([]Record, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(m.dir, 0o750); err != nil {
		return nil, fmt.Errorf("create ruleset directory: %w", err)
	}

	persisted := m.loadManifest()
	sources := m.snapshotSources()
	out := make([]Record, 0, len(sources))

	for _, src := range sources {
		mu := m.lockForTag(src.Tag)
		mu.Lock()
		rec, err := m.ensureOneBaseline(ctx, src, persisted)
		mu.Unlock()
		if err != nil {
			return nil, err
		}
		if rec.Tag != "" {
			out = append(out, rec)
		}
	}

	if err := m.saveManifest(); err != nil {
		return nil, fmt.Errorf("persist ruleset manifest: %w", err)
	}
	return out, nil
}

func (m *Manager) ensureOneBaseline(ctx context.Context, src SourceSpec, persisted map[string]Record) (Record, error) {
	targetPath := m.filePathFor(src.Tag)
	if existingData, readErr := readFileLimited(targetPath, m.maxBodyBytes); readErr == nil {
		if validErr := ValidateSRS(ctx, existingData); validErr == nil {
			rec := persisted[src.Tag]
			rec.Tag = src.Tag
			rec.Path = targetPath
			rec.URL = src.URL
			if rec.Format == "" {
				rec.Format = src.Format
			}
			rec.Custom = src.Custom
			rec.SHA256 = sha256Hex(existingData)
			rec.Size = int64(len(existingData))
			if rec.Origin == "" {
				if src.Custom {
					rec.Origin = OriginRemote
				} else {
					rec.Origin = OriginBaseline
				}
			}
			if rec.UpdatedAt.IsZero() {
				rec.UpdatedAt = time.Now().UTC()
			}
			m.setRecord(rec, true)
			return rec, nil
		}
		if src.Custom {
			m.logger.Warn(
				"corrupted local custom ruleset ignored until next sync",
				logging.KeyEvent, "ruleset_custom_corrupt",
				"tag", src.Tag,
			)
		} else {
			m.logger.Warn(
				"corrupted local ruleset replaced with cold-start baseline",
				logging.KeyEvent, "ruleset_baseline_restore",
				"tag", src.Tag,
			)
		}
	}

	if src.Custom && len(src.FallbackBaseline) == 0 {
		rec := persisted[src.Tag]
		rec.Tag = src.Tag
		rec.Path = targetPath
		rec.URL = src.URL
		rec.Format = src.Format
		rec.Custom = true
		m.setRecord(rec, true)
		return rec, nil
	}

	baselineData, err := resolveBaselineBytes(src)
	if err != nil {
		return Record{}, fmt.Errorf("resolve cold-start baseline for %q: %w", src.Tag, err)
	}
	if err := ValidateSRS(ctx, baselineData); err != nil {
		return Record{}, fmt.Errorf("validate cold-start baseline for %q: %w", src.Tag, err)
	}
	if err := writeFileAtomic(targetPath, baselineData); err != nil {
		return Record{}, fmt.Errorf("materialize baseline %q: %w", src.Tag, err)
	}

	rec := Record{
		Tag:       src.Tag,
		Path:      targetPath,
		URL:       src.URL,
		Format:    FormatBinary,
		Custom:    src.Custom,
		Origin:    OriginBaseline,
		SHA256:    sha256Hex(baselineData),
		Size:      int64(len(baselineData)),
		UpdatedAt: time.Now().UTC(),
	}
	m.setRecord(rec, true)
	m.logger.Info(
		"materialized cold-start ruleset baseline",
		logging.KeyEvent, "ruleset_baseline_ready",
		"tag", src.Tag,
		"size", rec.Size,
	)
	return rec, nil
}

func (m *Manager) UpdateOne(ctx context.Context, tag string) (Record, error) {
	src, ok := m.sourceSpec(tag)
	if !ok {
		return Record{}, fmt.Errorf("unknown ruleset tag %q", tag)
	}
	if src.URL == "" {
		return Record{}, fmt.Errorf("ruleset %q has no remote url configured", tag)
	}

	rec, changed, err := m.fetchAndApply(ctx, src)
	if err == nil && changed && m.onUpdated != nil {
		m.onUpdated(rec)
	}
	return rec, err
}

func (m *Manager) UpdateAll(ctx context.Context) (map[string]Record, error) {
	sources := m.snapshotSources()
	results := make(map[string]Record, len(sources))
	var errs []error
	for _, src := range sources {
		if ctx.Err() != nil {
			errs = append(errs, ctx.Err())
			break
		}
		if src.URL == "" {
			if rec, ok := m.record(src.Tag); ok {
				results[src.Tag] = rec
			}
			continue
		}
		rec, changed, err := m.fetchAndApply(ctx, src)
		results[src.Tag] = rec
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", src.Tag, err))
			continue
		}
		if changed && m.onUpdated != nil {
			m.onUpdated(rec)
		}
	}
	return results, errors.Join(errs...)
}

func (m *Manager) fetchAndApply(ctx context.Context, src SourceSpec) (Record, bool, error) {
	attemptAt := time.Now().UTC()
	prev, _ := m.record(src.Tag)
	targetPath := m.filePathFor(src.Tag)

	recordFailure := func(err error) (Record, bool, error) {
		if errors.Is(err, context.Canceled) && ctx.Err() != nil {
			latest, _ := m.record(src.Tag)
			return latest, false, err
		}
		mu := m.lockForTag(src.Tag)
		mu.Lock()
		if _, stillRegistered := m.sourceSpec(src.Tag); !stillRegistered {
			mu.Unlock()
			return Record{}, false, fmt.Errorf("ruleset %q was deleted during update", src.Tag)
		}
		latest, _ := m.record(src.Tag)
		latest.Tag = src.Tag
		latest.Path = targetPath
		latest.URL = src.URL
		if latest.Format == "" {
			latest.Format = src.Format
		}
		latest.Custom = src.Custom
		latest.LastAttemptAt = attemptAt
		latest.LastError = err.Error()
		m.setRecord(latest, false)
		mu.Unlock()
		_ = m.saveManifest()
		m.logger.Warn(
			"ruleset remote update failed; keeping existing file",
			logging.KeyEvent, "ruleset_update_failed",
			"tag", src.Tag,
			logging.KeyErr, err,
		)
		return latest, false, err
	}

	reqCtx, cancel := context.WithTimeout(ctx, m.requestTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, src.URL, nil)
	if err != nil {
		return recordFailure(fmt.Errorf("build request: %w", err))
	}
	if m.canSendETag(src, prev, targetPath) {
		req.Header.Set("If-None-Match", prev.ETag)
	}

	resp, err := m.httpClient.Do(req)
	if err != nil {
		return recordFailure(fmt.Errorf("fetch remote ruleset: %w", err))
	}
	defer resp.Body.Close()

	switch resp.StatusCode {
	case http.StatusNotModified:
		mu := m.lockForTag(src.Tag)
		mu.Lock()
		if _, stillRegistered := m.sourceSpec(src.Tag); !stillRegistered {
			mu.Unlock()
			return Record{}, false, fmt.Errorf("ruleset %q was deleted during update", src.Tag)
		}
		updated := prev
		updated.Tag = src.Tag
		updated.Path = targetPath
		updated.URL = src.URL
		if updated.Format == "" {
			updated.Format = src.Format
		}
		updated.Custom = src.Custom
		updated.UpdatedAt = attemptAt
		updated.LastAttemptAt = attemptAt
		updated.LastError = ""
		m.setRecord(updated, true)
		mu.Unlock()
		_ = m.saveManifest()
		m.logger.Info("ruleset unchanged on remote", logging.KeyEvent, "ruleset_not_modified", "tag", src.Tag)
		return updated, false, nil
	case http.StatusOK:
	default:
		return recordFailure(fmt.Errorf("unexpected HTTP status %d", resp.StatusCode))
	}

	data, err := readLimited(resp.Body, m.maxBodyBytes)
	if err != nil {
		return recordFailure(fmt.Errorf("read remote ruleset: %w", err))
	}

	rawSum := sha256Hex(data)
	expectedSum, err := m.resolveExpectedSHA256(reqCtx, src)
	if err != nil {
		return recordFailure(err)
	}
	if expectedSum != "" && subtle.ConstantTimeCompare([]byte(rawSum), []byte(expectedSum)) != 1 {
		return recordFailure(fmt.Errorf("sha256 mismatch: expected %s, got %s", expectedSum, rawSum))
	}

	effectiveFormat := src.Format
	if effectiveFormat == "" {
		effectiveFormat = inferFormatFromURL(src.URL)
	}
	compiledSRS, resolvedFormat, err := validateAndCompileRuleSetWithFormat(reqCtx, data, effectiveFormat)
	if err != nil {
		return recordFailure(fmt.Errorf("invalid ruleset payload: %w", err))
	}

	storedSum := rawSum
	if resolvedFormat == FormatSource {
		storedSum = sha256Hex(compiledSRS)
	}

	mu := m.lockForTag(src.Tag)
	mu.Lock()
	if _, stillRegistered := m.sourceSpec(src.Tag); !stillRegistered {
		mu.Unlock()
		return Record{}, false, fmt.Errorf("ruleset %q was deleted during update", src.Tag)
	}
	if err := os.MkdirAll(m.dir, 0o750); err != nil {
		mu.Unlock()
		return recordFailure(fmt.Errorf("ensure ruleset dir: %w", err))
	}
	if err := writeFileAtomic(targetPath, compiledSRS); err != nil {
		mu.Unlock()
		return recordFailure(fmt.Errorf("atomic replace ruleset: %w", err))
	}
	rec := Record{
		Tag:           src.Tag,
		Path:          targetPath,
		URL:           src.URL,
		Format:        resolvedFormat,
		Custom:        src.Custom,
		Origin:        OriginRemote,
		SHA256:        storedSum,
		ETag:          strings.TrimSpace(resp.Header.Get("ETag")),
		Size:          int64(len(compiledSRS)),
		UpdatedAt:     attemptAt,
		LastAttemptAt: attemptAt,
	}
	m.setRecord(rec, true)
	mu.Unlock()

	if err := m.saveManifest(); err != nil {
		return rec, true, fmt.Errorf("persist ruleset manifest: %w", err)
	}
	m.logger.Info(
		"updated ruleset atomically",
		logging.KeyEvent, "ruleset_updated",
		"tag", src.Tag,
		"size", rec.Size,
		"sha256", rec.SHA256,
	)
	return rec, true, nil
}

func (m *Manager) canSendETag(src SourceSpec, prev Record, targetPath string) bool {
	if prev.Origin != OriginRemote || prev.ETag == "" {
		return false
	}
	if src.SHA256 != "" && prev.SHA256 != src.SHA256 {
		return false
	}
	if _, err := os.Stat(targetPath); err != nil {
		return false
	}
	return true
}

func (m *Manager) resolveExpectedSHA256(ctx context.Context, src SourceSpec) (string, error) {
	if src.SHA256 != "" {
		return src.SHA256, nil
	}
	if src.SHA256URL == "" {
		return "", nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, src.SHA256URL, nil)
	if err != nil {
		return "", fmt.Errorf("build checksum request: %w", err)
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return "", fmt.Errorf("fetch checksum: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("checksum HTTP status %d", resp.StatusCode)
	}
	body, err := readLimited(resp.Body, maxChecksumBodyBytes)
	if err != nil {
		return "", fmt.Errorf("read checksum: %w", err)
	}
	fields := strings.Fields(string(body))
	if len(fields) == 0 {
		return "", errors.New("empty checksum response")
	}
	digest := strings.ToLower(fields[0])
	if err := validateSHA256Hex(digest); err != nil {
		return "", fmt.Errorf("parse remote checksum: %w", err)
	}
	return digest, nil
}

func (m *Manager) Start(ctx context.Context) {
	interval := m.cadence.Interval()
	if interval <= 0 {
		return
	}
	m.schedMu.Lock()
	defer m.schedMu.Unlock()
	if m.schedStop != nil {
		return
	}
	runCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	m.schedStop = cancel
	m.schedDone = done
	go m.schedulerLoop(runCtx, interval, done)
}

func (m *Manager) Close() error {
	m.schedMu.Lock()
	stop := m.schedStop
	done := m.schedDone
	m.schedStop = nil
	m.schedDone = nil
	m.schedMu.Unlock()
	if stop != nil {
		stop()
		<-done
	}
	return nil
}

func (m *Manager) schedulerLoop(ctx context.Context, interval time.Duration, done chan struct{}) {
	defer close(done)
	for {
		wait := m.nextWaitDuration(interval)
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		_, _ = m.UpdateAll(ctx)
	}
}

func (m *Manager) nextWaitDuration(interval time.Duration) time.Duration {
	now := time.Now().UTC()
	next := now.Add(interval)
	m.mu.RLock()
	for _, src := range m.sources {
		if src.URL == "" {
			continue
		}
		rec, ok := m.records[src.Tag]
		if !ok || rec.UpdatedAt.IsZero() {
			if failures := m.failCounts[src.Tag]; failures > 0 && !rec.LastAttemptAt.IsZero() {
				due := rec.LastAttemptAt.Add(retryBackoff(failures))
				if due.Before(next) {
					next = due
				}
				continue
			}
			next = now
			break
		}
		due := rec.UpdatedAt.Add(interval)
		if rec.LastError != "" && !rec.LastAttemptAt.IsZero() {
			retryDue := rec.LastAttemptAt.Add(retryBackoff(m.failCounts[src.Tag]))
			if retryDue.After(due) {
				due = retryDue
			}
		}
		if due.Before(next) {
			next = due
		}
	}
	m.mu.RUnlock()

	wait := time.Until(next)
	if wait < time.Second {
		return time.Second
	}
	return wait
}

func retryBackoff(failures int) time.Duration {
	if failures <= 1 {
		return initialRetryBackoff
	}
	shift := min(failures-1, 6)
	d := initialRetryBackoff << shift
	return min(d, maxRetryBackoff)
}

func (m *Manager) Snapshot() []Record {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]Record, 0, len(m.sources))
	for _, src := range m.sources {
		if rec, ok := m.records[src.Tag]; ok {
			out = append(out, rec)
		}
	}
	return out
}

func (m *Manager) Path(tag string) (string, bool) {
	if _, ok := m.sourceSpec(tag); !ok {
		return "", false
	}
	return m.filePathFor(tag), true
}

func (m *Manager) RuleSetOptions() []option.RuleSet {
	sources := m.snapshotSources()
	opts := make([]option.RuleSet, 0, len(sources))
	for _, src := range sources {
		opts = append(opts, option.RuleSet{
			Type:   C.RuleSetTypeLocal,
			Tag:    []string{src.Tag},
			Format: C.RuleSetFormatBinary,
			LocalOptions: option.LocalRuleSet{
				Path: m.filePathFor(src.Tag),
			},
		})
	}
	return opts
}

func (m *Manager) UpsertCustomSources(customSources []CustomSourceInput) error {
	specs, err := buildSourcesFromInputs(false, customSources, m.requireHTTPS)
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, spec := range specs {
		if existing, exists := m.sourceByTag[spec.Tag]; exists {
			if !existing.Custom {
				return fmt.Errorf("cannot overwrite builtin ruleset %q", spec.Tag)
			}
			m.sourceByTag[spec.Tag] = spec
			for i := range m.sources {
				if m.sources[i].Tag == spec.Tag {
					m.sources[i] = spec
					break
				}
			}
		} else {
			m.sources = append(m.sources, spec)
			m.sourceByTag[spec.Tag] = spec
			if m.tagMu[spec.Tag] == nil {
				m.tagMu[spec.Tag] = &sync.Mutex{}
			}
		}
	}
	return nil
}

func (m *Manager) DeleteCustom(tag string) error {
	trimmed := strings.TrimSpace(tag)
	if err := ValidateTag(trimmed); err != nil {
		return err
	}
	if IsBuiltinTag(trimmed) {
		return fmt.Errorf("cannot delete builtin ruleset %q", trimmed)
	}
	mu := m.lockForTag(trimmed)
	mu.Lock()
	defer mu.Unlock()

	if err := DeleteCustomFile(m.dir, trimmed); err != nil {
		return err
	}
	m.mu.Lock()
	delete(m.sourceByTag, trimmed)
	delete(m.records, trimmed)
	delete(m.failCounts, trimmed)
	filtered := make([]SourceSpec, 0, len(m.sources))
	for _, src := range m.sources {
		if src.Tag != trimmed {
			filtered = append(filtered, src)
		}
	}
	m.sources = filtered
	m.mu.Unlock()
	return m.saveManifest()
}

func (m *Manager) ControlRoutes(_ adapter.OutboundManager) map[string]http.Handler {
	return map[string]http.Handler{
		"/tsubasax/rulesets":        http.HandlerFunc(m.handleRulesets),
		"/tsubasax/rulesets/update": http.HandlerFunc(m.handleUpdate),
		"/tsubasax/rulesets/sync":   http.HandlerFunc(m.handleSync),
	}
}

func (m *Manager) handleRulesets(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"cadence":  m.cadence,
			"rulesets": m.Snapshot(),
		})
	case http.MethodDelete:
		tag := strings.TrimSpace(r.URL.Query().Get("tag"))
		if tag == "" {
			writeJSONError(w, http.StatusBadRequest, "missing tag query parameter")
			return
		}
		if err := m.DeleteCustom(tag); err != nil {
			writeJSONError(w, http.StatusBadRequest, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(DeleteResponse{
			Tag:     tag,
			Deleted: true,
		})
	default:
		w.Header().Set("Allow", "GET, DELETE")
		writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (m *Manager) handleSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	var payload struct {
		CustomSources []CustomSourceInput `json:"custom_sources,omitempty"`
		Tags          []string            `json:"tags,omitempty"`
	}
	if r.Body != nil {
		raw, err := readLimited(r.Body, 1<<20)
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, err.Error())
			return
		}
		if len(strings.TrimSpace(string(raw))) > 0 {
			if err := json.Unmarshal(raw, &payload); err != nil {
				writeJSONError(w, http.StatusBadRequest, "invalid json body: "+err.Error())
				return
			}
		}
	}
	if len(payload.CustomSources) > 0 {
		if err := m.UpsertCustomSources(payload.CustomSources); err != nil {
			writeJSONError(w, http.StatusBadRequest, err.Error())
			return
		}
	}

	targetTags := make([]string, 0)
	if len(payload.Tags) > 0 {
		for _, rawTag := range payload.Tags {
			t := strings.TrimSpace(rawTag)
			if t == "" {
				continue
			}
			if _, ok := m.sourceSpec(t); !ok {
				writeJSONError(w, http.StatusNotFound, fmt.Sprintf("ruleset %q not found", t))
				return
			}
			if !slices.Contains(targetTags, t) {
				targetTags = append(targetTags, t)
			}
		}
	} else {
		for _, src := range m.snapshotSources() {
			if src.URL != "" {
				targetTags = append(targetTags, src.Tag)
			}
		}
	}

	errs := make(map[string]string)
	for _, tag := range targetTags {
		if _, err := m.UpdateOne(r.Context(), tag); err != nil {
			errs[tag] = err.Error()
		}
	}
	resp := SyncResponse{
		Rulesets: m.Snapshot(),
	}
	if len(errs) > 0 {
		resp.Errors = errs
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if len(errs) > 0 {
		w.WriteHeader(http.StatusBadGateway)
	}
	_ = json.NewEncoder(w).Encode(resp)
}

func (m *Manager) handleUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	tag := strings.TrimSpace(r.URL.Query().Get("tag"))
	if tag != "" {
		if _, ok := m.sourceSpec(tag); !ok {
			writeJSONError(w, http.StatusNotFound, "ruleset not found")
			return
		}
		rec, err := m.UpdateOne(r.Context(), tag)
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		if err != nil {
			w.WriteHeader(http.StatusBadGateway)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"error":   err.Error(),
				"ruleset": rec,
			})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ruleset": rec,
		})
		return
	}

	results, err := m.UpdateAll(r.Context())
	sources := m.snapshotSources()
	ordered := make([]Record, 0, len(results))
	for _, src := range sources {
		if rec, ok := results[src.Tag]; ok {
			ordered = append(ordered, rec)
		}
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if err != nil {
		w.WriteHeader(http.StatusBadGateway)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"error":    err.Error(),
			"rulesets": ordered,
		})
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]any{
		"rulesets": ordered,
	})
}

func (m *Manager) sourceSpec(tag string) (SourceSpec, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	src, ok := m.sourceByTag[tag]
	return src, ok
}

func (m *Manager) snapshotSources() []SourceSpec {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return slices.Clone(m.sources)
}

func (m *Manager) lockForTag(tag string) *sync.Mutex {
	m.mu.Lock()
	defer m.mu.Unlock()
	mu := m.tagMu[tag]
	if mu == nil {
		mu = &sync.Mutex{}
		m.tagMu[tag] = mu
	}
	return mu
}

func (m *Manager) filePathFor(tag string) string {
	return filepath.Join(m.dir, tag+".srs")
}

func (m *Manager) record(tag string) (Record, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	rec, ok := m.records[tag]
	return rec, ok
}

func (m *Manager) setRecord(rec Record, succeeded bool) {
	m.mu.Lock()
	m.records[rec.Tag] = rec
	if succeeded {
		m.failCounts[rec.Tag] = 0
	} else {
		m.failCounts[rec.Tag]++
	}
	m.mu.Unlock()
}

func (m *Manager) loadManifest() map[string]Record {
	manifestPath := filepath.Join(m.dir, manifestFileName)
	raw, err := readFileLimited(manifestPath, m.maxBodyBytes)
	if err != nil {
		return map[string]Record{}
	}
	var payload struct {
		Records []Record `json:"records"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return map[string]Record{}
	}
	out := make(map[string]Record, len(payload.Records))
	for _, rec := range payload.Records {
		if rec.Tag != "" {
			out[rec.Tag] = rec
		}
	}
	return out
}

func (m *Manager) saveManifest() error {
	m.manifestMu.Lock()
	defer m.manifestMu.Unlock()

	records := m.Snapshot()
	slices.SortFunc(records, func(a, b Record) int {
		return strings.Compare(a.Tag, b.Tag)
	})
	payload := struct {
		Cadence Cadence  `json:"cadence"`
		Records []Record `json:"records"`
	}{
		Cadence: m.cadence,
		Records: records,
	}
	encoded, err := json.MarshalIndent(payload, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(m.dir, manifestFileName), encoded)
}

func resolveBaselineBytes(src SourceSpec) ([]byte, error) {
	if len(src.FallbackBaseline) > 0 {
		return src.FallbackBaseline, nil
	}
	builtin, ok, err := BuiltinBaseline(src.Tag)
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, fmt.Errorf("no cold-start baseline registered for %q", src.Tag)
	}
	return builtin, nil
}

func writeFileAtomic(targetPath string, data []byte) error {
	dir := filepath.Dir(targetPath)
	tmp, err := os.CreateTemp(dir, ".srs-tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if runtime.GOOS != "windows" {
		if err := tmp.Chmod(0o600); err != nil {
			_ = tmp.Close()
			return err
		}
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}

	var renameErr error
	attempts := 1
	if runtime.GOOS == "windows" {
		attempts = 5
	}
	for attempt := range attempts {
		renameErr = os.Rename(tmpPath, targetPath)
		if renameErr == nil {
			cleanup = false
			return nil
		}
		if attempt+1 < attempts {
			time.Sleep(20 * time.Millisecond)
		}
	}
	return renameErr
}

func readFileLimited(path string, maxBytes int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return readLimited(f, maxBytes)
}

func readLimited(r io.Reader, maxBytes int64) ([]byte, error) {
	limited := io.LimitReader(r, maxBytes+1)
	data, err := io.ReadAll(limited)
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("response exceeds maximum allowed size (%d bytes)", maxBytes)
	}
	return data, nil
}

func isValidTag(tag string) bool {
	if tag == "" || strings.HasPrefix(tag, ".") || strings.Contains(tag, "..") {
		return false
	}
	for _, r := range tag {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '-', r == '_', r == '.':
		default:
			return false
		}
	}
	return true
}

func validateRemoteURL(raw string, requireHTTPS bool) error {
	u, err := url.Parse(raw)
	if err != nil {
		return err
	}
	if u.Host == "" {
		return errors.New("missing host")
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return nil
	case "http":
		if requireHTTPS {
			return errors.New("remote ruleset URL must use https")
		}
		return nil
	default:
		return fmt.Errorf("unsupported URL scheme %q", u.Scheme)
	}
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func validateSHA256Hex(s string) error {
	decoded, err := hex.DecodeString(s)
	if err != nil {
		return err
	}
	if len(decoded) != sha256.Size {
		return fmt.Errorf("expected %d bytes, got %d", sha256.Size, len(decoded))
	}
	return nil
}

func writeJSONError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"message": msg})
}
