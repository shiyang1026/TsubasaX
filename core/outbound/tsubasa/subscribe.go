package tsubasa

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"time"
)

const (
	MaxSubscriptionBody  = 4 << 20
	MaxSubscriptionNodes = 4096
	defaultFetchTimeout  = 15 * time.Second
	maxFetchRedirects    = 5
)

type Node struct {
	Name       string `json:"name"`
	Server     string `json:"server"`
	Password   string `json:"password"`
	Transport  string `json:"transport"`
	Obfs       bool   `json:"obfs"`
	ObfsPrefix string `json:"obfs_prefix"`
	SNI        string `json:"sni,omitempty"`
	Pin        string `json:"pin,omitempty"`
	Look       string `json:"look,omitempty"`
	Hello      string `json:"hello,omitempty"`
	Also       string `json:"also,omitempty"`
	Via        string `json:"via,omitempty"`
	IP         string `json:"ip,omitempty"`
}

func (n Node) Ways() []netip.AddrPort {
	ways, _, _, err := parseAlsoString(n.Also)
	if err != nil {
		return nil
	}
	return ways
}

func ParseURI(raw string) (Node, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return Node{}, errors.New("tsubasa uri must not be empty")
	}
	if strings.ContainsAny(trimmed, "\r\n\x00") {
		return Node{}, errors.New("tsubasa uri contains control characters")
	}

	u, err := url.Parse(trimmed)
	if err != nil {
		return Node{}, errors.New("parse tsubasa uri: invalid uri syntax")
	}
	if !strings.Contains(trimmed, "://") {
		return Node{}, fmt.Errorf("unsupported uri scheme (expected %q)", Type)
	}
	if !strings.EqualFold(u.Scheme, Type) {
		return Node{}, fmt.Errorf("unsupported uri scheme %q (expected %q)", u.Scheme, Type)
	}
	if u.Host == "" {
		return Node{}, errors.New("tsubasa uri missing host:port")
	}

	normalizedServer, err := parseHostPortStrict(u.Host)
	if err != nil {
		return Node{}, errors.New("tsubasa uri server must be host:port with valid port")
	}

	q := u.Query()
	rawObfs := strings.ToLower(strings.TrimSpace(q.Get("obfs")))
	node := Node{
		Name:      strings.TrimSpace(u.Fragment),
		Server:    normalizedServer,
		Transport: strings.ToLower(strings.TrimSpace(q.Get("transport"))),
		SNI:       strings.TrimSpace(q.Get("sni")),
		Look:      strings.ToLower(strings.TrimSpace(q.Get("look"))),
		Hello:     strings.ToLower(strings.TrimSpace(q.Get("hello"))),
		Also:      strings.TrimSpace(q.Get("also")),
		Via:       q.Get("via"),
		IP:        q.Get("ip"),
	}
	if u.User != nil {
		node.Password = u.User.Username()
		if suffix, ok := u.User.Password(); ok {
			node.Password += ":" + suffix
		}
	}
	if node.Password == "" {
		return Node{}, errors.New("tsubasa uri missing password")
	}

	if node.Transport == "" {
		node.Transport = TransportUDP
	}
	switch node.Transport {
	case TransportUDP, TransportTCP, TransportAuto, TransportFakeTCP, TransportFakeTCPAuto:
	default:
		return Node{}, fmt.Errorf("unsupported transport %q", node.Transport)
	}
	if node.Via != "" && (node.Transport == TransportTCP || node.Transport == TransportAuto) {
		return Node{}, fmt.Errorf("via relay chain is incompatible with transport %q", node.Transport)
	}
	if node.Also != "" {
		_, _, canonicalAlso, alsoErr := parseAlsoString(node.Also)
		if alsoErr != nil {
			return Node{}, fmt.Errorf("also=%q: %w", node.Also, alsoErr)
		}
		if node.Transport != TransportUDP && node.Transport != TransportFakeTCPAuto {
			return Node{}, fmt.Errorf("also is only supported with transport udp or faketcp-auto, not %q", node.Transport)
		}
		if node.Via != "" {
			return Node{}, errors.New("also cannot be combined with via relay chain")
		}
		node.Also = canonicalAlso
	}

	switch rawObfs {
	case "", "none", "false", "0":
		node.Obfs = false
		node.ObfsPrefix = ""
	case "tls", "quic", "dtls":
		// Leave obfs_prefix empty (auto) so UDP uses plain random obfs without a 17 03 03
		// TLS record prefix while FakeTCP keeps TLS record framing.
		node.Obfs = true
		node.ObfsPrefix = ""
	case "random", "plain", "true", "1":
		node.Obfs = true
		node.ObfsPrefix = "none"
	default:
		return Node{}, fmt.Errorf("unsupported obfs %q", rawObfs)
	}

	rawPin := strings.TrimSpace(q.Get("pin"))
	if rawPin != "" {
		_, normalizedPin, pinErr := ParseTLSPin(rawPin)
		if pinErr != nil {
			return Node{}, pinErr
		}
		node.Pin = normalizedPin
	}

	switch node.Hello {
	case "", "browser":
	default:
		return Node{}, fmt.Errorf("unsupported hello %q", node.Hello)
	}

	switch node.Look {
	case "":
		node.Hello = ""
	case "quic", "tls":
		allowed := map[string][]string{
			"quic": {TransportUDP, TransportAuto, TransportFakeTCPAuto},
			"tls":  {TransportFakeTCP},
		}[node.Look]
		if node.SNI == "" {
			return Node{}, fmt.Errorf("look=%s requires sni", node.Look)
		}
		if !slices.Contains(allowed, node.Transport) {
			return Node{}, fmt.Errorf("look=%s is incompatible with transport %q", node.Look, node.Transport)
		}
		if node.Obfs {
			return Node{}, fmt.Errorf("look=%s cannot be combined with obfs", node.Look)
		}
		if node.Pin != "" {
			return Node{}, fmt.Errorf("look=%s cannot be combined with pin", node.Look)
		}
	default:
		return Node{}, fmt.Errorf("unsupported look %q", node.Look)
	}

	if node.IP != "" {
		canonicalIP, _, _, ipErr := parseNodeIP(node.IP)
		if ipErr != nil {
			return Node{}, fmt.Errorf("invalid ip: %w", ipErr)
		}
		node.IP = canonicalIP
	}

	if node.Name == "" {
		node.Name = normalizedServer
	}
	return node, nil
}

func (n Node) URI() string {
	u := url.URL{
		Scheme:   Type,
		Host:     n.Server,
		Fragment: n.Name,
	}
	if n.Password != "" {
		u.User = url.User(n.Password)
	}
	q := url.Values{}
	if n.Transport != "" && n.Transport != TransportUDP {
		q.Set("transport", n.Transport)
	}
	if n.Obfs {
		if n.ObfsPrefix == "none" {
			q.Set("obfs", "random")
		} else {
			q.Set("obfs", "tls")
		}
	}
	if n.SNI != "" {
		q.Set("sni", n.SNI)
	}
	if n.Pin != "" {
		q.Set("pin", n.Pin)
	}
	if n.Look != "" {
		q.Set("look", n.Look)
		if n.Hello == "browser" {
			q.Set("hello", n.Hello)
		}
	}
	if n.Also != "" {
		q.Set("also", n.Also)
	}
	if n.Via != "" {
		q.Set("via", n.Via)
	}
	if n.IP != "" {
		q.Set("ip", n.IP)
	}
	u.RawQuery = q.Encode()
	return u.String()
}

func (n Node) ToOutboundOptions() Options {
	obfs := n.Obfs
	var also []string
	if n.Also != "" {
		_, list, _, err := parseAlsoString(n.Also)
		if err == nil {
			also = list
		} else {
			also = strings.Split(n.Also, ",")
		}
	}
	var tunAddr, tunAddr6 string
	if n.IP != "" {
		if _, v4, v6, err := parseNodeIP(n.IP); err == nil {
			if v4.IsValid() {
				tunAddr = v4.String()
			}
			if v6.IsValid() {
				tunAddr6 = v6.String()
			}
		}
	}
	return Options{
		Server:      n.Server,
		Also:        also,
		Password:    n.Password,
		ViaPassword: n.Via,
		Transport:   n.Transport,
		Obfs:        &obfs,
		ObfsPrefix:  n.ObfsPrefix,
		SNI:         n.SNI,
		TLSPin:      n.Pin,
		Look:        n.Look,
		Hello:       n.Hello,
		IP:          n.IP,
		TunAddr:     tunAddr,
		TunAddr6:    tunAddr6,
	}
}

func ParseSubscription(body []byte) ([]Node, error) {
	if len(body) > MaxSubscriptionBody {
		return nil, fmt.Errorf("subscription body exceeds %d bytes", MaxSubscriptionBody)
	}
	text := strings.TrimSpace(string(body))
	if text == "" {
		return nil, errors.New("subscription body is empty")
	}
	if !strings.Contains(strings.ToLower(text), "tsubasa://") {
		if decoded, ok := tryDecodeBase64Subscription(text); ok {
			text = decoded
		}
	}

	var nodes []Node
	for line := range strings.FieldsFuncSeq(text, func(r rune) bool { return r == '\n' || r == '\r' }) {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if !hasTsubasaScheme(line) {
			continue
		}
		node, err := ParseURI(line)
		if err != nil {
			return nil, err
		}
		nodes = append(nodes, node)
		if len(nodes) > MaxSubscriptionNodes {
			return nil, fmt.Errorf("subscription node count exceeds %d", MaxSubscriptionNodes)
		}
	}
	if len(nodes) == 0 {
		return nil, errors.New("no tsubasa:// nodes found in subscription")
	}
	return nodes, nil
}

func FetchSubscription(ctx context.Context, client *http.Client, rawURL string) ([]Node, error) {
	if ctx == nil {
		return nil, errors.New("context must not be nil")
	}
	trimmedURL := strings.TrimSpace(rawURL)
	parsedURL, err := url.Parse(trimmedURL)
	if err != nil {
		return nil, errors.New("invalid subscription url")
	}
	if !strings.Contains(trimmedURL, "://") {
		return nil, errors.New("unsupported subscription url scheme")
	}
	if parsedURL.Scheme != "http" && parsedURL.Scheme != "https" {
		return nil, fmt.Errorf("unsupported subscription url scheme %q", parsedURL.Scheme)
	}
	if parsedURL.Host == "" {
		return nil, errors.New("subscription url missing host")
	}

	fetchCtx, cancel := context.WithTimeout(ctx, defaultFetchTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, parsedURL.String(), nil)
	if err != nil {
		return nil, errors.New("create subscription request: invalid request")
	}
	req.Header.Set("User-Agent", "tsubasax-core")

	var httpClient *http.Client
	if client == nil {
		httpClient = &http.Client{
			Timeout:       defaultFetchTimeout,
			CheckRedirect: subscriptionRedirectPolicy,
		}
	} else {
		cloned := *client
		if cloned.CheckRedirect == nil {
			cloned.CheckRedirect = subscriptionRedirectPolicy
		}
		httpClient = &cloned
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch subscription: %w", unwrapURLError(err))
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("fetch subscription: HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, MaxSubscriptionBody+1))
	if err != nil {
		return nil, fmt.Errorf("read subscription body: %w", unwrapURLError(err))
	}
	if len(body) > MaxSubscriptionBody {
		return nil, fmt.Errorf("subscription body exceeds %d bytes", MaxSubscriptionBody)
	}
	return ParseSubscription(body)
}

func unwrapURLError(err error) error {
	for {
		var urlErr *url.Error
		if !errors.As(err, &urlErr) || urlErr.Err == nil {
			return err
		}
		err = urlErr.Err
	}
}

func subscriptionRedirectPolicy(req *http.Request, via []*http.Request) error {
	if len(via) >= maxFetchRedirects {
		return fmt.Errorf("stopped after %d redirects", maxFetchRedirects)
	}
	if req.URL.Scheme != "http" && req.URL.Scheme != "https" {
		return fmt.Errorf("redirect to unsupported scheme %q", req.URL.Scheme)
	}
	if len(via) > 0 && via[0].URL.Scheme == "https" && req.URL.Scheme != "https" {
		return errors.New("refusing https to http redirect downgrade")
	}
	return nil
}

func hasTsubasaScheme(line string) bool {
	if len(line) < len("tsubasa://") {
		return false
	}
	return strings.EqualFold(line[:len("tsubasa://")], "tsubasa://")
}

func tryDecodeBase64Subscription(text string) (string, bool) {
	compact := strings.Join(strings.Fields(text), "")
	if compact == "" {
		return "", false
	}
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		decoded, err := enc.DecodeString(compact)
		if err == nil && strings.Contains(strings.ToLower(string(decoded)), "tsubasa://") {
			return string(decoded), true
		}
	}
	return "", false
}
