package libtsubasax

import "github.com/shiyang1026/TsubasaX/core/profile"

func BuildCoreProfileJSON(requestJSON string) (string, error) {
	out, err := profile.BuildAppProfileJSON([]byte(requestJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func BuildDelayProbeProfileJSON(requestJSON string) (string, error) {
	out, err := profile.BuildDelayProbeProfileJSON([]byte(requestJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func ExportConfigBackupJSON(requestJSON string) (string, error) {
	out, err := profile.ExportConfigBackupJSON([]byte(requestJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func ValidateConfigBackupJSON(backupJSON string) (string, error) {
	out, err := profile.ValidateConfigBackupJSON([]byte(backupJSON))
	if err != nil {
		return "", err
	}
	return string(out), nil
}
