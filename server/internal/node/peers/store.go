package peers

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/shiyang1026/TsubasaX/server/internal/node/config"
	"github.com/shiyang1026/TsubasaX/server/internal/node/system"
)

const (
	MaxPeers        = 64
	MaxNameLen      = 64
	passwordRawSize = 32
)

var (
	ErrPeerNotFound   = errors.New("peer not found")
	ErrPeerExists     = errors.New("peer already exists")
	ErrMaxPeers       = errors.New("maximum peer limit reached (64)")
	ErrLastPeerRemove = errors.New("cannot remove the last remaining peer; tsubasa-tun requires at least one peer")
)

type Peer struct {
	Name        string   `json:"name"`
	Password    string   `json:"password"`
	IPs         []string `json:"ips,omitempty"`
	StreamsOnly bool     `json:"streams_only,omitempty"`
	To          string   `json:"to,omitempty"`
	Refuse      string   `json:"refuse,omitempty"`
}

func (p Peer) Revoked() bool {
	return strings.TrimSpace(p.Refuse) != ""
}

func isPeerNameRune(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
		(r >= '0' && r <= '9') || r == '_' || r == '-'
}

func ValidateName(name string) error {
	if name == "" || len(name) > MaxNameLen {
		return fmt.Errorf("invalid peer name %q: length must be 1..%d", name, MaxNameLen)
	}
	for _, r := range name {
		if !isPeerNameRune(r) {
			return fmt.Errorf("invalid peer name %q: allowed characters are A-Z, a-z, 0-9, _ and -", name)
		}
	}
	return nil
}

func GeneratePassword() (string, error) {
	raw := make([]byte, passwordRawSize)
	if _, err := rand.Read(raw); err != nil {
		return "", fmt.Errorf("generate peer password: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

func ParseIPOrPrefix(raw string) (netip.Prefix, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return netip.Prefix{}, "", errors.New("ip address must not be empty")
	}
	if pfx, err := netip.ParsePrefix(trimmed); err == nil {
		if pfx != pfx.Masked() {
			return netip.Prefix{}, "", fmt.Errorf("cidr %q has host bits set (use %s)", raw, pfx.Masked())
		}
		return pfx, pfx.String(), nil
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		return netip.Prefix{}, "", fmt.Errorf("%q is neither an IP address nor a CIDR", raw)
	}
	addr = addr.Unmap()
	return netip.PrefixFrom(addr, addr.BitLen()), addr.String(), nil
}

// Parse parses upstream tsubasa peers.toml syntax strictly (including `to` and `ips = "none"`).
func Parse(data []byte) ([]Peer, error) {
	type rawSection struct {
		name        string
		password    string
		ips         []string
		streamsOnly bool
		to          string
		refuse      string
		hasPass     bool
		hasIPs      bool
		hasTo       bool
		hasRefuse   bool
	}

	var sections []*rawSection
	byName := make(map[string]*rawSection)
	var cur *rawSection

	lines := strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n")
	for idx, rawLine := range lines {
		lineNum := idx + 1
		line := strings.TrimSpace(trimInlineComment(rawLine))
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") {
			if !strings.HasSuffix(line, "]") {
				return nil, fmt.Errorf("line %d: malformed section header %q", lineNum, line)
			}
			secName := strings.TrimSpace(line[1 : len(line)-1])
			if err := ValidateName(secName); err != nil {
				return nil, fmt.Errorf("line %d: %w", lineNum, err)
			}
			if _, dup := byName[secName]; dup {
				return nil, fmt.Errorf("line %d: duplicate peer section [%s]", lineNum, secName)
			}
			cur = &rawSection{name: secName}
			byName[secName] = cur
			sections = append(sections, cur)
			continue
		}
		if cur == nil {
			return nil, fmt.Errorf("line %d: key outside any [peer] section", lineNum)
		}
		key, rhs, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: invalid assignment %q (expected key = value)", lineNum, line)
		}
		key = strings.TrimSpace(key)
		rhs = strings.TrimSpace(rhs)
		switch key {
		case "password":
			if cur.hasPass {
				return nil, fmt.Errorf("line %d: duplicate password in [%s]", lineNum, cur.name)
			}
			val, err := parseScalarValue(rhs)
			if err != nil {
				return nil, fmt.Errorf("line %d: password: %w", lineNum, err)
			}
			cur.password = val
			cur.hasPass = true
		case "ips":
			if cur.hasIPs {
				return nil, fmt.Errorf("line %d: duplicate ips in [%s]", lineNum, cur.name)
			}
			vals, err := parseIPsValue(rhs)
			if err != nil {
				return nil, fmt.Errorf("line %d: ips: %w", lineNum, err)
			}
			if len(vals) == 1 && strings.TrimSpace(vals[0]) == "none" {
				cur.streamsOnly = true
				cur.ips = nil
			} else {
				for _, v := range vals {
					if strings.TrimSpace(v) == "none" {
						return nil, fmt.Errorf("line %d: ips in [%s]: \"none\" stands alone for streams-only peers and cannot be combined with addresses", lineNum, cur.name)
					}
				}
				cur.ips = vals
			}
			cur.hasIPs = true
		case "to":
			if cur.hasTo {
				return nil, fmt.Errorf("line %d: duplicate to in [%s]", lineNum, cur.name)
			}
			val, err := parseScalarValue(rhs)
			if err != nil {
				return nil, fmt.Errorf("line %d: to: %w", lineNum, err)
			}
			cur.to = strings.TrimSpace(val)
			cur.hasTo = true
		case "refuse":
			if cur.hasRefuse {
				return nil, fmt.Errorf("line %d: duplicate refuse in [%s]", lineNum, cur.name)
			}
			val, err := parseScalarValue(rhs)
			if err != nil {
				return nil, fmt.Errorf("line %d: refuse: %w", lineNum, err)
			}
			cur.refuse = strings.TrimSpace(val)
			cur.hasRefuse = true
		default:
			return nil, fmt.Errorf("line %d: unknown key %q in [%s] (allowed: password, ips, refuse, to)", lineNum, key, cur.name)
		}
	}

	if len(sections) == 0 {
		return nil, errors.New("peers.toml contains no [peer] sections")
	}
	if len(sections) > MaxPeers {
		return nil, fmt.Errorf("%w: got %d", ErrMaxPeers, len(sections))
	}

	out := make([]Peer, 0, len(sections))
	for _, s := range sections {
		if s.to != "" && s.hasIPs {
			return nil, fmt.Errorf("peer [%s] forwards to mesh node %q and must not set ips", s.name, s.to)
		}
		out = append(out, Peer{
			Name:        s.name,
			Password:    s.password,
			IPs:         s.ips,
			StreamsOnly: s.streamsOnly,
			To:          s.to,
			Refuse:      s.refuse,
		})
	}
	if err := ValidateList(out, ""); err != nil {
		return nil, err
	}
	return out, nil
}

func parseIPsValue(raw string) ([]string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, errors.New("missing value")
	}
	if s[0] == '[' {
		return parseStringList(s)
	}
	val, err := parseScalarValue(s)
	if err != nil {
		return nil, err
	}
	return []string{val}, nil
}

func ValidateList(list []Peer, serverTunCIDR string) error {
	if len(list) == 0 {
		return errors.New("peer list must not be empty")
	}
	if len(list) > MaxPeers {
		return fmt.Errorf("%w: got %d", ErrMaxPeers, len(list))
	}

	var serverAddrs []netip.Addr
	for part := range strings.SplitSeq(serverTunCIDR, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		if pfx, err := netip.ParsePrefix(part); err == nil {
			serverAddrs = append(serverAddrs, pfx.Addr().Unmap())
		}
	}

	seenNames := make(map[string]struct{}, len(list))
	seenPasswords := make(map[string]string, len(list))
	type claimedRange struct {
		peer string
		pfx  netip.Prefix
	}
	var claimed []claimedRange

	for _, p := range list {
		if err := ValidateName(p.Name); err != nil {
			return err
		}
		if _, dup := seenNames[p.Name]; dup {
			return fmt.Errorf("duplicate peer %q", p.Name)
		}
		seenNames[p.Name] = struct{}{}
		if strings.TrimSpace(p.Password) == "" {
			return fmt.Errorf("peer [%s] has empty password", p.Name)
		}
		if p.Password != strings.TrimSpace(p.Password) {
			return fmt.Errorf("peer [%s] password must not have leading or trailing whitespace", p.Name)
		}
		if strings.ContainsAny(p.Password, "\r\n\x00") {
			return fmt.Errorf("peer [%s] password contains control characters", p.Name)
		}
		if other, dup := seenPasswords[p.Password]; dup {
			return fmt.Errorf("peer [%s] reuses password already assigned to peer [%s]", p.Name, other)
		}
		seenPasswords[p.Password] = p.Name
		if strings.ContainsAny(p.Refuse, "\r\n\x00") {
			return fmt.Errorf("peer [%s] refuse reason contains control characters", p.Name)
		}
		if p.To != "" {
			if p.To != strings.TrimSpace(p.To) || strings.ContainsAny(p.To, "\r\n\x00") {
				return fmt.Errorf("peer [%s] to target %q contains invalid whitespace or control characters", p.Name, p.To)
			}
			if err := config.ValidateMeshNodeName(p.To); err != nil {
				return fmt.Errorf("peer [%s] to: %w", p.Name, err)
			}
			if len(p.IPs) > 0 || p.StreamsOnly {
				return fmt.Errorf("peer [%s] forwards to mesh node %q and must not set ips or streams_only", p.Name, p.To)
			}
			continue
		}
		if p.StreamsOnly {
			if len(p.IPs) > 0 {
				return fmt.Errorf("peer [%s] is streams-only (ips = \"none\") and must not specify IP addresses", p.Name)
			}
			continue
		}
		if len(p.IPs) == 0 {
			return fmt.Errorf("peer [%s] must have at least one IP or CIDR, ips = \"none\", or a mesh 'to' target", p.Name)
		}
		for _, rawIP := range p.IPs {
			if strings.TrimSpace(rawIP) == "none" {
				return fmt.Errorf("peer [%s]: \"none\" stands alone for streams-only peers and cannot be combined with addresses", p.Name)
			}
			pfx, _, err := ParseIPOrPrefix(rawIP)
			if err != nil {
				return fmt.Errorf("peer [%s]: %w", p.Name, err)
			}
			for _, srvAddr := range serverAddrs {
				if pfx.Contains(srvAddr) {
					return fmt.Errorf("peer [%s] ip %s overlaps server TUN address %s", p.Name, rawIP, srvAddr)
				}
			}
			for _, existing := range claimed {
				if existing.pfx.Overlaps(pfx) {
					return fmt.Errorf("peer [%s] ip %s overlaps peer [%s] ip %s", p.Name, rawIP, existing.peer, existing.pfx)
				}
			}
			claimed = append(claimed, claimedRange{peer: p.Name, pfx: pfx})
		}
	}
	return nil
}

func Render(list []Peer) ([]byte, error) {
	if err := ValidateList(list, ""); err != nil {
		return nil, err
	}
	var b strings.Builder
	b.WriteString("# Managed by tsubasax-node. Do not edit manually; use `tsubasax-node peers`.\n")
	for _, p := range list {
		b.WriteByte('\n')
		b.WriteByte('[')
		b.WriteString(p.Name)
		b.WriteString("]\n")
		b.WriteString("password = ")
		b.WriteString(strconv.Quote(p.Password))
		b.WriteByte('\n')

		switch {
		case p.To != "":
			b.WriteString("to = ")
			b.WriteString(strconv.Quote(p.To))
			b.WriteByte('\n')
		case p.StreamsOnly:
			b.WriteString("ips = \"none\"\n")
		default:
			quotedIPs := make([]string, 0, len(p.IPs))
			for _, raw := range p.IPs {
				_, normalized, err := ParseIPOrPrefix(raw)
				if err != nil {
					return nil, err
				}
				quotedIPs = append(quotedIPs, strconv.Quote(normalized))
			}
			b.WriteString("ips = [")
			b.WriteString(strings.Join(quotedIPs, ", "))
			b.WriteString("]\n")
		}
		if reason := strings.TrimSpace(p.Refuse); reason != "" {
			b.WriteString("refuse = ")
			b.WriteString(strconv.Quote(reason))
			b.WriteByte('\n')
		}
	}
	return []byte(b.String()), nil
}

type Store struct {
	Path           string
	LockPath       string
	ServerTunCIDR  string
	ServerTunCIDR6 string
}

type AddOptions struct {
	Name        string
	Password    string
	IPs         []string
	StreamsOnly bool
	To          string
}

func (s *Store) serverCIDRs() string {
	if strings.TrimSpace(s.ServerTunCIDR6) == "" {
		return strings.TrimSpace(s.ServerTunCIDR)
	}
	return strings.TrimSpace(s.ServerTunCIDR) + "," + strings.TrimSpace(s.ServerTunCIDR6)
}

func (s *Store) withLock(fn func() error) error {
	lockPath := s.LockPath
	if lockPath == "" {
		lockPath = s.Path + ".lock"
	}
	unlock, err := system.LockFile(lockPath)
	if err != nil {
		return err
	}
	defer func() { _ = unlock() }()
	return fn()
}

func (s *Store) readUnlocked() ([]Peer, error) {
	data, err := os.ReadFile(s.Path)
	if err != nil {
		return nil, err
	}
	return Parse(data)
}

func (s *Store) writeUnlocked(list []Peer) error {
	if err := ValidateList(list, s.serverCIDRs()); err != nil {
		return err
	}
	rendered, err := Render(list)
	if err != nil {
		return err
	}
	return system.WriteFileAtomic(s.Path, rendered, 0o600)
}

func (s *Store) List() ([]Peer, error) {
	var out []Peer
	err := s.withLock(func() error {
		var rerr error
		out, rerr = s.readUnlocked()
		return rerr
	})
	return out, err
}

func (s *Store) Get(name string) (Peer, error) {
	list, err := s.List()
	if err != nil {
		return Peer{}, err
	}
	for _, p := range list {
		if p.Name == name {
			return p, nil
		}
	}
	return Peer{}, fmt.Errorf("%w: %s", ErrPeerNotFound, name)
}

func (s *Store) Add(opts AddOptions) (Peer, error) {
	if err := ValidateName(opts.Name); err != nil {
		return Peer{}, err
	}
	var created Peer
	err := s.withLock(func() error {
		var list []Peer
		if data, rerr := os.ReadFile(s.Path); rerr == nil {
			parsed, perr := Parse(data)
			if perr != nil {
				return perr
			}
			list = parsed
		} else if !errors.Is(rerr, os.ErrNotExist) {
			return rerr
		}

		if len(list) >= MaxPeers {
			return ErrMaxPeers
		}
		for _, p := range list {
			if p.Name == opts.Name {
				return fmt.Errorf("%w: %s", ErrPeerExists, opts.Name)
			}
		}

		pw := strings.TrimSpace(opts.Password)
		if pw == "" {
			var gerr error
			pw, gerr = GeneratePassword()
			if gerr != nil {
				return gerr
			}
		}

		to := strings.TrimSpace(opts.To)
		if to != "" {
			if len(opts.IPs) > 0 || opts.StreamsOnly {
				return fmt.Errorf("peer [%s]: --to cannot be combined with --ips or --streams-only", opts.Name)
			}
			if verr := config.ValidateMeshNodeName(to); verr != nil {
				return fmt.Errorf("peer [%s] to: %w", opts.Name, verr)
			}
			created = Peer{
				Name:     opts.Name,
				Password: pw,
				To:       to,
			}
			list = append(list, created)
			return s.writeUnlocked(list)
		}

		streamsOnly := opts.StreamsOnly
		if len(opts.IPs) == 1 && strings.TrimSpace(opts.IPs[0]) == "none" {
			streamsOnly = true
			opts.IPs = nil
		}
		if streamsOnly {
			if len(opts.IPs) > 0 {
				return fmt.Errorf("peer [%s]: streams-only (ips = \"none\") cannot be combined with explicit IPs", opts.Name)
			}
			created = Peer{
				Name:        opts.Name,
				Password:    pw,
				StreamsOnly: true,
			}
			list = append(list, created)
			return s.writeUnlocked(list)
		}

		ips := opts.IPs
		if len(ips) == 0 {
			allocated, aerr := s.allocateNextIPs(list)
			if aerr != nil {
				return aerr
			}
			ips = allocated
		} else {
			normalized := make([]string, 0, len(ips))
			for _, raw := range ips {
				if strings.TrimSpace(raw) == "none" {
					return fmt.Errorf("peer [%s]: \"none\" stands alone for streams-only peers and cannot be combined with addresses", opts.Name)
				}
				_, norm, perr := ParseIPOrPrefix(raw)
				if perr != nil {
					return perr
				}
				normalized = append(normalized, norm)
			}
			ips = normalized
		}

		created = Peer{
			Name:     opts.Name,
			Password: pw,
			IPs:      ips,
		}
		list = append(list, created)
		return s.writeUnlocked(list)
	})
	return created, err
}

func (s *Store) Remove(name string) error {
	return s.withLock(func() error {
		list, err := s.readUnlocked()
		if err != nil {
			return err
		}
		idx := slices.IndexFunc(list, func(p Peer) bool { return p.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: %s", ErrPeerNotFound, name)
		}
		if len(list) == 1 {
			return ErrLastPeerRemove
		}
		list = slices.Delete(list, idx, idx+1)
		return s.writeUnlocked(list)
	})
}

func (s *Store) Revoke(name, reason string) error {
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "revoked"
	}
	return s.withLock(func() error {
		list, err := s.readUnlocked()
		if err != nil {
			return err
		}
		idx := slices.IndexFunc(list, func(p Peer) bool { return p.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: %s", ErrPeerNotFound, name)
		}
		list[idx].Refuse = reason
		return s.writeUnlocked(list)
	})
}

func (s *Store) Restore(name string) error {
	return s.withLock(func() error {
		list, err := s.readUnlocked()
		if err != nil {
			return err
		}
		idx := slices.IndexFunc(list, func(p Peer) bool { return p.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: %s", ErrPeerNotFound, name)
		}
		list[idx].Refuse = ""
		return s.writeUnlocked(list)
	})
}

func (s *Store) Rotate(name, newPassword string) (Peer, error) {
	var updated Peer
	err := s.withLock(func() error {
		list, err := s.readUnlocked()
		if err != nil {
			return err
		}
		idx := slices.IndexFunc(list, func(p Peer) bool { return p.Name == name })
		if idx < 0 {
			return fmt.Errorf("%w: %s", ErrPeerNotFound, name)
		}
		pw := strings.TrimSpace(newPassword)
		if pw == "" {
			var gerr error
			pw, gerr = GeneratePassword()
			if gerr != nil {
				return gerr
			}
		}
		list[idx].Password = pw
		list[idx].Refuse = ""
		updated = list[idx]
		return s.writeUnlocked(list)
	})
	return updated, err
}

func (s *Store) allocateNextIPs(existing []Peer) ([]string, error) {
	var claimed []netip.Prefix
	for _, p := range existing {
		for _, raw := range p.IPs {
			if pfx, _, err := ParseIPOrPrefix(raw); err == nil {
				claimed = append(claimed, pfx)
			}
		}
	}

	v4, err := nextFreeHostInCIDR(s.ServerTunCIDR, claimed)
	if err != nil {
		return nil, fmt.Errorf("allocate IPv4 from %s: %w", s.ServerTunCIDR, err)
	}
	out := []string{v4.String()}

	if strings.TrimSpace(s.ServerTunCIDR6) != "" {
		v6, err := nextFreeHostInCIDR(s.ServerTunCIDR6, claimed)
		if err != nil {
			return nil, fmt.Errorf("allocate IPv6 from %s: %w", s.ServerTunCIDR6, err)
		}
		out = append(out, v6.String())
	}
	return out, nil
}

func nextFreeHostInCIDR(cidr string, claimed []netip.Prefix) (netip.Addr, error) {
	srvPfx, err := netip.ParsePrefix(strings.TrimSpace(cidr))
	if err != nil {
		return netip.Addr{}, err
	}
	netPfx := srvPfx.Masked()
	srvAddr := srvPfx.Addr().Unmap()
	netAddr := netPfx.Addr().Unmap()

	var bcast netip.Addr
	if netAddr.Is4() {
		bcast = lastIPv4InPrefix(netPfx)
	}

	// Start searching from network + 2 (typically .2 when server is .1), wrapping to .1 if server uses another host.
	cand := netAddr.Next()
	for attempts := 0; attempts < 65536 && netPfx.Contains(cand); attempts++ {
		if cand != srvAddr && cand != netAddr && (!bcast.IsValid() || cand != bcast) {
			taken := false
			for _, pfx := range claimed {
				if pfx.Contains(cand) {
					taken = true
					break
				}
			}
			if !taken {
				return cand, nil
			}
		}
		next := cand.Next()
		if !next.IsValid() || next == cand {
			break
		}
		cand = next
	}
	return netip.Addr{}, errors.New("no free host address available in TUN subnet")
}

func lastIPv4InPrefix(pfx netip.Prefix) netip.Addr {
	a := pfx.Masked().Addr().As4()
	hostBits := 32 - pfx.Bits()
	if hostBits <= 0 {
		return pfx.Addr()
	}
	var mask uint32 = (1 << uint(hostBits)) - 1
	ip := binary.BigEndian.Uint32(a[:]) | mask
	var out [4]byte
	binary.BigEndian.PutUint32(out[:], ip)
	return netip.AddrFrom4(out)
}

func trimInlineComment(line string) string {
	quoted := false
	for i := 0; i < len(line); i++ {
		if quoted {
			switch line[i] {
			case '\\':
				i++
			case '"':
				quoted = false
			}
			continue
		}
		switch line[i] {
		case '"':
			quoted = true
		case '#':
			return line[:i]
		}
	}
	return line
}

func parseScalarValue(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("missing value")
	}
	if s[0] == '[' {
		return "", errors.New("expected scalar string, got array")
	}
	if s[0] == '"' {
		val, rest, err := consumeQuotedString(s)
		if err != nil {
			return "", err
		}
		if strings.TrimSpace(rest) != "" {
			return "", fmt.Errorf("unexpected trailing characters %q", strings.TrimSpace(rest))
		}
		return val, nil
	}
	if strings.ContainsAny(s, `"[]`) {
		return "", fmt.Errorf("unexpected quote or bracket in %q", s)
	}
	return s, nil
}

func parseStringList(raw string) ([]string, error) {
	s := strings.TrimSpace(raw)
	if len(s) < 2 || s[0] != '[' || s[len(s)-1] != ']' {
		return nil, errors.New("expected array syntax [\"...\"]")
	}
	rest := strings.TrimSpace(s[1 : len(s)-1])
	if rest == "" {
		return []string{}, nil
	}

	items := make([]string, 0, 2)
	for len(rest) > 0 {
		var (
			val string
			err error
		)
		switch rest[0] {
		case ',':
			return nil, errors.New("empty array element")
		case '"':
			val, rest, err = consumeQuotedString(rest)
			if err != nil {
				return nil, err
			}
		default:
			end := strings.IndexByte(rest, ',')
			if end < 0 {
				end = len(rest)
			}
			token := strings.TrimSpace(rest[:end])
			if token == "" {
				return nil, errors.New("empty array element")
			}
			if strings.ContainsAny(token, `"[]`) {
				return nil, fmt.Errorf("unexpected quote or bracket in %q", token)
			}
			val = token
			rest = rest[end:]
		}
		items = append(items, val)

		rest = strings.TrimSpace(rest)
		if rest == "" {
			break
		}
		if rest[0] != ',' {
			return nil, fmt.Errorf("expected ',' between array elements near %q", rest)
		}
		rest = strings.TrimSpace(rest[1:])
	}
	return items, nil
}

func consumeQuotedString(src string) (val string, rest string, err error) {
	if len(src) == 0 || src[0] != '"' {
		return "", "", errors.New("expected double-quoted string")
	}
	lit, err := strconv.QuotedPrefix(src)
	if err != nil {
		return "", "", fmt.Errorf("invalid quoted string: %w", err)
	}
	val, err = strconv.Unquote(lit)
	if err != nil {
		return "", "", fmt.Errorf("invalid quoted string: %w", err)
	}
	return val, src[len(lit):], nil
}
