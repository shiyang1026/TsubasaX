package main

import (
	"fmt"
	"log/slog"
	"os"

	"github.com/allrealai/oro-proxy/core/pkg/logging"
)

func main() {
	if _, err := logging.InitDefault(logging.DefaultConfig("oro-ctl")); err != nil {
		fmt.Fprintf(os.Stderr, "init logging: %v\n", err)
		os.Exit(1)
	}
	slog.Info("oro-ctl bootstrap ready", logging.KeyEvent, "bootstrap")
}
