//go:build !darwin

package config

import "errors"

func publishDirectory(_, _ string) error {
	return errors.New("publishing an imported RexFold configuration requires macOS")
}
