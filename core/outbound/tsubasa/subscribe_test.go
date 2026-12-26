package tsubasa_test

import (
	"context"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func TestParseURIValidCasesAndRoundTrip(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want tsubasa.Node
	}{
		{
			name: "minimal udp uri defaults name to host:port",
			raw:  "tsubasa://my-secret@198.51.100.10:15300",
			want: tsubasa.Node{
				Name:      "198.51.100.10:15300",
				Server:    "198.51.100.10:15300",
				Password:  "my-secret",
				Transport: "udp",
			},
		},
		{
			name: "tcp with obfs=tls and sni and fragment",
			raw:  "tsubasa://pass:with:colon@edge.example.com:443?transport=tcp&obfs=tls&sni=edge.example.com#Tokyo-01",
			want: tsubasa.Node{
				Name:       "Tokyo-01",
				Server:     "edge.example.com:443",
				Password:   "pass:with:colon",
				Transport:  "tcp",
				Obfs:       true,
				ObfsPrefix: "tls",
				SNI:        "edge.example.com",
			},
		},
		{
			name: "quic look over udp with ipv6 host",
			raw:  "tsubasa://secret@[2001:db8::1]:15300?transport=udp&look=quic&sni=www.example.com#IPv6-QUIC",
			want: tsubasa.Node{
				Name:      "IPv6-QUIC",
				Server:    "[2001:db8::1]:15300",
				Password:  "secret",
				Transport: "udp",
				Look:      "quic",
				SNI:       "www.example.com",
			},
		},
		{
			name: "tls look over faketcp",
			raw:  "tsubasa://secret@198.51.100.20:443?transport=faketcp&look=tls&sni=cdn.example.com#Look-TLS",
			want: tsubasa.Node{
				Name:      "Look-TLS",
				Server:    "198.51.100.20:443",
				Password:  "secret",
				Transport: "faketcp",
				Look:      "tls",
				SNI:       "cdn.example.com",
			},
		},
		{
			name: "via relay chain over udp",
			raw:  "tsubasa://exit-pass@relay.example.com:15300?obfs=tls&via=hop-pass#Relay-Chain",
			want: tsubasa.Node{
				Name:       "Relay-Chain",
				Server:     "relay.example.com:15300",
				Password:   "exit-pass",
				Transport:  "udp",
				Obfs:       true,
				ObfsPrefix: "tls",
				Via:        "hop-pass",
			},
		},
		{
			name: "yamabiko quic obfs and hop range compatibility",
			raw:  "tsubasa://yamabiko-pass@198.51.100.30:15300?obfs=quic&hop=15000-15999#Tokyo-2",
			want: tsubasa.Node{
				Name:       "Tokyo-2",
				Server:     "198.51.100.30:15300",
				Password:   "yamabiko-pass",
				Transport:  "udp",
				Obfs:       true,
				ObfsPrefix: "tls",
			},
		},
		{
			name: "yamabiko dtls obfs compatibility",
			raw:  "tsubasa://yamabiko-pass@198.51.100.31:15300?obfs=dtls#Osaka-1",
			want: tsubasa.Node{
				Name:       "Osaka-1",
				Server:     "198.51.100.31:15300",
				Password:   "yamabiko-pass",
				Transport:  "udp",
				Obfs:       true,
				ObfsPrefix: "tls",
			},
		},
		{
			name: "auto fallback transport with sni",
			raw:  "tsubasa://secret@198.51.100.30:443?transport=auto&sni=auto.example.com#Auto-Edge",
			want: tsubasa.Node{
				Name:      "Auto-Edge",
				Server:    "198.51.100.30:443",
				Password:  "secret",
				Transport: "auto",
				SNI:       "auto.example.com",
			},
		},
		{
			name: "obfs random prefix none",
			raw:  "tsubasa://secret@198.51.100.40:15300?obfs=random#Obfs-Random",
			want: tsubasa.Node{
				Name:       "Obfs-Random",
				Server:     "198.51.100.40:15300",
				Password:   "secret",
				Transport:  "udp",
				Obfs:       true,
				ObfsPrefix: "none",
			},
		},
		{
			name: "obfs explicitly disabled",
			raw:  "tsubasa://secret@198.51.100.41:15300?obfs=none#Obfs-None",
			want: tsubasa.Node{
				Name:      "Obfs-None",
				Server:    "198.51.100.41:15300",
				Password:  "secret",
				Transport: "udp",
				Obfs:      false,
			},
		},
		{
			name: "auto fallback with self-signed tls pin",
			raw:  "tsubasa://secret@198.51.100.42:443?transport=auto&obfs=tls&sni=node.tsubasax.local&pin=SHA256:01:23:45:67:89:AB:CD:EF:0123456789abcdef0123456789abcdef0123456789abcdef#Pinned-Node",
			want: tsubasa.Node{
				Name:       "Pinned-Node",
				Server:     "198.51.100.42:443",
				Password:   "secret",
				Transport:  "auto",
				Obfs:       true,
				ObfsPrefix: "tls",
				SNI:        "node.tsubasax.local",
				Pin:        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
			},
		},
		{
			name: "also multi-entry over udp",
			raw:  "tsubasa://secret@198.51.100.50:15300?also=2001:db8::7,198.51.100.4:15320,[2001:db8::9]:443#Multi-Way",
			want: tsubasa.Node{
				Name:      "Multi-Way",
				Server:    "198.51.100.50:15300",
				Password:  "secret",
				Transport: "udp",
				Also:      "2001:db8::7,198.51.100.4:15320,[2001:db8::9]:443",
			},
		},
		{
			name: "also multi-entry over faketcp-auto with quic look",
			raw:  "tsubasa://secret@198.51.100.51:443?transport=faketcp-auto&look=quic&sni=www.example.com&also=198.51.100.52#Multi-FTCP",
			want: tsubasa.Node{
				Name:      "Multi-FTCP",
				Server:    "198.51.100.51:443",
				Password:  "secret",
				Transport: "faketcp-auto",
				Look:      "quic",
				SNI:       "www.example.com",
				Also:      "198.51.100.52",
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := tsubasa.ParseURI(tc.raw)
			require.NoError(t, err)
			assert.Equal(t, tc.want, got)

			roundTrip, err := tsubasa.ParseURI(got.URI())
			require.NoError(t, err)
			assert.Equal(t, tc.want, roundTrip)

			opts := got.ToOutboundOptions()
			assert.Equal(t, tc.want.Server, opts.Server)
			assert.Equal(t, tc.want.Transport, opts.Transport)
			assert.Equal(t, tc.want.Pin, opts.TLSPin)
			if tc.want.Also != "" {
				assert.Equal(t, strings.Split(tc.want.Also, ","), opts.Also)
				assert.Len(t, got.Ways(), len(opts.Also))
			} else {
				assert.Empty(t, opts.Also)
				assert.Empty(t, got.Ways())
			}
		})
	}
}

func TestParseURIRejectsMalformedInputs(t *testing.T) {
	cases := []struct {
		name string
		raw  string
	}{
		{name: "empty", raw: "   "},
		{name: "wrong scheme", raw: "vless://uuid@198.51.100.1:443"},
		{name: "missing password", raw: "tsubasa://198.51.100.1:15300"},
		{name: "missing port", raw: "tsubasa://pass@198.51.100.1"},
		{name: "missing host", raw: "tsubasa://pass@:15300"},
		{name: "port zero", raw: "tsubasa://pass@198.51.100.1:0"},
		{name: "port overflow", raw: "tsubasa://pass@198.51.100.1:70000"},
		{name: "port non numeric", raw: "tsubasa://pass@198.51.100.1:abc"},
		{name: "control newline", raw: "tsubasa://pass@198.51.100.1:15300\n#x"},
		{name: "unknown transport", raw: "tsubasa://pass@198.51.100.1:15300?transport=quic"},
		{name: "unknown obfs", raw: "tsubasa://pass@198.51.100.1:15300?obfs=http"},
		{name: "unknown look", raw: "tsubasa://pass@198.51.100.1:15300?look=h2&sni=a.com"},
		{name: "via with tcp", raw: "tsubasa://pass@198.51.100.1:443?transport=tcp&via=relay"},
		{name: "look quic without sni", raw: "tsubasa://pass@198.51.100.1:15300?look=quic"},
		{name: "look quic with obfs", raw: "tsubasa://pass@198.51.100.1:15300?look=quic&sni=a.com&obfs=tls"},
		{name: "look quic with tcp", raw: "tsubasa://pass@198.51.100.1:443?transport=tcp&look=quic&sni=a.com"},
		{name: "look tls with udp", raw: "tsubasa://pass@198.51.100.1:15300?transport=udp&look=tls&sni=a.com"},
		{name: "look tls with tcp", raw: "tsubasa://pass@198.51.100.1:443?transport=tcp&look=tls&sni=a.com"},
		{name: "invalid pin length", raw: "tsubasa://pass@198.51.100.1:443?transport=auto&pin=deadbeef"},
		{name: "pin with look tls", raw: "tsubasa://pass@198.51.100.1:443?transport=faketcp&look=tls&sni=a.com&pin=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},
		{name: "also with hostname", raw: "tsubasa://pass@198.51.100.1:15300?also=other.example"},
		{name: "also with empty entry", raw: "tsubasa://pass@198.51.100.1:15300?also=198.51.100.2,"},
		{name: "also with port zero", raw: "tsubasa://pass@198.51.100.1:15300?also=198.51.100.2:0"},
		{name: "also with faketcp", raw: "tsubasa://pass@198.51.100.1:15300?transport=faketcp&also=198.51.100.2"},
		{name: "also with auto", raw: "tsubasa://pass@198.51.100.1:15300?transport=auto&also=198.51.100.2"},
		{name: "also with tcp", raw: "tsubasa://pass@198.51.100.1:443?transport=tcp&also=198.51.100.2"},
		{name: "also with via", raw: "tsubasa://pass@198.51.100.1:15300?via=relay&also=198.51.100.2"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := tsubasa.ParseURI(tc.raw)
			require.Error(t, err)
		})
	}
}

func TestParseSubscriptionFormatsAndErrors(t *testing.T) {
	plain := strings.Join([]string{
		"# comment line",
		"",
		"tsubasa://p1@198.51.100.1:15300?obfs=tls#NodeA",
		"vmess://ignored-non-tsubasa-line",
		"tsubasa://p2@198.51.100.2:443?transport=tcp&sni=example.com#NodeB",
	}, "\r\n")

	t.Run("plaintext subscription", func(t *testing.T) {
		nodes, err := tsubasa.ParseSubscription([]byte(plain))
		require.NoError(t, err)
		require.Len(t, nodes, 2)
		assert.Equal(t, "NodeA", nodes[0].Name)
		assert.Equal(t, "NodeB", nodes[1].Name)
	})

	encodings := []struct {
		name string
		enc  *base64.Encoding
	}{
		{"std", base64.StdEncoding},
		{"raw_std", base64.RawStdEncoding},
		{"url", base64.URLEncoding},
		{"raw_url", base64.RawURLEncoding},
	}
	for _, tc := range encodings {
		t.Run("base64_"+tc.name, func(t *testing.T) {
			encoded := tc.enc.EncodeToString([]byte(plain))
			wrapped := encoded[:16] + "\n" + encoded[16:]
			nodes, err := tsubasa.ParseSubscription([]byte(wrapped))
			require.NoError(t, err)
			require.Len(t, nodes, 2)
			assert.Equal(t, "198.51.100.1:15300", nodes[0].Server)
			assert.Equal(t, "198.51.100.2:443", nodes[1].Server)
		})
	}

	t.Run("rejects empty and missing nodes", func(t *testing.T) {
		_, err := tsubasa.ParseSubscription([]byte("   "))
		require.Error(t, err)
		_, err = tsubasa.ParseSubscription([]byte("# only comments\nvmess://foo"))
		require.Error(t, err)
	})

	t.Run("rejects malformed tsubasa line inside subscription", func(t *testing.T) {
		body := "tsubasa://p1@198.51.100.1:15300#Good\ntsubasa://p2@bad-no-port#Bad\n"
		_, err := tsubasa.ParseSubscription([]byte(body))
		require.Error(t, err)
	})

	t.Run("rejects body exceeding max size", func(t *testing.T) {
		big := make([]byte, tsubasa.MaxSubscriptionBody+1)
		_, err := tsubasa.ParseSubscription(big)
		require.Error(t, err)
	})
}

func TestFetchSubscriptionHTTPContracts(t *testing.T) {
	var srvURL string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ok":
			_, _ = w.Write([]byte(base64.StdEncoding.EncodeToString([]byte("tsubasa://pass@198.51.100.10:15300#Edge1\n"))))
		case "/fail":
			w.WriteHeader(http.StatusUnauthorized)
		case "/huge":
			chunk := strings.Repeat("a", 64*1024)
			for range (tsubasa.MaxSubscriptionBody / len(chunk)) + 2 {
				_, _ = w.Write([]byte(chunk))
			}
		case "/loop":
			http.Redirect(w, r, srvURL+"/loop", http.StatusFound)
		}
	}))
	defer srv.Close()
	srvURL = srv.URL

	tlsSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, srv.URL+"/ok", http.StatusFound)
	}))
	defer tlsSrv.Close()

	nodes, err := tsubasa.FetchSubscription(context.Background(), srv.Client(), srv.URL+"/ok")
	require.NoError(t, err)
	require.Len(t, nodes, 1)
	assert.Equal(t, "Edge1", nodes[0].Name)

	_, err = tsubasa.FetchSubscription(nil, srv.Client(), srv.URL+"/ok") //nolint:staticcheck // testing nil context guard
	require.Error(t, err)

	_, err = tsubasa.FetchSubscription(context.Background(), srv.Client(), srv.URL+"/fail")
	require.Error(t, err)

	_, err = tsubasa.FetchSubscription(context.Background(), srv.Client(), srv.URL+"/huge")
	require.Error(t, err)

	_, err = tsubasa.FetchSubscription(context.Background(), srv.Client(), srv.URL+"/loop")
	require.Error(t, err)

	_, err = tsubasa.FetchSubscription(context.Background(), tlsSrv.Client(), tlsSrv.URL+"/downgrade")
	require.Error(t, err)

	_, err = tsubasa.FetchSubscription(context.Background(), srv.Client(), "file:///etc/passwd")
	require.Error(t, err)
}

func FuzzParseURI(f *testing.F) {
	f.Add("tsubasa://secret@198.51.100.1:15300#Tokyo")
	f.Add("tsubasa://p:w@[2001:db8::1]:443?transport=tcp&obfs=tls&sni=example.com#v6")
	f.Add("tsubasa://secret@198.51.100.1:15300?look=quic&sni=example.com")
	f.Add("tsubasa://secret@198.51.100.1:15300?also=2001:db8::1,198.51.100.2:443")
	f.Add("tsubasa://")
	f.Add("http://127.0.0.1:8080")
	f.Fuzz(func(t *testing.T, input string) {
		node, err := tsubasa.ParseURI(input)
		if err != nil {
			return
		}
		if node.Server == "" || node.Name == "" {
			t.Fatalf("parsed node missing required fields: %+v", node)
		}
		reparsed, err := tsubasa.ParseURI(node.URI())
		if err != nil {
			t.Fatalf("round-trip ParseURI(%q) failed: %v", node.URI(), err)
		}
		if reparsed.Server != node.Server || reparsed.Transport != node.Transport || reparsed.Obfs != node.Obfs {
			t.Fatalf("round-trip mismatch: got %+v, want %+v", reparsed, node)
		}
	})
}

func FuzzParseSubscription(f *testing.F) {
	f.Add([]byte("tsubasa://pass@198.51.100.1:15300#One\ntsubasa://pass2@198.51.100.2:443?transport=tcp#Two"))
	f.Add([]byte(base64.StdEncoding.EncodeToString([]byte("tsubasa://pass@198.51.100.1:15300#B64"))))
	f.Add([]byte(""))
	f.Add([]byte("not-base64-not-tsubasa"))
	f.Fuzz(func(t *testing.T, data []byte) {
		nodes, err := tsubasa.ParseSubscription(data)
		if err != nil {
			return
		}
		if len(nodes) == 0 || len(nodes) > tsubasa.MaxSubscriptionNodes {
			t.Fatalf("unexpected node count: %d", len(nodes))
		}
	})
}
