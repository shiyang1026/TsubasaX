//go:build with_clash_api

package registry

import (
	"github.com/sagernet/sing-box/experimental"
	// Ensure upstream clashapi init runs before overriding with the Oro gateway.
	_ "github.com/sagernet/sing-box/experimental/clashapi"

	"github.com/allrealai/oro-proxy/core/internal/controlapi"
)

const clashAPIEnabled = true

func init() {
	experimental.RegisterClashServerConstructor(controlapi.NewServer)
}
