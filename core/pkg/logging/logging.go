package logging

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"time"

	"github.com/lmittmann/tint"
)

type Format string

const (
	FormatAuto   Format = "auto"
	FormatJSON   Format = "json"
	FormatPretty Format = "pretty"
)

type Config struct {
	Writer    io.Writer
	Format    Format
	Level     slog.Level
	AddSource bool
	NoColor   bool
	Component string
}

func DefaultConfig(component string) Config {
	return Config{
		Writer:    os.Stderr,
		Format:    FormatAuto,
		Level:     slog.LevelInfo,
		AddSource: true,
		NoColor:   os.Getenv("NO_COLOR") != "",
		Component: component,
	}
}

func ParseLevel(raw string) (slog.Level, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "debug":
		return slog.LevelDebug, nil
	case "info":
		return slog.LevelInfo, nil
	case "warn", "warning":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	default:
		return 0, fmt.Errorf("invalid log level %q", raw)
	}
}

func ParseFormat(raw string) (Format, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case string(FormatAuto):
		return FormatAuto, nil
	case string(FormatJSON):
		return FormatJSON, nil
	case string(FormatPretty):
		return FormatPretty, nil
	default:
		return "", fmt.Errorf("invalid log format %q", raw)
	}
}

func ResolveFormat(requested Format, isTTY bool) (Format, error) {
	switch requested {
	case FormatJSON:
		return FormatJSON, nil
	case FormatPretty:
		return FormatPretty, nil
	case FormatAuto:
		if isTTY {
			return FormatPretty, nil
		}
		return FormatJSON, nil
	default:
		return "", fmt.Errorf("unsupported log format %q", requested)
	}
}

func New(cfg Config) (*slog.Logger, *slog.LevelVar, error) {
	if cfg.Writer == nil {
		return nil, nil, errors.New("logging writer must not be nil")
	}

	resolved, err := ResolveFormat(cfg.Format, IsTerminal(cfg.Writer))
	if err != nil {
		return nil, nil, err
	}

	levelVar := new(slog.LevelVar)
	levelVar.Set(cfg.Level)

	var handler slog.Handler
	switch resolved {
	case FormatJSON:
		handler = slog.NewJSONHandler(cfg.Writer, &slog.HandlerOptions{
			AddSource:   cfg.AddSource,
			Level:       levelVar,
			ReplaceAttr: redactAttr,
		})
	case FormatPretty:
		handler = tint.NewTextHandler(cfg.Writer, &tint.Options{
			AddSource:   cfg.AddSource,
			Level:       levelVar,
			TimeFormat:  time.DateTime + ".000",
			NoColor:     cfg.NoColor,
			ReplaceAttr: redactAttr,
		})
	}

	logger := slog.New(handler)
	if cfg.Component != "" {
		logger = logger.With(KeyComponent, cfg.Component)
	}
	return logger, levelVar, nil
}

func InitDefault(cfg Config) (*slog.LevelVar, error) {
	logger, levelVar, err := New(cfg)
	if err != nil {
		return nil, err
	}
	slog.SetDefault(logger)
	return levelVar, nil
}
