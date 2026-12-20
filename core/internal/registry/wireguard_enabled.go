//go:build with_wireguard

package registry

import (
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/protocol/wireguard"
)

const wireGuardEnabled = true

func registerWireGuardEndpoint(r *endpoint.Registry) {
	wireguard.RegisterEndpoint(r)
}
