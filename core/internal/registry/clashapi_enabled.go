//go:build with_clash_api

package registry

import (
	"github.com/sagernet/sing-box/experimental"
	// Ensure upstream clashapi init runs before overriding with the TsubasaX gateway.
	_ "github.com/sagernet/sing-box/experimental/clashapi"

	"github.com/shiyang1026/TsubasaX/core/internal/controlapi"
)

const clashAPIEnabled = true

func init() {
	experimental.RegisterClashServerConstructor(controlapi.NewServer)
}
