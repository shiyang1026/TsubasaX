package profile

import (
	"fmt"
	"strings"
)

const (
	MaxMeshNodeNameLen  = 63
	DefaultMeshNodeName = "machine"
)

// IsValidMeshNodeName reports whether name is a valid Mesh DNS label
// (1..63 ASCII bytes of [a-z0-9-], with neither leading nor trailing '-').
func IsValidMeshNodeName(name string) bool {
	if len(name) == 0 || len(name) > MaxMeshNodeNameLen {
		return false
	}
	if name[0] == '-' || name[len(name)-1] == '-' {
		return false
	}
	for i := range len(name) {
		c := name[i]
		isLower := c >= 'a' && c <= 'z'
		isDigit := c >= '0' && c <= '9'
		if !isLower && !isDigit && c != '-' {
			return false
		}
	}
	return true
}

func ValidateMeshNodeName(name string) error {
	if !IsValidMeshNodeName(name) {
		return fmt.Errorf("invalid mesh node name %q", name)
	}
	return nil
}

// NormalizeMeshNodeName converts an arbitrary hostname or device display name
// into a valid Mesh DNS label, falling back to fallback (or "machine") when empty.
func NormalizeMeshNodeName(raw, fallback string) string {
	if normalized := sanitizeMeshNodeLabel(raw); normalized != "" {
		return normalized
	}
	if normalizedFallback := sanitizeMeshNodeLabel(fallback); normalizedFallback != "" {
		return normalizedFallback
	}
	return DefaultMeshNodeName
}

func sanitizeMeshNodeLabel(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	// Strip FQDN domain suffix before normalizing individual label runes.
	head, _, _ := strings.Cut(trimmed, ".")
	var b strings.Builder
	b.Grow(min(len(head), MaxMeshNodeNameLen))
	prevDash := false
	for _, r := range head {
		switch {
		case r >= 'A' && r <= 'Z':
			b.WriteRune(r + ('a' - 'A'))
			prevDash = false
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			prevDash = false
		default:
			if b.Len() > 0 && !prevDash {
				b.WriteByte('-')
				prevDash = true
			}
		}
	}
	name := strings.Trim(b.String(), "-")
	if len(name) > MaxMeshNodeNameLen {
		name = strings.TrimRight(name[:MaxMeshNodeNameLen], "-")
	}
	return name
}
