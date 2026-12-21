//go:build with_tsubasa

package liboro

import (
	"github.com/allrealai/oro-proxy/core/engine"
	"github.com/allrealai/oro-proxy/core/outbound/tsubasa"
)

func init() {
	if err := engine.RegisterPlugin(tsubasa.Plugin()); err != nil {
		panic(err)
	}
}
