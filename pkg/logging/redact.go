package logging

import (
	"encoding"
	"fmt"
	"log/slog"
	"reflect"
	"slices"
	"strings"
	"unicode"
)

const RedactedPlaceholder = "[REDACTED]"

var sensitiveKeyTokens = map[string]struct{}{
	"password":      {},
	"passwd":        {},
	"pwd":           {},
	"psk":           {},
	"token":         {},
	"secret":        {},
	"authorization": {},
	"credential":    {},
	"credentials":   {},
	"apikey":        {},
	"privatekey":    {},
	"ownerkey":      {},
	"lankey":        {},
	"sockskey":      {},
	"passphrase":    {},
	"cookie":        {},
	"via":           {},
}

func IsSensitiveKey(key string) bool {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return false
	}

	// Fast path: pure lowercase ASCII identifier with no separators -> zero allocations.
	simple := true
	for i := range len(trimmed) {
		b := trimmed[i]
		if (b < 'a' || b > 'z') && (b < '0' || b > '9') {
			simple = false
			break
		}
	}
	if simple {
		_, ok := sensitiveKeyTokens[trimmed]
		return ok
	}

	// Stack-allocated ASCII tokenization fast path for keys <= 64 bytes.
	if len(trimmed) <= 64 && isAllASCII(trimmed) {
		return isSensitiveASCIIKey(trimmed)
	}

	tokens := splitIdentifierTokens(trimmed)
	if len(tokens) == 0 {
		return false
	}

	var joined strings.Builder
	for i, tok := range tokens {
		if _, ok := sensitiveKeyTokens[tok]; ok {
			return true
		}
		if i > 0 {
			if _, ok := sensitiveKeyTokens[tokens[i-1]+tok]; ok {
				return true
			}
		}
		joined.WriteString(tok)
	}
	_, ok := sensitiveKeyTokens[joined.String()]
	return ok
}

func isAllASCII(s string) bool {
	for i := range len(s) {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

func isSensitiveASCIIKey(s string) bool {
	var (
		joined [64]byte
		jLen   int
		starts [32]int
		ends   [32]int
		tCount int
		tokBeg = -1
	)
	flush := func() {
		if tokBeg < 0 {
			return
		}
		if tCount < len(starts) {
			starts[tCount] = tokBeg
			ends[tCount] = jLen
			tCount++
		}
		tokBeg = -1
	}

	for i := range len(s) {
		b := s[i]
		if b == '_' || b == '-' || b == '.' || b <= 0x20 {
			flush()
			continue
		}
		isUpper := b >= 'A' && b <= 'Z'
		if tokBeg >= 0 && isUpper {
			prev := s[i-1]
			prevLowerOrDigit := (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9')
			prevUpper := prev >= 'A' && prev <= 'Z'
			nextLower := i+1 < len(s) && s[i+1] >= 'a' && s[i+1] <= 'z'
			if prevLowerOrDigit || (prevUpper && nextLower) {
				flush()
			}
		}
		if tokBeg < 0 {
			tokBeg = jLen
		}
		if isUpper {
			b += 'a' - 'A'
		}
		joined[jLen] = b
		jLen++
	}
	flush()
	if tCount == 0 {
		return false
	}
	prevStart := 0
	for i := range tCount {
		sIdx, eIdx := starts[i], ends[i]
		if _, ok := sensitiveKeyTokens[string(joined[sIdx:eIdx])]; ok {
			return true
		}
		if i > 0 {
			if _, ok := sensitiveKeyTokens[string(joined[prevStart:eIdx])]; ok {
				return true
			}
		}
		prevStart = sIdx
	}
	_, ok := sensitiveKeyTokens[string(joined[:jLen])]
	return ok
}

func splitIdentifierTokens(raw string) []string {
	runes := []rune(raw)
	var tokens []string
	var cur []rune

	flush := func() {
		if len(cur) == 0 {
			return
		}
		tokens = append(tokens, strings.ToLower(string(cur)))
		cur = cur[:0]
	}

	for i, r := range runes {
		if r == '_' || r == '-' || r == '.' || unicode.IsSpace(r) {
			flush()
			continue
		}
		if len(cur) > 0 && unicode.IsUpper(r) {
			prev := runes[i-1]
			nextIsLower := i+1 < len(runes) && unicode.IsLower(runes[i+1])
			if unicode.IsLower(prev) || unicode.IsDigit(prev) || (unicode.IsUpper(prev) && nextIsLower) {
				flush()
			}
		}
		cur = append(cur, r)
	}
	flush()
	return tokens
}

var secretTokenPrefixes = [...]string{
	"tsubasa-owner:",
	"tsubasa-join:",
	"tsubasa-share:",
	"txlan_",
}

// RedactURI performs a single-pass, zero-allocation (when unchanged) UTF-8-safe ASCII
// case-insensitive scan covering URI credentials, subscription /sub/ tokens, Mesh
// credentials (tsubasa-owner:/join:/share:), and LAN device keys (txlan_).
func RedactURI(raw string) string {
	n := len(raw)
	if n < 4 {
		return raw
	}

	var out strings.Builder
	changed := false
	cursor := 0

	for i := 0; i < n; {
		b := raw[i]

		// Check URI scheme separator "://".
		if b == ':' && i+2 < n && raw[i+1] == '/' && raw[i+2] == '/' {
			schemeStart := findSchemeStart(raw, i)
			if schemeStart >= cursor && schemeStart < i {
				uriEnd := findURIEnd(raw, i+3)
				candidate := raw[schemeStart:uriEnd]
				redacted, mod := redactSingleURI(candidate)
				if mod {
					if !changed {
						out.Grow(n + 16)
						out.WriteString(raw[:schemeStart])
						changed = true
					} else {
						out.WriteString(raw[cursor:schemeStart])
					}
					out.WriteString(redacted)
					cursor = uriEnd
					i = uriEnd
					continue
				}
				i = uriEnd
				continue
			}
			i += 3
			continue
		}

		// Check ASCII case-insensitive secret token prefixes (all start with 't'/'T').
		if b == 't' || b == 'T' {
			if pfxLen := matchSecretTokenPrefix(raw, i); pfxLen > 0 {
				valStart := i + pfxLen
				if strings.HasPrefix(raw[valStart:], RedactedPlaceholder) {
					i = valStart + len(RedactedPlaceholder)
					continue
				}
				valEnd := findMeshTokenEnd(raw, valStart)
				if valEnd > valStart {
					if !changed {
						out.Grow(n + 16)
						out.WriteString(raw[:valStart])
						changed = true
					} else {
						out.WriteString(raw[cursor:valStart])
					}
					out.WriteString(RedactedPlaceholder)
					cursor = valEnd
					i = valEnd
					continue
				}
				i = valStart
				continue
			}
		}

		i++
	}

	if !changed {
		return raw
	}
	out.WriteString(raw[cursor:])
	return out.String()
}

func redactSecretTokens(s string) (string, bool) {
	n := len(s)
	if n < len("txlan_")+1 {
		return s, false
	}

	var out strings.Builder
	changed := false
	cursor := 0

	for i := 0; i < n; {
		b := s[i]
		if b == 't' || b == 'T' {
			if pfxLen := matchSecretTokenPrefix(s, i); pfxLen > 0 {
				valStart := i + pfxLen
				if strings.HasPrefix(s[valStart:], RedactedPlaceholder) {
					i = valStart + len(RedactedPlaceholder)
					continue
				}
				valEnd := findMeshTokenEnd(s, valStart)
				if valEnd > valStart {
					if !changed {
						out.Grow(n + 16)
						out.WriteString(s[:valStart])
						changed = true
					} else {
						out.WriteString(s[cursor:valStart])
					}
					out.WriteString(RedactedPlaceholder)
					cursor = valEnd
					i = valEnd
					continue
				}
				i = valStart
				continue
			}
		}
		i++
	}

	if !changed {
		return s, false
	}
	out.WriteString(s[cursor:])
	return out.String(), true
}

func matchSecretTokenPrefix(s string, pos int) int {
	for _, pfx := range secretTokenPrefixes {
		if len(s)-pos >= len(pfx) && asciiEqualFold(s[pos:pos+len(pfx)], pfx) {
			return len(pfx)
		}
	}
	return 0
}

func asciiEqualFold(a, lowerASCII string) bool {
	if len(a) != len(lowerASCII) {
		return false
	}
	for i := range len(a) {
		c := a[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c != lowerASCII[i] {
			return false
		}
	}
	return true
}

func findMeshTokenEnd(s string, start int) int {
	end := start
	for end < len(s) {
		b := s[end]
		if b <= 0x20 || b == 0x7f || b == '"' || b == '\'' || b == '<' || b == '>' || b == '`' ||
			b == ',' || b == ';' || b == ')' || b == ']' || b == '}' ||
			b == '&' || b == '#' || b == '?' || b == '/' {
			break
		}
		end++
	}
	return end
}

func findSchemeStart(s string, sepPos int) int {
	start := sepPos
	for start > 0 && isSchemeChar(s[start-1]) {
		start--
	}
	for start < sepPos && !isASCIIAlpha(s[start]) {
		start++
	}
	return start
}

func findURIEnd(s string, afterSep int) int {
	end := afterSep
	for end < len(s) {
		b := s[end]
		if b <= 0x20 || b == 0x7f || b == '"' || b == '\'' || b == '<' || b == '>' || b == '`' {
			break
		}
		end++
	}
	for end > afterSep {
		last := s[end-1]
		if last == ']' && strings.HasSuffix(s[:end], RedactedPlaceholder) {
			break
		}
		if last == ',' || last == '.' || last == ')' || last == ']' || last == '}' || last == ';' || last == ':' {
			end--
			continue
		}
		break
	}
	return end
}

func isASCIIAlpha(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

func isSchemeChar(b byte) bool {
	return isASCIIAlpha(b) || (b >= '0' && b <= '9') || b == '+' || b == '-' || b == '.'
}

func redactSingleURI(uri string) (string, bool) {
	sepIdx := strings.Index(uri, "://")
	if sepIdx < 0 {
		return uri, false
	}

	schemePrefix := uri[:sepIdx+3]
	rest := uri[sepIdx+3:]

	withoutFrag, frag := rest, ""
	if idx := strings.IndexByte(rest, '#'); idx >= 0 {
		withoutFrag = rest[:idx]
		frag = rest[idx:]
	}

	beforeQuery, query, hasQuery := strings.Cut(withoutFrag, "?")

	authority, path := beforeQuery, ""
	if idx := strings.IndexByte(beforeQuery, '/'); idx >= 0 {
		authority = beforeQuery[:idx]
		path = beforeQuery[idx:]
	}

	changed := false
	if atIdx := strings.LastIndexByte(authority, '@'); atIdx >= 0 {
		authority = RedactedPlaceholder + "@" + authority[atIdx+1:]
		changed = true
	}
	if scrubbedAuth, authChanged := redactSecretTokens(authority); authChanged {
		authority = scrubbedAuth
		changed = true
	}

	if strings.Contains(path, "://") {
		if scrubbedPath := RedactURI(path); scrubbedPath != path {
			path = scrubbedPath
			changed = true
		}
	}
	if scrubbedSub, subChanged := redactSubscriptionPath(path); subChanged {
		path = scrubbedSub
		changed = true
	}
	if scrubbedPath, pathChanged := redactSecretTokens(path); pathChanged {
		path = scrubbedPath
		changed = true
	}

	if hasQuery && query != "" {
		redactedQuery, qChanged := redactQueryString(query)
		if qChanged {
			query = redactedQuery
			changed = true
		}
	}

	if strings.Contains(frag, "://") {
		if scrubbedFrag := RedactURI(frag); scrubbedFrag != frag {
			frag = scrubbedFrag
			changed = true
		}
	}
	if scrubbedFrag, fragChanged := redactSecretTokens(frag); fragChanged {
		frag = scrubbedFrag
		changed = true
	}

	if !changed {
		return uri, false
	}

	var b strings.Builder
	b.Grow(len(uri) + 16)
	b.WriteString(schemePrefix)
	b.WriteString(authority)
	b.WriteString(path)
	if hasQuery {
		b.WriteByte('?')
		b.WriteString(query)
	}
	b.WriteString(frag)
	return b.String(), true
}

func indexASCIIFold(s, lowerASCII string) int {
	m := len(lowerASCII)
	if m == 0 || len(s) < m {
		return -1
	}
	first := lowerASCII[0]
	for i := 0; i <= len(s)-m; i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c == first && asciiEqualFold(s[i:i+m], lowerASCII) {
			return i
		}
	}
	return -1
}

func redactSubscriptionPath(p string) (string, bool) {
	if p == "" {
		return p, false
	}
	idx := indexASCIIFold(p, "/sub/")
	if idx < 0 {
		return p, false
	}
	after := idx + len("/sub/")
	if after >= len(p) || p[after:] == RedactedPlaceholder {
		return p, false
	}
	return p[:after] + RedactedPlaceholder, true
}

func redactQueryString(query string) (string, bool) {
	var b strings.Builder
	changed := false
	start := 0

	for start <= len(query) {
		end := start
		for end < len(query) && query[end] != '&' && query[end] != ';' {
			end++
		}
		pair := query[start:end]
		if key, val, ok := strings.Cut(pair, "="); ok {
			if IsSensitiveKey(key) {
				if !changed {
					b.Grow(len(query) + 16)
					b.WriteString(query[:start])
					changed = true
				}
				b.WriteString(key)
				b.WriteByte('=')
				b.WriteString(RedactedPlaceholder)
			} else if scrubbedVal, valChanged := redactEmbeddedValue(val); valChanged {
				if !changed {
					b.Grow(len(query) + 16)
					b.WriteString(query[:start])
					changed = true
				}
				b.WriteString(key)
				b.WriteByte('=')
				b.WriteString(scrubbedVal)
			} else if changed {
				b.WriteString(pair)
			}
		} else if scrubbedPair, pairChanged := redactEmbeddedValue(pair); pairChanged {
			if !changed {
				b.Grow(len(query) + 16)
				b.WriteString(query[:start])
				changed = true
			}
			b.WriteString(scrubbedPair)
		} else if changed {
			b.WriteString(pair)
		}

		if end >= len(query) {
			break
		}
		if changed {
			b.WriteByte(query[end])
		}
		start = end + 1
	}

	if !changed {
		return query, false
	}
	return b.String(), true
}

func redactEmbeddedValue(val string) (string, bool) {
	if strings.Contains(val, "://") {
		scrubbed := RedactURI(val)
		return scrubbed, scrubbed != val
	}
	return redactSecretTokens(val)
}

func redactAttr(groups []string, a slog.Attr) slog.Attr {
	if slices.ContainsFunc(groups, IsSensitiveKey) {
		return slog.String(a.Key, RedactedPlaceholder)
	}
	if IsSensitiveKey(a.Key) {
		return slog.String(a.Key, RedactedPlaceholder)
	}

	switch a.Value.Kind() {
	case slog.KindString:
		raw := a.Value.String()
		if redacted := RedactURI(raw); redacted != raw {
			return slog.String(a.Key, redacted)
		}
	case slog.KindAny:
		val := a.Value.Any()
		if val == nil {
			return a
		}
		if _, isSource := val.(*slog.Source); isSource {
			return a
		}
		if raw, ok := extractText(val); ok {
			if redacted := RedactURI(raw); redacted != raw {
				return slog.String(a.Key, redacted)
			}
		}
	}
	return a
}

func extractText(val any) (text string, ok bool) {
	rv := reflect.ValueOf(val)
	if !rv.IsValid() || (rv.Kind() == reflect.Pointer && rv.IsNil()) {
		return "", false
	}
	// Guard against custom error/Stringer implementations that dereference nil internal fields.
	defer func() {
		if recover() != nil {
			text = ""
			ok = false
		}
	}()

	switch v := val.(type) {
	case error:
		return v.Error(), true
	case fmt.Stringer:
		return v.String(), true
	case encoding.TextMarshaler:
		b, err := v.MarshalText()
		if err != nil {
			return "", false
		}
		return string(b), true
	case []byte:
		return string(v), true
	default:
		return "", false
	}
}
