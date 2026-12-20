package config

import (
	"os"

	"golang.org/x/sys/unix"
)

func publishDirectory(stage, destination string) error {
	if err := unix.RenameatxNp(unix.AT_FDCWD, stage, unix.AT_FDCWD, destination, unix.RENAME_EXCL); err != nil {
		return &os.LinkError{Op: "publish migration", Old: stage, New: destination, Err: err}
	}
	return nil
}
