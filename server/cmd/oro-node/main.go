package main

import (
	"fmt"
	"log/slog"
	"os"

	"github.com/allrealai/oro-proxy/core/pkg/logging"
)

func main() {
	if _, err := logging.InitDefault(logging.DefaultConfig("oro-node")); err != nil {
		fmt.Fprintf(os.Stderr, "init logging: %v\n", err)
		os.Exit(1)
	}
	slog.Info("oro-node bootstrap ready", logging.KeyEvent, "bootstrap")
}
