package ruleset

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route/rule"
	sjson "github.com/sagernet/sing/common/json"
)

const (
	FormatBinary = C.RuleSetFormatBinary
	FormatSource = C.RuleSetFormatSource
)

type RuleSetContentInfo struct {
	HasDomainRule bool
	HasIPCIDRRule bool
	HasOtherRule  bool
}

func IsBuiltinTag(tag string) bool {
	switch strings.TrimSpace(tag) {
	case TagGeositeCN, TagGeoIPCN, TagGeositeAI:
		return true
	default:
		return false
	}
}

func ValidateTag(tag string) error {
	trimmed := strings.TrimSpace(tag)
	if !isValidTag(trimmed) {
		return fmt.Errorf("invalid ruleset tag %q", tag)
	}
	return nil
}

func NormalizeFormat(raw string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "auto":
		return "", nil
	case FormatBinary, "srs", ".srs":
		return FormatBinary, nil
	case FormatSource, "json", ".json":
		return FormatSource, nil
	default:
		return "", fmt.Errorf("unsupported ruleset format %q (only binary .srs and sing-box JSON source are supported)", raw)
	}
}

func inferFormatFromURL(rawURL string) string {
	if rawURL == "" {
		return ""
	}
	pathPart := rawURL
	if u, err := url.Parse(rawURL); err == nil && u.Path != "" {
		pathPart = u.Path
	}
	switch strings.ToLower(filepath.Ext(pathPart)) {
	case ".srs":
		return FormatBinary
	case ".json":
		return FormatSource
	default:
		return ""
	}
}

func ValidateAndCompileRuleSet(ctx context.Context, data []byte, format string) ([]byte, error) {
	compiled, _, err := validateAndCompileRuleSetWithFormat(ctx, data, format)
	return compiled, err
}

func validateAndCompileRuleSetWithFormat(ctx context.Context, data []byte, format string) ([]byte, string, error) {
	if len(data) == 0 {
		return nil, "", errors.New("ruleset payload is empty")
	}
	normFormat, err := NormalizeFormat(format)
	if err != nil {
		return nil, "", err
	}
	if normFormat == "" {
		trimmed := bytes.TrimSpace(data)
		if len(trimmed) > 0 && trimmed[0] == '{' {
			normFormat = FormatSource
		} else {
			normFormat = FormatBinary
		}
	}

	switch normFormat {
	case FormatBinary:
		if err := ValidateSRS(ctx, data); err != nil {
			return nil, "", err
		}
		return bytes.Clone(data), FormatBinary, nil
	case FormatSource:
		compiled, err := compileSourceJSON(ctx, data)
		if err != nil {
			return nil, "", err
		}
		return compiled, FormatSource, nil
	default:
		return nil, "", fmt.Errorf("unsupported ruleset format %q", normFormat)
	}
}

func compileSourceJSON(ctx context.Context, data []byte) ([]byte, error) {
	var compat option.PlainRuleSetCompat
	if err := sjson.Unmarshal(data, &compat); err != nil {
		return nil, fmt.Errorf("decode sing-box source ruleset json: %w", err)
	}
	plain, err := compat.Upgrade()
	if err != nil {
		return nil, fmt.Errorf("upgrade source ruleset: %w", err)
	}
	if len(plain.Rules) == 0 {
		return nil, errors.New("source ruleset contains no rules")
	}
	for i, hr := range plain.Rules {
		if _, parseErr := rule.NewHeadlessRule(ctx, hr); parseErr != nil {
			return nil, fmt.Errorf("validate source ruleset rule[%d]: %w", i, parseErr)
		}
	}
	compiled, err := CompileSRS(plain)
	if err != nil {
		return nil, err
	}
	return compiled, nil
}

func InspectRuleSetFile(path, format string) (RuleSetContentInfo, error) {
	data, err := readFileLimited(path, defaultMaxBodyBytes)
	if err != nil {
		return RuleSetContentInfo{}, err
	}
	normFormat, err := NormalizeFormat(format)
	if err != nil {
		return RuleSetContentInfo{}, err
	}
	if normFormat == "" {
		switch strings.ToLower(filepath.Ext(path)) {
		case ".json":
			normFormat = FormatSource
		case ".srs":
			normFormat = FormatBinary
		default:
			if trimmed := bytes.TrimSpace(data); len(trimmed) > 0 && trimmed[0] == '{' {
				normFormat = FormatSource
			} else {
				normFormat = FormatBinary
			}
		}
	}

	var plain option.PlainRuleSet
	switch normFormat {
	case FormatBinary:
		compat, readErr := srs.Read(bytes.NewReader(data), false)
		if readErr != nil {
			return RuleSetContentInfo{}, fmt.Errorf("decode srs binary: %w", readErr)
		}
		plain, err = compat.Upgrade()
		if err != nil {
			return RuleSetContentInfo{}, fmt.Errorf("upgrade srs rule-set: %w", err)
		}
	case FormatSource:
		var compat option.PlainRuleSetCompat
		if unmarshalErr := sjson.Unmarshal(data, &compat); unmarshalErr != nil {
			return RuleSetContentInfo{}, fmt.Errorf("decode source ruleset json: %w", unmarshalErr)
		}
		plain, err = compat.Upgrade()
		if err != nil {
			return RuleSetContentInfo{}, fmt.Errorf("upgrade source ruleset: %w", err)
		}
	}

	var info RuleSetContentInfo
	for _, hr := range plain.Rules {
		inspectHeadlessRule(hr, &info)
	}
	return info, nil
}

func inspectHeadlessRule(hr option.HeadlessRule, info *RuleSetContentInfo) {
	switch hr.Type {
	case C.RuleTypeLogical:
		for _, sub := range hr.LogicalOptions.Rules {
			inspectHeadlessRule(sub, info)
		}
	default:
		d := hr.DefaultOptions
		if len(d.Domain) > 0 || len(d.DomainSuffix) > 0 || len(d.DomainKeyword) > 0 || len(d.DomainRegex) > 0 ||
			d.DomainMatcher != nil || len(d.AdGuardDomain) > 0 || d.AdGuardDomainMatcher != nil {
			info.HasDomainRule = true
		}
		if len(d.IPCIDR) > 0 || d.IPSet != nil {
			info.HasIPCIDRRule = true
		}
		if len(d.QueryType) > 0 || len(d.Network) > 0 || len(d.SourceIPCIDR) > 0 || d.SourceIPSet != nil ||
			len(d.SourcePort) > 0 || len(d.SourcePortRange) > 0 || len(d.Port) > 0 || len(d.PortRange) > 0 ||
			len(d.ProcessName) > 0 || len(d.ProcessPath) > 0 || len(d.ProcessPathRegex) > 0 ||
			len(d.PackageName) > 0 || len(d.PackageNameRegex) > 0 ||
			len(d.NetworkType) > 0 || d.NetworkIsExpensive || d.NetworkIsConstrained ||
			len(d.WIFISSID) > 0 || len(d.WIFIBSSID) > 0 ||
			d.NetworkInterfaceAddress != nil || len(d.DefaultInterfaceAddress) > 0 {
			info.HasOtherRule = true
		}
	}
}

type CustomSourceInput struct {
	Tag       string `json:"tag"`
	URL       string `json:"url"`
	Format    string `json:"format,omitempty"`
	SHA256    string `json:"sha256,omitempty"`
	SHA256URL string `json:"sha256_url,omitempty"`
}

type SyncRequest struct {
	Dir            string              `json:"dir"`
	IncludeBuiltin *bool               `json:"include_builtin,omitempty"`
	CustomSources  []CustomSourceInput `json:"custom_sources,omitempty"`
	Tags           []string            `json:"tags,omitempty"`
}

type SyncResponse struct {
	Rulesets []Record          `json:"rulesets"`
	Errors   map[string]string `json:"errors,omitempty"`
}

type StatusRequest struct {
	Dir            string              `json:"dir"`
	IncludeBuiltin *bool               `json:"include_builtin,omitempty"`
	CustomSources  []CustomSourceInput `json:"custom_sources,omitempty"`
}

type StatusResponse struct {
	Rulesets []Record `json:"rulesets"`
}

type DeleteRequest struct {
	Dir string `json:"dir"`
	Tag string `json:"tag"`
}

type DeleteResponse struct {
	Tag     string `json:"tag"`
	Deleted bool   `json:"deleted"`
}

func buildSourcesFromInputs(includeBuiltin bool, customSources []CustomSourceInput, requireHTTPS bool) ([]SourceSpec, error) {
	specs := make([]SourceSpec, 0, len(customSources)+3)
	seen := make(map[string]struct{}, len(customSources)+3)
	if includeBuiltin {
		for _, src := range DefaultSources() {
			specs = append(specs, src)
			seen[src.Tag] = struct{}{}
		}
	}
	for i, cs := range customSources {
		tag := strings.TrimSpace(cs.Tag)
		if err := ValidateTag(tag); err != nil {
			return nil, fmt.Errorf("custom_sources[%d]: %w", i, err)
		}
		if IsBuiltinTag(tag) {
			return nil, fmt.Errorf("custom_sources[%d]: tag %q conflicts with builtin ruleset", i, tag)
		}
		if _, dup := seen[tag]; dup {
			return nil, fmt.Errorf("custom_sources[%d]: duplicate ruleset tag %q", i, tag)
		}
		normURL := strings.TrimSpace(cs.URL)
		if normURL == "" {
			return nil, fmt.Errorf("custom_sources[%d] (%s): url must not be empty", i, tag)
		}
		if err := validateRemoteURL(normURL, requireHTTPS); err != nil {
			return nil, fmt.Errorf("custom_sources[%d] (%s): invalid url: %w", i, tag, err)
		}
		normFmt, err := NormalizeFormat(cs.Format)
		if err != nil {
			return nil, fmt.Errorf("custom_sources[%d] (%s): %w", i, tag, err)
		}
		specs = append(specs, SourceSpec{
			Tag:       tag,
			URL:       normURL,
			Format:    normFmt,
			SHA256:    strings.TrimSpace(cs.SHA256),
			SHA256URL: strings.TrimSpace(cs.SHA256URL),
			Custom:    true,
		})
		seen[tag] = struct{}{}
	}
	return specs, nil
}

func Sync(ctx context.Context, req SyncRequest, httpClient *http.Client) (SyncResponse, error) {
	resp, _, err := syncWithClient(ctx, req, httpClient)
	return resp, err
}

func syncWithClient(ctx context.Context, req SyncRequest, httpClient *http.Client) (SyncResponse, int, error) {
	includeBuiltin := req.IncludeBuiltin == nil || *req.IncludeBuiltin
	specs, err := buildSourcesFromInputs(includeBuiltin, req.CustomSources, httpClient == nil)
	if err != nil {
		return SyncResponse{}, 0, err
	}
	if len(specs) == 0 {
		return SyncResponse{Rulesets: []Record{}}, 0, nil
	}
	mgr, err := NewManager(Config{
		Dir:        req.Dir,
		Cadence:    CadenceManual,
		Sources:    specs,
		HTTPClient: httpClient,
	})
	if err != nil {
		return SyncResponse{}, 0, err
	}
	if _, err := mgr.EnsureBaseline(ctx); err != nil {
		return SyncResponse{}, 0, err
	}

	targetTags := make([]string, 0, len(specs))
	if len(req.Tags) > 0 {
		for _, rawTag := range req.Tags {
			t := strings.TrimSpace(rawTag)
			if t == "" {
				continue
			}
			if _, ok := mgr.sourceSpec(t); !ok {
				return SyncResponse{}, 0, fmt.Errorf("unknown ruleset tag %q", t)
			}
			if !slices.Contains(targetTags, t) {
				targetTags = append(targetTags, t)
			}
		}
	} else {
		for _, spec := range specs {
			targetTags = append(targetTags, spec.Tag)
		}
	}

	errs := make(map[string]string)
	for _, tag := range targetTags {
		if ctx.Err() != nil {
			errs[tag] = ctx.Err().Error()
			break
		}
		if _, updateErr := mgr.UpdateOne(ctx, tag); updateErr != nil {
			errs[tag] = updateErr.Error()
		}
	}

	resp := SyncResponse{
		Rulesets: mgr.Snapshot(),
	}
	if len(errs) > 0 {
		resp.Errors = errs
	}
	return resp, len(targetTags), nil
}

func SyncJSON(ctx context.Context, reqJSON []byte) ([]byte, error) {
	return SyncJSONWithClient(ctx, reqJSON, nil)
}

func SyncJSONWithClient(ctx context.Context, reqJSON []byte, httpClient *http.Client) ([]byte, error) {
	var req SyncRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode ruleset sync request: %w", err)
	}
	resp, attempted, err := syncWithClient(ctx, req, httpClient)
	if err != nil {
		return nil, err
	}
	encoded, mErr := json.Marshal(resp)
	if mErr != nil {
		return nil, mErr
	}
	if attempted > 0 && len(resp.Errors) >= attempted {
		return encoded, fmt.Errorf("all ruleset updates failed (%d error(s))", len(resp.Errors))
	}
	return encoded, nil
}

func Status(ctx context.Context, req StatusRequest) (StatusResponse, error) {
	includeBuiltin := req.IncludeBuiltin == nil || *req.IncludeBuiltin
	specs, err := buildSourcesFromInputs(includeBuiltin, req.CustomSources, false)
	if err != nil {
		return StatusResponse{}, err
	}
	dir := strings.TrimSpace(req.Dir)
	if dir == "" {
		return StatusResponse{}, errors.New("ruleset directory must not be empty")
	}
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return StatusResponse{}, fmt.Errorf("resolve ruleset directory: %w", err)
	}
	mgr := &Manager{
		dir:          absDir,
		maxBodyBytes: defaultMaxBodyBytes,
	}
	persisted := mgr.loadManifest()
	records := make([]Record, 0, len(specs))
	for _, spec := range specs {
		targetPath := filepath.Join(absDir, spec.Tag+".srs")
		rec := persisted[spec.Tag]
		rec.Tag = spec.Tag
		rec.Path = targetPath
		if rec.URL == "" {
			rec.URL = spec.URL
		}
		if rec.Format == "" {
			rec.Format = spec.Format
		}
		rec.Custom = spec.Custom
		if info, statErr := os.Stat(targetPath); statErr == nil && !info.IsDir() {
			rec.Size = info.Size()
			if rec.SHA256 == "" {
				if data, rErr := readFileLimited(targetPath, defaultMaxBodyBytes); rErr == nil {
					if ValidateSRS(ctx, data) == nil {
						rec.SHA256 = sha256Hex(data)
					}
				}
			}
		}
		records = append(records, rec)
	}
	return StatusResponse{Rulesets: records}, nil
}

func StatusJSON(ctx context.Context, reqJSON []byte) ([]byte, error) {
	var req StatusRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode ruleset status request: %w", err)
	}
	resp, err := Status(ctx, req)
	if err != nil {
		return nil, err
	}
	return json.Marshal(resp)
}

func DeleteCustomFile(dir, tag string) error {
	trimmedDir := strings.TrimSpace(dir)
	if trimmedDir == "" {
		return errors.New("ruleset directory must not be empty")
	}
	trimmedTag := strings.TrimSpace(tag)
	if err := ValidateTag(trimmedTag); err != nil {
		return err
	}
	if IsBuiltinTag(trimmedTag) {
		return fmt.Errorf("cannot delete builtin ruleset %q", trimmedTag)
	}
	absDir, err := filepath.Abs(trimmedDir)
	if err != nil {
		return fmt.Errorf("resolve ruleset directory: %w", err)
	}
	root, openErr := os.OpenRoot(absDir)
	if openErr != nil {
		if errors.Is(openErr, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("open ruleset directory: %w", openErr)
	}
	defer root.Close()
	for _, name := range []string{trimmedTag + ".srs", trimmedTag + ".srs.prev", trimmedTag + ".json"} {
		if rmErr := root.Remove(name); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return fmt.Errorf("remove ruleset file %q: %w", name, rmErr)
		}
	}

	manifestPath := filepath.Join(absDir, manifestFileName)
	raw, readErr := readFileLimited(manifestPath, defaultMaxBodyBytes)
	if readErr != nil {
		if errors.Is(readErr, os.ErrNotExist) {
			return nil
		}
		return readErr
	}
	var payload struct {
		Cadence Cadence  `json:"cadence"`
		Records []Record `json:"records"`
	}
	if unmarshalErr := json.Unmarshal(raw, &payload); unmarshalErr != nil {
		return fmt.Errorf("decode ruleset manifest: %w", unmarshalErr)
	}
	filtered := make([]Record, 0, len(payload.Records))
	for _, rec := range payload.Records {
		if rec.Tag != trimmedTag {
			filtered = append(filtered, rec)
		}
	}
	payload.Records = filtered
	encoded, err := json.MarshalIndent(payload, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(manifestPath, encoded)
}

func DeleteCustomJSON(reqJSON []byte) ([]byte, error) {
	var req DeleteRequest
	if err := json.Unmarshal(reqJSON, &req); err != nil {
		return nil, fmt.Errorf("decode ruleset delete request: %w", err)
	}
	if err := DeleteCustomFile(req.Dir, req.Tag); err != nil {
		return nil, err
	}
	return json.Marshal(DeleteResponse{
		Tag:     strings.TrimSpace(req.Tag),
		Deleted: true,
	})
}
