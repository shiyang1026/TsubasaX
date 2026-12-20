package main

import (
	"fmt"
	"log/slog"
	"os"

	"github.com/allrealai/oro-proxy/core/pkg/logging"
)

func main() {
	if _, err := logging.InitDefault(logging.DefaultConfig("oro-control")); err != nil {
		fmt.Fprintf(os.Stderr, "init logging: %v\n", err)
		os.Exit(1)
	}
	slog.Info("oro-control bootstrap ready", logging.KeyEvent, "bootstrap")
}
