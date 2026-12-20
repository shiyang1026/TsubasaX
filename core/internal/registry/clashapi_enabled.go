//go:build with_clash_api

package registry

//nolint:revive // registers sing-box Clash API server constructor via init
import _ "github.com/sagernet/sing-box/experimental/clashapi"

const clashAPIEnabled = true
