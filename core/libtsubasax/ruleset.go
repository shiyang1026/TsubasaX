package libtsubasax

import (
	"context"
	"encoding/json"
	"runtime/debug"

	"github.com/shiyang1026/TsubasaX/core/ruleset"
)

func ValidateSRS(data []byte) error {
	err := ruleset.ValidateSRS(context.Background(), data)
	debug.FreeOSMemory()
	return err
}

func ValidateAndCompileRuleSet(data []byte, format string) ([]byte, error) {
	compiled, err := ruleset.ValidateAndCompileRuleSet(context.Background(), data, format)
	debug.FreeOSMemory()
	return compiled, err
}

func EnsureBaselineRulesets(dir string) (string, error) {
	mgr, err := ruleset.NewManager(ruleset.Config{
		Dir:     dir,
		Cadence: ruleset.CadenceManual,
	})
	if err != nil {
		return "", err
	}
	records, err := mgr.EnsureBaseline(context.Background())
	if err != nil {
		return "", err
	}
	raw, err := json.Marshal(map[string]any{"rulesets": records})
	if err != nil {
		return "", err
	}
	debug.FreeOSMemory()
	return string(raw), nil
}

func SyncRulesetsJSON(requestJSON string) (string, error) {
	out, err := ruleset.SyncJSON(context.Background(), []byte(requestJSON))
	debug.FreeOSMemory()
	if err != nil {
		return string(out), err
	}
	return string(out), nil
}

func DeleteCustomRuleset(dir, tag string) error {
	return ruleset.DeleteCustomFile(dir, tag)
}
