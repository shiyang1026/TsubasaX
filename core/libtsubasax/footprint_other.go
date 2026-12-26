//go:build !android

package libtsubasax

import "github.com/sagernet/sing/common/memory"

func processFootprintBytes() uint64 {
	return memory.Total()
}
