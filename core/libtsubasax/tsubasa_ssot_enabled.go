//go:build with_tsubasa

package libtsubasax

import "github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"

func ParseTsubasaURIJSON(raw string) (string, error) {
	out, err := tsubasa.ParseURIJSON(raw)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func ParseTsubasaSubscriptionJSON(raw []byte) (string, error) {
	out, err := tsubasa.ParseSubscriptionJSON(raw)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func ValidateTsubasaNodeJSON(nodeJSON string) (string, error) {
	out, err := tsubasa.ValidateNodeJSON([]byte(nodeJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func FormatTsubasaURIJSON(nodeJSON string) (string, error) {
	out, err := tsubasa.FormatURIJSON([]byte(nodeJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}
