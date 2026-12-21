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
	"passphrase":    {},
	"cookie":        {},
	"via":           {},
}

func IsSensitiveKey(key string) bool {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return false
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

func RedactURI(raw string) string {
	if !strings.Contains(raw, "://") {
		return raw
	}

	var out strings.Builder
	changed := false
	cursor := 0

	for cursor < len(raw) {
		rel := strings.Index(raw[cursor:], "://")
		if rel < 0 {
			break
		}
		sepPos := cursor + rel
		schemeStart := findSchemeStart(raw, sepPos)
		if schemeStart < cursor || schemeStart == sepPos {
			cursor = sepPos + 3
			continue
		}

		uriEnd := findURIEnd(raw, sepPos+3)
		candidate := raw[schemeStart:uriEnd]
		redacted, mod := redactSingleURI(candidate)
		if mod {
			if !changed {
				out.Grow(len(raw) + 16)
				out.WriteString(raw[:schemeStart])
				changed = true
			} else {
				out.WriteString(raw[cursor:schemeStart])
			}
			out.WriteString(redacted)
			cursor = uriEnd
			continue
		}

		if changed {
			out.WriteString(raw[cursor:uriEnd])
		}
		cursor = uriEnd
	}

	if !changed {
		return raw
	}
	out.WriteString(raw[cursor:])
	return out.String()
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

func redactSubscriptionPath(p string) (string, bool) {
	if p == "" {
		return p, false
	}
	lower := strings.ToLower(p)
	idx := strings.Index(lower, "/sub/")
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
			} else if strings.Contains(val, "://") {
				if scrubbedVal := RedactURI(val); scrubbedVal != val {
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
			} else if changed {
				b.WriteString(pair)
			}
		} else if strings.Contains(pair, "://") {
			if scrubbedPair := RedactURI(pair); scrubbedPair != pair {
				if !changed {
					b.Grow(len(query) + 16)
					b.WriteString(query[:start])
					changed = true
				}
				b.WriteString(scrubbedPair)
			} else if changed {
				b.WriteString(pair)
			}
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
