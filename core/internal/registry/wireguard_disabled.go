//go:build !with_wireguard

package registry

import "github.com/sagernet/sing-box/adapter/endpoint"

const wireGuardEnabled = false

func registerWireGuardEndpoint(*endpoint.Registry) {}
