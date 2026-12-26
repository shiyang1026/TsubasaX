package main

import (
	"context"
	"fmt"
	"io"

	"github.com/shiyang1026/TsubasaX/core/profile"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

const (
	maxCLIProfileInputBytes = 16 << 20
	maxCLIURIInputBytes     = 64 << 10
)

func readBoundedStdin(r io.Reader, limit int64) ([]byte, error) {
	if r == nil {
		return nil, fmt.Errorf("stdin is nil")
	}
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, fmt.Errorf("read stdin: %w", err)
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("stdin input exceeds %d bytes", limit)
	}
	return data, nil
}

func writeJSONStdout(stdout, stderr io.Writer, data []byte) int {
	if _, err := stdout.Write(data); err != nil {
		fmt.Fprintf(stderr, "write stdout: %v\n", err)
		return 1
	}
	if len(data) == 0 || data[len(data)-1] != '\n' {
		_, _ = stdout.Write([]byte{'\n'})
	}
	return 0
}

func buildProfileCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "build-profile takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "build-profile: %v\n", err)
		return 1
	}
	out, err := profile.BuildAppProfileJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "build-profile: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func buildDelayProbeCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "build-delay-probe takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "build-delay-probe: %v\n", err)
		return 1
	}
	out, err := profile.BuildDelayProbeProfileJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "build-delay-probe: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func rulesetSyncCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "ruleset-sync takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "ruleset-sync: %v\n", err)
		return 1
	}
	out, err := ruleset.SyncJSON(context.Background(), raw)
	if err != nil {
		if len(out) > 0 {
			_ = writeJSONStdout(stdout, stderr, out)
		}
		fmt.Fprintf(stderr, "ruleset-sync: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func rulesetStatusCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "ruleset-status takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "ruleset-status: %v\n", err)
		return 1
	}
	out, err := ruleset.StatusJSON(context.Background(), raw)
	if err != nil {
		fmt.Fprintf(stderr, "ruleset-status: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func rulesetDeleteCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "ruleset-delete takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIURIInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "ruleset-delete: %v\n", err)
		return 1
	}
	out, err := ruleset.DeleteCustomJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "ruleset-delete: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func exportBackupCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "export-backup takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "export-backup: %v\n", err)
		return 1
	}
	out, err := profile.ExportConfigBackupJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "export-backup: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}

func validateBackupCommand(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) > 0 {
		fmt.Fprintf(stderr, "validate-backup takes no positional arguments\n")
		return 2
	}
	raw, err := readBoundedStdin(stdin, maxCLIProfileInputBytes)
	if err != nil {
		fmt.Fprintf(stderr, "validate-backup: %v\n", err)
		return 1
	}
	out, err := profile.ValidateConfigBackupJSON(raw)
	if err != nil {
		fmt.Fprintf(stderr, "validate-backup: %v\n", err)
		return 1
	}
	return writeJSONStdout(stdout, stderr, out)
}
