package model_test

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/shiyang1026/TsubasaX/server/internal/control/model"
	nodeconfig "github.com/shiyang1026/TsubasaX/server/internal/node/config"
)

func TestValidateLookTransport(t *testing.T) {
	cases := []struct {
		name      string
		look      string
		transport string
		wantErr   bool
	}{
		{name: "empty look allows any", look: "", transport: "tcp", wantErr: false},
		{name: "quic allows udp", look: "quic", transport: "udp", wantErr: false},
		{name: "quic allows auto", look: "quic", transport: "auto", wantErr: false},
		{name: "quic allows faketcp-auto", look: "quic", transport: "faketcp-auto", wantErr: false},
		{name: "quic rejects tcp", look: "quic", transport: "tcp", wantErr: true},
		{name: "quic rejects faketcp", look: "quic", transport: "faketcp", wantErr: true},
		{name: "tls allows faketcp", look: "tls", transport: "faketcp", wantErr: false},
		{name: "tls rejects tcp", look: "tls", transport: "tcp", wantErr: true},
		{name: "tls rejects udp", look: "tls", transport: "udp", wantErr: true},
		{name: "tls rejects auto", look: "tls", transport: "auto", wantErr: true},
		{name: "tls rejects faketcp-auto", look: "tls", transport: "faketcp-auto", wantErr: true},
		{name: "unsupported look rejected", look: "http3", transport: "udp", wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := model.ValidateLookTransport(tc.look, tc.transport)
			if tc.wantErr {
				require.ErrorIs(t, err, model.ErrInvalidInput)
			} else {
				require.NoError(t, err)
			}
		})
	}
}

func TestNodeNormalizeAndValidateLookTLS(t *testing.T) {
	base := model.Node{
		ID:         "look-tls-node",
		Name:       "LookTLS",
		Enabled:    true,
		PublicHost: "look.example.com",
		UDPPort:    443,
		TCPPort:    443,
		TLSMode:    nodeconfig.TLSModeACME,
		SNI:        "look.example.com",
		Look:       "tls",
	}

	tcpNode := base
	tcpNode.Transport = "tcp"
	require.ErrorIs(t, tcpNode.NormalizeAndValidate(), model.ErrInvalidInput)

	// FakeTCP on 443 must reject overlapping AnyTLS TCPPort 443.
	overlapNode := base
	overlapNode.Transport = "faketcp"
	require.ErrorIs(t, overlapNode.NormalizeAndValidate(), model.ErrInvalidInput)

	fakeTCPNode := base
	fakeTCPNode.Transport = "faketcp"
	fakeTCPNode.TCPPort = 0
	fakeTCPNode.TLSMode = nodeconfig.TLSModeNone
	require.NoError(t, fakeTCPNode.NormalizeAndValidate())

	// v313.33: IP public_host with omitted SNI and look_site is valid for both look=quic and look=tls.
	quicAutoSite := model.Node{
		ID:         "look-quic-auto-site",
		Name:       "LookQUICAuto",
		Enabled:    true,
		PublicHost: "203.0.113.55",
		UDPPort:    443,
		TCPPort:    0,
		TLSMode:    nodeconfig.TLSModeNone,
		Obfs:       false,
		Transport:  "udp",
		Look:       "quic",
	}
	require.NoError(t, quicAutoSite.NormalizeAndValidate())

	tlsAutoSite := quicAutoSite
	tlsAutoSite.ID = "look-tls-auto-site"
	tlsAutoSite.Transport = "faketcp"
	tlsAutoSite.Look = "tls"
	require.NoError(t, tlsAutoSite.NormalizeAndValidate())
}

func TestNodeNormalizeAndValidateV312OrchestrationAndViewRedaction(t *testing.T) {
	n := model.Node{
		ID:             "jp-adv",
		Name:           "JP-Adv",
		Enabled:        true,
		PublicHost:     "203.0.113.10",
		UDPPort:        443,
		TCPPort:        0,
		TLSMode:        nodeconfig.TLSModeNone,
		Obfs:           false,
		Transport:      "faketcp-auto",
		Look:           "quic",
		LookSite:       "www.cloudflare.com:443",
		CarryListen:    ":16000-16002",
		CarryPassword:  "relay-chain-secret",
		ClientToClient: true,
		NoTailRepair:   true,
		Also:           []string{"2001:0db8::1", "198.51.100.2:8443"},
	}
	require.NoError(t, n.NormalizeAndValidate())
	require.Equal(t, nodeconfig.WireTransportAuto, n.EffectiveWireTransport())
	require.Equal(t, []string{"2001:db8::1", "198.51.100.2:8443"}, n.Also)

	view := n.View()
	require.True(t, view.CarryPasswordSet)
	require.Equal(t, ":16000-16002", view.CarryListen)
	require.Equal(t, "www.cloudflare.com:443", view.LookSite)
	require.True(t, view.ClientToClient)
	require.True(t, view.NoTailRepair)

	// Reject carry_listen overlapping udp_port.
	badCarry := n
	badCarry.CarryListen = ":443"
	require.ErrorIs(t, badCarry.NormalizeAndValidate(), model.ErrInvalidInput)

	// Reject also combined with via.
	badAlso := n
	badAlso.Via = "first-hop-secret"
	require.ErrorIs(t, badAlso.NormalizeAndValidate(), model.ErrInvalidInput)
}

func TestStateApplyNodeUsageIncrementalRestartAndUserInfoHeader(t *testing.T) {
	t0 := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)
	t1 := t0.Add(30 * time.Minute)
	exp := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)

	st := model.NewState(t0)
	st.Users = []model.User{
		{Name: "alice", Password: "pw1", Enabled: true, TrafficQuotaBytes: 10 << 30, ExpiresAt: exp},
		{Name: "bob", Password: "pw2", Enabled: true},
	}

	// Empty user with no quota/usage/expiry emits no Subscription-Userinfo header.
	require.Empty(t, st.Users[1].SubscriptionUserInfoHeader())
	require.Equal(t, "upload=0; download=0; total=10737418240; expire=1798761600", st.Users[0].SubscriptionUserInfoHeader())

	// First observation across two nodes.
	require.True(t, st.ApplyNodeUsage("node-a", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 1000, BytesToClient: 4000, Since: t0},
		{Name: "unknown-user", BytesFromClient: 9999, BytesToClient: 9999, Since: t0},
	}, t0))
	require.True(t, st.ApplyNodeUsage("node-b", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 500, BytesToClient: 2000, Since: t0},
	}, t0))
	require.Equal(t, uint64(1500), st.Users[0].TrafficUpload)
	require.Equal(t, uint64(6000), st.Users[0].TrafficDownload)

	// Re-observing identical counters produces no state mutation.
	require.False(t, st.ApplyNodeUsage("node-a", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 1000, BytesToClient: 4000, Since: t0},
	}, t0.Add(time.Minute)))

	// Normal monotonic growth adds only the delta.
	require.True(t, st.ApplyNodeUsage("node-a", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 1800, BytesToClient: 5500, Since: t0},
	}, t0.Add(2*time.Minute)))
	require.Equal(t, uint64(2300), st.Users[0].TrafficUpload)
	require.Equal(t, uint64(7500), st.Users[0].TrafficDownload)

	// Node restart where counters drop below previous high-water mark adds full post-restart bytes.
	require.True(t, st.ApplyNodeUsage("node-a", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 300, BytesToClient: 700, Since: t0},
	}, t0.Add(3*time.Minute)))
	require.Equal(t, uint64(2600), st.Users[0].TrafficUpload)
	require.Equal(t, uint64(8200), st.Users[0].TrafficDownload)

	// Node restart where `since` advances AND post-restart counters already exceed previous cursor.
	require.True(t, st.ApplyNodeUsage("node-b", []model.NodeUserUsageSample{
		{Name: "alice", BytesFromClient: 900, BytesToClient: 3000, Since: t1},
	}, t1.Add(time.Minute)))
	require.Equal(t, uint64(3500), st.Users[0].TrafficUpload)
	require.Equal(t, uint64(11200), st.Users[0].TrafficDownload)

	require.Equal(t, "upload=3500; download=11200; total=10737418240; expire=1798761600", st.Users[0].SubscriptionUserInfoHeader())

	// User with usage but no expiry emits expire=0.
	st.Users[1].TrafficUpload = 10
	require.Equal(t, "upload=10; download=0; total=0; expire=0", st.Users[1].SubscriptionUserInfoHeader())
}

func TestNodeNormalizeAndValidateObfsPrefixDefaultsToEmptyAuto(t *testing.T) {
	base := model.Node{
		ID:         "obfs-node",
		Name:       "ObfsNode",
		Enabled:    true,
		PublicHost: "203.0.113.10",
		UDPPort:    443,
		TCPPort:    0,
		TLSMode:    nodeconfig.TLSModeNone,
		Obfs:       true,
	}

	autoNode := base
	require.NoError(t, autoNode.NormalizeAndValidate())
	require.Empty(t, autoNode.ObfsPrefix)

	tlsNode := base
	tlsNode.ObfsPrefix = "TLS"
	require.NoError(t, tlsNode.NormalizeAndValidate())
	require.Equal(t, "tls", tlsNode.ObfsPrefix)

	noneNode := base
	noneNode.ObfsPrefix = "none"
	require.NoError(t, noneNode.NormalizeAndValidate())
	require.Equal(t, "none", noneNode.ObfsPrefix)

	badNode := base
	badNode.ObfsPrefix = "http"
	require.ErrorIs(t, badNode.NormalizeAndValidate(), model.ErrInvalidInput)
}

func TestUserNormalizeAndValidateMeshRelayAndStreamsOnly(t *testing.T) {
	relay := model.User{
		Name:     "to-rome",
		Password: "relay-password",
		To:       "  rome  ",
		Enabled:  true,
	}
	require.NoError(t, relay.NormalizeAndValidate())
	require.Equal(t, "rome", relay.To)
	require.Equal(t, "rome", relay.View().To)

	streamScalar := model.User{
		Name:        "stream-a",
		Password:    "stream-pw-a",
		StreamsOnly: true,
		Enabled:     true,
	}
	require.NoError(t, streamScalar.NormalizeAndValidate())
	require.True(t, streamScalar.StreamsOnly)
	require.True(t, streamScalar.View().StreamsOnly)

	streamViaIPs := model.User{
		Name:     "stream-b",
		Password: "stream-pw-b",
		IPs:      []string{"none"},
		Enabled:  true,
	}
	require.NoError(t, streamViaIPs.NormalizeAndValidate())
	require.True(t, streamViaIPs.StreamsOnly)
	require.Empty(t, streamViaIPs.IPs)

	invalidUsers := []model.User{
		{Name: "bad-to-name", Password: "pw", To: "Rome_01"},
		{Name: "bad-to-ips", Password: "pw", To: "rome", IPs: []string{"10.9.0.2"}},
		{Name: "bad-to-streams", Password: "pw", To: "rome", StreamsOnly: true},
		{Name: "bad-streams-ips", Password: "pw", StreamsOnly: true, IPs: []string{"10.9.0.2"}},
		{Name: "bad-none-mixed", Password: "pw", IPs: []string{"none", "10.9.0.2"}},
	}
	for _, u := range invalidUsers {
		t.Run(u.Name, func(t *testing.T) {
			cand := u
			require.ErrorIs(t, cand.NormalizeAndValidate(), model.ErrInvalidInput)
		})
	}
}
