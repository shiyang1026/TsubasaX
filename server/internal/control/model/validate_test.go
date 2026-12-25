package model_test

import (
	"testing"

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

	fakeTCPNode := base
	fakeTCPNode.Transport = "faketcp"
	require.NoError(t, fakeTCPNode.NormalizeAndValidate())
}
