//go:build !with_tsubasa

package main

import (
	"fmt"
	"io"
)

func parseURICommand(_ []string, _ io.Reader, _, stderr io.Writer) int {
	fmt.Fprintln(stderr, "parse-uri: tsubasa outbound plugin is not enabled in this build")
	return 1
}

func parseSubscriptionCommand(_ []string, _ io.Reader, _, stderr io.Writer) int {
	fmt.Fprintln(stderr, "parse-subscription: tsubasa outbound plugin is not enabled in this build")
	return 1
}

func validateNodeCommand(_ []string, _ io.Reader, _, stderr io.Writer) int {
	fmt.Fprintln(stderr, "validate-node: tsubasa outbound plugin is not enabled in this build")
	return 1
}

func formatURICommand(_ []string, _ io.Reader, _, stderr io.Writer) int {
	fmt.Fprintln(stderr, "format-uri: tsubasa outbound plugin is not enabled in this build")
	return 1
}
