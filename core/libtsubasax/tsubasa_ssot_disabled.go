//go:build !with_tsubasa

package libtsubasax

import "errors"

var errTsubasaPluginDisabled = errors.New("tsubasa outbound plugin is not enabled in this build")

func ParseTsubasaURIJSON(string) (string, error) {
	return "", errTsubasaPluginDisabled
}

func ParseTsubasaSubscriptionJSON([]byte) (string, error) {
	return "", errTsubasaPluginDisabled
}

func ValidateTsubasaNodeJSON(string) (string, error) {
	return "", errTsubasaPluginDisabled
}

func FormatTsubasaURIJSON(string) (string, error) {
	return "", errTsubasaPluginDisabled
}
