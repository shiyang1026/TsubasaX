//go:build with_tsubasa

package libtsubasax

import (
	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func init() {
	if err := engine.RegisterPlugin(tsubasa.Plugin()); err != nil {
		panic(err)
	}
}
