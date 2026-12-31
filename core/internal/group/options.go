package group

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing/common/json/badoption"
)

const (
	TypeFallback    = "fallback"
	TypeLoadBalance = "loadbalance"

	StrategyRoundRobin        = "round-robin"
	StrategyConsistentHashing = "consistent-hashing"
)

type Inspector interface {
	adapter.Outbound
	All() []string
	Now(network string) string
	Strategy() string
}

type DelayTestable interface {
	Inspector
	URLTest(ctx context.Context) (map[string]uint16, error)
	PerformUpdateCheck()
}

type FallbackStats interface {
	FallbackCount() uint64
}

type SessionStateProvider interface {
	HasActiveSession() bool
}

type TargetDialError interface {
	error
	IsTargetDialError() bool
}

type targetDialError struct {
	err error
}

func (e *targetDialError) Error() string {
	return e.err.Error()
}

func (e *targetDialError) Unwrap() error {
	return e.err
}

func (e *targetDialError) IsTargetDialError() bool {
	return true
}

func WrapTargetDialError(err error) error {
	if err == nil {
		return nil
	}
	if IsTargetDialError(err) {
		return err
	}
	return &targetDialError{err: err}
}

func IsTargetDialError(err error) bool {
	var targetErr TargetDialError
	return errors.As(err, &targetErr) && targetErr.IsTargetDialError()
}

type Prewarmer interface {
	Prewarm(ctx context.Context) error
}

type Selectable interface {
	SelectOutbound(tag string) bool
}

type SwitchResult struct {
	Group      string `json:"group"`
	Previous   string `json:"previous"`
	Target     string `json:"target"`
	Switched   bool   `json:"switched"`
	Prewarmed  bool   `json:"prewarmed"`
	Forced     bool   `json:"forced"`
	DurationMS int64  `json:"duration_ms"`
	Reason     string `json:"reason,omitempty"`
}

type PrewarmSelectable interface {
	Selectable
	SelectOutboundWithPrewarm(ctx context.Context, tag string, prewarm bool, force bool) (SwitchResult, error)
	RaceStartup(ctx context.Context) (string, error)
}

type FallbackOutboundOptions struct {
	Outbounds                 []string           `json:"outbounds" reference:"outbound"`
	URL                       string             `json:"url,omitempty"`
	Interval                  badoption.Duration `json:"interval,omitempty"`
	IdleTimeout               badoption.Duration `json:"idle_timeout,omitempty"`
	FallbackTimeout           badoption.Duration `json:"fallback_timeout,omitempty"`
	InterruptExistConnections bool               `json:"interrupt_exist_connections,omitempty"`
}

type LoadBalanceOutboundOptions struct {
	Outbounds                 []string           `json:"outbounds" reference:"outbound"`
	URL                       string             `json:"url,omitempty"`
	Interval                  badoption.Duration `json:"interval,omitempty"`
	IdleTimeout               badoption.Duration `json:"idle_timeout,omitempty"`
	Strategy                  string             `json:"strategy,omitempty"`
	InterruptExistConnections bool               `json:"interrupt_exist_connections,omitempty"`
}

func DisplayName(outboundType string) string {
	switch outboundType {
	case TypeFallback:
		return "Fallback"
	case TypeLoadBalance:
		return "LoadBalance"
	case C.TypeBlock:
		return "Reject"
	default:
		return C.ProxyDisplayName(outboundType)
	}
}

func validateGroupTags(tags []string) error {
	if len(tags) == 0 {
		return errors.New("missing outbound tags")
	}
	seen := make(map[string]struct{}, len(tags))
	for _, tag := range tags {
		if strings.TrimSpace(tag) == "" {
			return errors.New("outbound tag must not be empty")
		}
		if _, dup := seen[tag]; dup {
			return fmt.Errorf("duplicate outbound tag: %s", tag)
		}
		seen[tag] = struct{}{}
	}
	return nil
}
