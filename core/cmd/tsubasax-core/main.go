package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/shiyang1026/TsubasaX/core/engine"
	"github.com/shiyang1026/TsubasaX/core/ruleset"
	"github.com/shiyang1026/TsubasaX/pkg/logging"
)

func main() {
	os.Exit(runCLIWithStdin(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func runCLI(args []string, stdout, stderr io.Writer) int {
	return runCLIWithStdin(args, os.Stdin, stdout, stderr)
}

func runCLIWithStdin(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		printUsage(stderr)
		return 2
	}

	switch args[0] {
	case "run":
		return runCommand(args[1:], stderr)
	case "check":
		return checkCommand(args[1:], stderr)
	case "version":
		return versionCommand(args[1:], stdout, stderr)
	case "parse-uri":
		return parseURICommand(args[1:], stdin, stdout, stderr)
	case "parse-subscription":
		return parseSubscriptionCommand(args[1:], stdin, stdout, stderr)
	case "validate-node":
		return validateNodeCommand(args[1:], stdin, stdout, stderr)
	case "format-uri":
		return formatURICommand(args[1:], stdin, stdout, stderr)
	case "build-profile":
		return buildProfileCommand(args[1:], stdin, stdout, stderr)
	case "build-delay-probe":
		return buildDelayProbeCommand(args[1:], stdin, stdout, stderr)
	case "ruleset-sync":
		return rulesetSyncCommand(args[1:], stdin, stdout, stderr)
	case "ruleset-status":
		return rulesetStatusCommand(args[1:], stdin, stdout, stderr)
	case "ruleset-delete":
		return rulesetDeleteCommand(args[1:], stdin, stdout, stderr)
	case "export-backup":
		return exportBackupCommand(args[1:], stdin, stdout, stderr)
	case "validate-backup":
		return validateBackupCommand(args[1:], stdin, stdout, stderr)
	case "-h", "--help", "help":
		printUsage(stdout)
		return 0
	default:
		fmt.Fprintf(stderr, "unknown command %q\n", args[0])
		printUsage(stderr)
		return 2
	}
}

func printUsage(w io.Writer) {
	fmt.Fprintln(w, "Usage: tsubasax-core <run|check|version|parse-uri|parse-subscription|validate-node|format-uri|build-profile|build-delay-probe|ruleset-sync|ruleset-status|ruleset-delete|export-backup|validate-backup> [flags]")
}

type commonFlags struct {
	configPath string
	workingDir string
	tempDir    string
	logLevel   string
	logFormat  string
}

func registerCommonFlags(fs *flag.FlagSet, cf *commonFlags) {
	fs.StringVar(&cf.configPath, "c", "", "path to JSON config file")
	fs.StringVar(&cf.configPath, "config", "", "path to JSON config file")
	fs.StringVar(&cf.workingDir, "D", "", "working directory")
	fs.StringVar(&cf.workingDir, "workdir", "", "working directory")
	fs.StringVar(&cf.tempDir, "T", "", "temporary directory")
	fs.StringVar(&cf.tempDir, "tempdir", "", "temporary directory")
	fs.StringVar(&cf.logLevel, "log-level", "info", "log level (debug|info|warn|error)")
	fs.StringVar(&cf.logFormat, "log-format", "auto", "log format (auto|json|pretty)")
}

func initLogger(cf commonFlags, stderr io.Writer) (*slog.Logger, error) {
	level, err := logging.ParseLevel(cf.logLevel)
	if err != nil {
		return nil, err
	}
	format, err := logging.ParseFormat(cf.logFormat)
	if err != nil {
		return nil, err
	}
	cfg := logging.DefaultConfig("tsubasax-core")
	cfg.Writer = stderr
	cfg.Level = level
	cfg.Format = format
	logger, _, err := logging.New(cfg)
	if err != nil {
		return nil, err
	}
	slog.SetDefault(logger)
	return logger, nil
}

func readConfigFile(path string) ([]byte, error) {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return nil, errors.New("config path (-c / -config) is required")
	}
	data, err := os.ReadFile(trimmed)
	if err != nil {
		return nil, fmt.Errorf("read config %q: %w", trimmed, err)
	}
	return data, nil
}

func checkCommand(args []string, stderr io.Writer) int {
	fs := flag.NewFlagSet("check", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 2
	}

	data, err := readConfigFile(cf.configPath)
	if err != nil {
		logger.Error("config load failed", logging.KeyEvent, "config_check_failed", logging.KeyErr, err)
		return 1
	}

	if _, rsErr := initRulesetManager(context.Background(), cf.workingDir, logger); rsErr != nil {
		logger.Warn("baseline ruleset preparation warning", logging.KeyEvent, "ruleset_prepare_warn", logging.KeyErr, rsErr)
	}

	err = engine.CheckConfig(context.Background(), engine.Options{
		ConfigJSON: data,
		WorkingDir: cf.workingDir,
		TempDir:    cf.tempDir,
	})
	if err != nil {
		logger.Error("config validation failed", logging.KeyEvent, "config_check_failed", logging.KeyErr, err)
		return 1
	}

	logger.Info("config validated", logging.KeyEvent, "config_checked", "config_path", cf.configPath)
	return 0
}

func runCommand(args []string, stderr io.Writer) int {
	fs := flag.NewFlagSet("run", flag.ContinueOnError)
	fs.SetOutput(stderr)
	var cf commonFlags
	registerCommonFlags(fs, &cf)
	if err := fs.Parse(args); err != nil {
		return 2
	}

	logger, err := initLogger(cf, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "init logging: %v\n", err)
		return 2
	}

	data, err := readConfigFile(cf.configPath)
	if err != nil {
		logger.Error("config load failed", logging.KeyEvent, "start_failed", logging.KeyErr, err)
		return 1
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	var extraRoutes []engine.ControlRouteProvider
	if rsMgr, rsErr := initRulesetManager(ctx, cf.workingDir, logger); rsErr != nil {
		logger.Warn("ruleset manager disabled", logging.KeyEvent, "ruleset_init_warn", logging.KeyErr, rsErr)
	} else if rsMgr != nil {
		extraRoutes = append(extraRoutes, rsMgr.ControlRoutes)
	}

	instance, err := engine.New(ctx, engine.Options{
		ConfigJSON:         data,
		WorkingDir:         cf.workingDir,
		TempDir:            cf.tempDir,
		AttachLogWriter:    engine.NewSlogPlatformWriter(logger),
		ExtraControlRoutes: extraRoutes,
	})
	if err != nil {
		logger.Error("core initialization failed", logging.KeyEvent, "start_failed", logging.KeyErr, err)
		return 1
	}

	if err := instance.Start(); err != nil {
		logger.Error("core start failed", logging.KeyEvent, "start_failed", logging.KeyErr, err)
		return 1
	}

	logger.Info("tsubasax-core started", logging.KeyEvent, "started", "version", engine.Version)
	<-ctx.Done()

	if err := instance.Close(); err != nil {
		logger.Error("core shutdown failed", logging.KeyEvent, "stop_failed", logging.KeyErr, err)
		return 1
	}
	logger.Info("tsubasax-core stopped", logging.KeyEvent, "stopped")
	return 0
}

func initRulesetManager(ctx context.Context, workingDir string, logger *slog.Logger) (*ruleset.Manager, error) {
	trimmed := strings.TrimSpace(workingDir)
	if trimmed == "" {
		return nil, nil
	}
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     filepath.Join(trimmed, "rulesets"),
		Cadence: ruleset.CadenceManual,
		Logger:  logger,
	})
	if err != nil {
		return nil, err
	}
	if _, err := mgr.EnsureBaseline(ctx); err != nil {
		return nil, err
	}
	return mgr, nil
}

func versionCommand(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	fs.SetOutput(stderr)
	jsonOut := fs.Bool("json", false, "output capabilities as JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}

	if !*jsonOut {
		fmt.Fprintln(stdout, engine.FullVersion())
		return 0
	}

	payload := struct {
		Version      string              `json:"version"`
		FullVersion  string              `json:"full_version"`
		Capabilities engine.Capabilities `json:"capabilities"`
	}{
		Version:      engine.Version,
		FullVersion:  engine.FullVersion(),
		Capabilities: engine.BuildCapabilities(),
	}
	enc := json.NewEncoder(stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(payload); err != nil {
		fmt.Fprintf(stderr, "encode version: %v\n", err)
		return 1
	}
	return 0
}
