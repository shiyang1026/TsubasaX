//go:build with_tsubasa

package main

import (
	"fmt"
	"io"

	"github.com/shiyang1026/TsubasaX/core/outbound/tsubasa"
)

func parseURICommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "parse-uri takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIURIInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "parse-uri: %v\n", err)
		return 1
	}
	out, err := tsubasa.ParseURIJSON(string(raw))
	if err != nil {
		fmt.Fprintf(stderr, "parse-uri: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func parseSubscriptionCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "parse-subscription takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, tsubasa.MaxSubscriptionBody+1)
	if err != nil {
		fmt.Fprintf(stderr, "parse-subscription: %v\n", err)
		return 1
	}
	out, err := tsubasa.ParseSubscriptionJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "parse-subscription: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func validateNodeCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "validate-node takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIURIInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "validate-node: %v\n", err)
		return 1
	}
	out, err := tsubasa.ValidateNodeJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "validate-node: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func formatURICommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "format-uri takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIURIInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "format-uri: %v\n", err)
		return 1
	}
	out, err := tsubasa.FormatURIJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "format-uri: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}
