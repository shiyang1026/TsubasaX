package tsubasa_test

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func TestCheckConfigValidatesTsubasaOutboundOptions(t *testing.T) {
	pskBytes := make([]byte, 32)
	for i := range pskBytes {
		pskBytes[i] = byte(i + 1)
	}
	pskHex := hex.EncodeToString(pskBytes)
	pskB64 := base64.RawURLEncoding.EncodeToString(pskBytes)

	validCases := []struct {
		name              string
		plaintextPassword bool
		config            string
	}{
		{
			name:              "basic udp with password",
			plaintextPassword: true,
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-udp",
					"server": "198.51.100.10:15300",
					"password": "test-password",
					"fec": true,
					"harq": true,
					"paths": 4,
					"hop": "5m"
				}],
				"route": {"final": "ts-udp"}
			}`,
		},
		{
			name: "server and server_port with hex psk",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-psk-hex",
					"server": "198.51.100.10",
					"server_port": 15300,
					"psk": "` + pskHex + `"
				}],
				"route": {"final": "ts-psk-hex"}
			}`,
		},
		{
			name: "auto fallback with base64 psk and tls sni",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-auto",
					"server": "198.51.100.10:15300",
					"tcp_server": "198.51.100.10:443",
					"transport": "auto",
					"sni": "edge.example.com",
					"fallback_timeout": "3s",
					"psk": "` + pskB64 + `",
					"idle_timeout": "90s"
				}],
				"route": {"final": "ts-auto"}
			}`,
		},
		{
			name:              "look quic over udp with hello browser",
			plaintextPassword: true,
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-look-quic",
					"server": "198.51.100.10:443",
					"password": "test-password",
					"look": "quic",
					"hello": "browser",
					"sni": "www.example.com"
				}],
				"route": {"final": "ts-look-quic"}
			}`,
		},
		{
			name: "obfs enabled with empty auto obfs_prefix",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-obfs-auto",
					"server": "198.51.100.10:15300",
					"psk": "` + pskHex + `",
					"obfs": true,
					"obfs_prefix": ""
				}],
				"route": {"final": "ts-obfs-auto"}
			}`,
		},
		{
			name:              "look tls over faketcp",
			plaintextPassword: true,
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-look-tls",
					"server": "198.51.100.10:443",
					"password": "test-password",
					"transport": "faketcp",
					"look": "tls",
					"sni": "www.example.com"
				}],
				"route": {"final": "ts-look-tls"}
			}`,
		},
		{
			name:              "via relay chain with ipv6 inner tun addr",
			plaintextPassword: true,
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-via",
					"server": "198.51.100.10:15300",
					"password": "exit-password",
					"via_password": "hop-password",
					"tun_addr": "10.9.0.2/24",
					"tun_addr6": "fd09::2/64"
				}],
				"route": {"final": "ts-via"}
			}`,
		},
		{
			name: "auto transport with sha256 tls_pin",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-pin",
					"server": "198.51.100.10:443",
					"psk": "` + pskHex + `",
					"transport": "auto",
					"sni": "edge.example.com",
					"tls_pin": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
				}],
				"route": {"final": "ts-pin"}
			}`,
		},
		{
			name: "also multi-entry with udp and max_rate and http3_downgrade",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-also",
					"server": "198.51.100.10:15300",
					"psk": "` + pskHex + `",
					"also": ["2001:db8::10", "198.51.100.11:15320", "[2001:db8::12]:443"],
					"max_rate": "30M",
					"http3_downgrade": false
				}],
				"route": {"final": "ts-also"}
			}`,
		},
		{
			name: "also with faketcp-auto and look quic with explicit rests false",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-also-ftcp",
					"server": "198.51.100.10:15300",
					"psk": "` + pskHex + `",
					"transport": "faketcp-auto",
					"also": ["198.51.100.12"],
					"look": "quic",
					"sni": "www.example.com",
					"rests": false,
					"max_rate": "1.5G"
				}],
				"route": {"final": "ts-also-ftcp"}
			}`,
		},
		{
			name: "look quic over udp without sni (auto 16-site selection)",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-look-quic-auto-sni",
					"server": "198.51.100.10:443",
					"psk": "` + pskHex + `",
					"look": "quic",
					"hello": "browser"
				}],
				"route": {"final": "ts-look-quic-auto-sni"}
			}`,
		},
		{
			name: "look tls over faketcp without sni",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-look-tls-auto-sni",
					"server": "198.51.100.10:443",
					"psk": "` + pskHex + `",
					"transport": "faketcp",
					"look": "tls"
				}],
				"route": {"final": "ts-look-tls-auto-sni"}
			}`,
		},
		{
			name: "look quic with explicit rests true",
			config: `{
				"outbounds": [{
					"type": "tsubasa",
					"tag": "ts-rests",
					"server": "198.51.100.10:443",
					"psk": "` + pskHex + `",
					"look": "quic",
					"sni": "www.example.com",
					"rests": true,
					"max_rate": "none"
				}],
				"route": {"final": "ts-rests"}
			}`,
		},
	}

	plugin := tsubasa.Plugin()
	lowMem := engine.IsLowMemory()
	for _, tc := range validCases {
		t.Run("valid/"+tc.name, func(t *testing.T) {
			err := engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON:           []byte(tc.config),
				ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
			})
			if lowMem && tc.plaintextPassword {
				require.ErrorIs(t, err, tsubasa.ErrPlaintextPasswordDisallowed)
				return
			}
			require.NoError(t, err)
		})
	}

	invalidCases := []struct {
		name   string
		config string
	}{
		{
			name:   "missing server",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","password":"pw"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "missing password and psk",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid psk length",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"deadbeef"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid transport",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","transport":"ws"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "via with tcp transport",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","password":"pw","via_password":"hop","transport":"tcp"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "look quic with obfs",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","password":"pw","look":"quic","sni":"a.com","obfs":true}],"route":{"final":"bad"}}`,
		},
		{
			name:   "paths out of range",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","paths":99}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid tun_addr",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","tun_addr":"0.0.0.0"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "bad window syntax",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","window":"not-a-window"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "both server host:port and server_port",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","server_port":15300,"password":"pw"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid obfs prefix",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","obfs_prefix":"http"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid hello value",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","look":"quic","sni":"www.example.com","hello":"safari"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "negative mtu",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","mtu":-1}],"route":{"final":"bad"}}`,
		},
		{
			name:   "negative tun_mtu",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","tun_mtu":-10}],"route":{"final":"bad"}}`,
		},
		{
			name:   "negative stream_send_buffer",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","stream_send_buffer":-1}],"route":{"final":"bad"}}`,
		},
		{
			name:   "negative fec_max_gen",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","fec_max_gen":-4}],"route":{"final":"bad"}}`,
		},
		{
			name:   "fec_residual_target out of range",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","password":"pw","fec_residual_target":1.5}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid tls_pin digest",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","tls_pin":"not-a-sha256"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "bare tcp transport rejected by tsubasa outbound",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","transport":"tcp","sni":"edge.example.com"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "look tls over udp rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","transport":"udp","look":"tls","sni":"a.com"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "tls_pin combined with look",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","transport":"faketcp","look":"tls","sni":"a.com","tls_pin":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "removed cc_compete field rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","cc_compete":true}],"route":{"final":"bad"}}`,
		},
		{
			name:   "removed failover field rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","failover":"3s"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "also with hostname rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","also":["alt.example.com"]}],"route":{"final":"bad"}}`,
		},
		{
			name:   "also with port zero rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","also":["198.51.100.11:0"]}],"route":{"final":"bad"}}`,
		},
		{
			name:   "also with faketcp transport rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","transport":"faketcp","also":["198.51.100.11"]}],"route":{"final":"bad"}}`,
		},
		{
			name:   "also with auto transport rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","transport":"auto","also":["198.51.100.11"]}],"route":{"final":"bad"}}`,
		},
		{
			name:   "also combined with via_psk rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","via_psk":"` + pskHex + `","also":["198.51.100.11"]}],"route":{"final":"bad"}}`,
		},
		{
			name:   "invalid max_rate syntax rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","max_rate":"100"}],"route":{"final":"bad"}}`,
		},
		{
			name:   "rests true without look quic rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:15300","psk":"` + pskHex + `","rests":true}],"route":{"final":"bad"}}`,
		},
		{
			name:   "rests true with via_psk rejected",
			config: `{"outbounds":[{"type":"tsubasa","tag":"bad","server":"198.51.100.10:443","psk":"` + pskHex + `","via_psk":"` + pskHex + `","look":"quic","sni":"www.example.com","rests":true}],"route":{"final":"bad"}}`,
		},
	}

	for _, tc := range invalidCases {
		t.Run("invalid/"+tc.name, func(t *testing.T) {
			err := engine.CheckConfig(context.Background(), engine.Options{
				ConfigJSON:           []byte(strings.TrimSpace(tc.config)),
				ExtraOutboundPlugins: []engine.OutboundPlugin{plugin},
			})
			require.Error(t, err)
		})
	}
}
