package system

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	MaxArtifactBytes   = 256 << 20
	MaxChecksumBytes   = 1 << 20
	maxDownloadRedir   = 5
	defaultHTTPTimeout = 60 * time.Second
)

func ParseChecksums(data []byte) (map[string]string, error) {
	out := make(map[string]string)
	for idx, rawLine := range strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			return nil, fmt.Errorf("checksum line %d: malformed entry %q", idx+1, line)
		}
		sum := strings.ToLower(strings.TrimSpace(fields[0]))
		if len(sum) != sha256.Size*2 {
			return nil, fmt.Errorf("checksum line %d: invalid sha256 length", idx+1)
		}
		if _, err := hex.DecodeString(sum); err != nil {
			return nil, fmt.Errorf("checksum line %d: invalid hex digest: %w", idx+1, err)
		}
		rawName := strings.TrimPrefix(strings.TrimSpace(fields[1]), "*")
		if strings.Contains(rawName, "..") || strings.ContainsAny(rawName, "/\\") {
			return nil, fmt.Errorf("checksum line %d: unsafe artifact name %q", idx+1, rawName)
		}
		out[rawName] = sum
	}
	if len(out) == 0 {
		return nil, errors.New("checksum file contains no valid entries")
	}
	return out, nil
}

func FileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()

	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func VerifyFileSHA256(path, expectedHex string) error {
	expected := strings.ToLower(strings.TrimSpace(expectedHex))
	if len(expected) != sha256.Size*2 {
		return fmt.Errorf("invalid expected sha256 digest %q", expectedHex)
	}
	actual, err := FileSHA256(path)
	if err != nil {
		return err
	}
	if subtle.ConstantTimeCompare([]byte(actual), []byte(expected)) != 1 {
		return fmt.Errorf("sha256 mismatch for %s: got %s, want %s", filepath.Base(path), actual, expected)
	}
	return nil
}

func safeHTTPClient(base *http.Client) *http.Client {
	if base == nil {
		return &http.Client{
			Timeout:       defaultHTTPTimeout,
			CheckRedirect: downloadRedirectPolicy,
		}
	}
	cloned := *base
	if cloned.Timeout == 0 {
		cloned.Timeout = defaultHTTPTimeout
	}
	if cloned.CheckRedirect == nil {
		cloned.CheckRedirect = downloadRedirectPolicy
	}
	return &cloned
}

func downloadRedirectPolicy(req *http.Request, via []*http.Request) error {
	if len(via) >= maxDownloadRedir {
		return fmt.Errorf("stopped after %d redirects", maxDownloadRedir)
	}
	if err := validateDownloadURL(req.URL.String()); err != nil {
		return err
	}
	if len(via) > 0 && via[0].URL.Scheme == "https" && req.URL.Scheme != "https" {
		return errors.New("refusing https to http redirect downgrade")
	}
	return nil
}

func FetchBytes(ctx context.Context, client *http.Client, rawURL string, maxBytes int64) ([]byte, error) {
	if err := validateDownloadURL(rawURL); err != nil {
		return nil, err
	}
	httpClient := safeHTTPClient(client)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "tsubasax-node")
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("download %s: %w", rawURL, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download %s: HTTP %d", rawURL, resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", rawURL, err)
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("download %s exceeds limit of %d bytes", rawURL, maxBytes)
	}
	return data, nil
}

func DownloadAndVerify(ctx context.Context, client *http.Client, rawURL, expectedSHA256, destPath string, perm fs.FileMode) (err error) {
	if urlErr := validateDownloadURL(rawURL); urlErr != nil {
		return urlErr
	}
	expected := strings.ToLower(strings.TrimSpace(expectedSHA256))
	if len(expected) != sha256.Size*2 {
		return fmt.Errorf("invalid expected sha256 %q", expectedSHA256)
	}
	httpClient := safeHTTPClient(client)

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "tsubasax-node")
	resp, err := httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("download %s: %w", rawURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("download %s: HTTP %d", rawURL, resp.StatusCode)
	}

	dir := filepath.Dir(destPath)
	if mkErr := os.MkdirAll(dir, 0o750); mkErr != nil {
		return fmt.Errorf("create destination dir %s: %w", dir, mkErr)
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(destPath)+".dl-*")
	if err != nil {
		return fmt.Errorf("create download temp file: %w", err)
	}
	tmpPath := tmp.Name()
	closed := false
	defer func() {
		if !closed {
			_ = tmp.Close()
		}
		if err != nil {
			_ = os.Remove(tmpPath)
		}
	}()

	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(tmp, h), io.LimitReader(resp.Body, MaxArtifactBytes+1))
	if err != nil {
		return fmt.Errorf("write downloaded artifact: %w", err)
	}
	if n > MaxArtifactBytes {
		return fmt.Errorf("downloaded artifact exceeds %d bytes", MaxArtifactBytes)
	}
	actual := hex.EncodeToString(h.Sum(nil))
	if subtle.ConstantTimeCompare([]byte(actual), []byte(expected)) != 1 {
		return fmt.Errorf("sha256 mismatch for %s: got %s, want %s", filepath.Base(destPath), actual, expected)
	}
	if err = tmp.Chmod(perm); err != nil {
		return err
	}
	if err = tmp.Sync(); err != nil {
		return err
	}
	if err = tmp.Close(); err != nil {
		closed = true
		return err
	}
	closed = true

	if err = os.Rename(tmpPath, destPath); err != nil {
		return err
	}
	return syncDir(dir)
}

// ExtractTarGzFiles extracts selected regular files by basename from a verified tar.gz archive.
func ExtractTarGzFiles(archivePath string, wanted map[string]string, perms map[string]fs.FileMode) (map[string]bool, error) {
	f, err := os.Open(archivePath)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	gz, err := gzip.NewReader(f)
	if err != nil {
		return nil, fmt.Errorf("open gzip archive %s: %w", archivePath, err)
	}
	defer gz.Close()

	tr := tar.NewReader(gz)
	found := make(map[string]bool, len(wanted))
	for {
		hdr, herr := tr.Next()
		if errors.Is(herr, io.EOF) {
			break
		}
		if herr != nil {
			return nil, fmt.Errorf("read tar archive %s: %w", archivePath, herr)
		}
		if hdr.Typeflag != tar.TypeReg {
			continue
		}
		base := filepath.Base(hdr.Name)
		destPath, ok := wanted[base]
		if !ok {
			continue
		}
		if hdr.Size < 0 || hdr.Size > MaxArtifactBytes {
			return nil, fmt.Errorf("archive entry %q exceeds size limit", hdr.Name)
		}
		data, rerr := io.ReadAll(io.LimitReader(tr, MaxArtifactBytes+1))
		if rerr != nil {
			return nil, fmt.Errorf("read archive entry %q: %w", hdr.Name, rerr)
		}
		if int64(len(data)) > MaxArtifactBytes {
			return nil, fmt.Errorf("archive entry %q exceeds size limit", hdr.Name)
		}
		perm := fs.FileMode(0o644)
		if p, hasPerm := perms[base]; hasPerm {
			perm = p
		}
		if werr := WriteFileAtomic(destPath, data, perm); werr != nil {
			return nil, werr
		}
		found[base] = true
	}
	return found, nil
}

// ReplaceBinaryWithBackup swaps destPath with stagedPath atomically and returns
// both a rollback closure (restoring the old binary) and a cleanup closure (removing .bak on commit).
func ReplaceBinaryWithBackup(stagedPath, destPath string, perm fs.FileMode) (rollback func() error, cleanup func(), err error) {
	backupPath := destPath + ".bak"
	hadOriginal := false
	if origData, rerr := os.ReadFile(destPath); rerr == nil {
		if berr := WriteFileAtomic(backupPath, origData, perm); berr != nil {
			return nil, nil, fmt.Errorf("create backup %s: %w", backupPath, berr)
		}
		hadOriginal = true
	} else if !errors.Is(rerr, os.ErrNotExist) {
		return nil, nil, fmt.Errorf("read existing binary %s: %w", destPath, rerr)
	}

	stagedData, err := os.ReadFile(stagedPath)
	if err != nil {
		return nil, nil, fmt.Errorf("read staged binary %s: %w", stagedPath, err)
	}
	if err := WriteFileAtomic(destPath, stagedData, perm); err != nil {
		return nil, nil, fmt.Errorf("replace binary %s: %w", destPath, err)
	}

	cleanup = func() {
		if hadOriginal {
			_ = os.Remove(backupPath)
		}
	}
	rollback = func() error {
		if !hadOriginal {
			if rerr := os.Remove(destPath); rerr != nil && !errors.Is(rerr, os.ErrNotExist) {
				return rerr
			}
			return nil
		}
		bakData, rerr := os.ReadFile(backupPath)
		if rerr != nil {
			return rerr
		}
		if werr := WriteFileAtomic(destPath, bakData, perm); werr != nil {
			return werr
		}
		_ = os.Remove(backupPath)
		return nil
	}
	return rollback, cleanup, nil
}

func validateDownloadURL(rawURL string) error {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return fmt.Errorf("invalid url %q: %w", rawURL, err)
	}
	if u.Host == "" {
		return fmt.Errorf("download url %q missing host", rawURL)
	}
	switch u.Scheme {
	case "https":
		return nil
	case "http":
		if isLoopbackHost(u.Hostname()) {
			return nil
		}
		return fmt.Errorf("refusing insecure plain http download from non-loopback host %q (use https)", u.Hostname())
	default:
		return fmt.Errorf("unsupported download url scheme %q", u.Scheme)
	}
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
