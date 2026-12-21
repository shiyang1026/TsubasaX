//go:build !unix

package system

func syncDir(_ string) error {
	return nil
}
