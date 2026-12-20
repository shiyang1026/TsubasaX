//go:build !with_quic

package registry

import "github.com/sagernet/sing-box/dns"

const quicEnabled = false

func registerQUICDNSTransports(*dns.TransportRegistry) {}
