//go:build with_quic

package registry

import (
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport/quic"
)

const quicEnabled = true

func registerQUICDNSTransports(r *dns.TransportRegistry) {
	quic.RegisterTransport(r)
	quic.RegisterHTTP3Transport(r)
}
