package launchagent

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const imagePrefix = "rexfold-"

func (a agent) imageDir() string { return filepath.Join(a.dir, "service-bin") }

// installImage does not rely on how Go or an installer chose the caller's
// executable path. launchd always receives a private, durable executable.
func (a agent) installImage(bin string) (path string, created bool, err error) {
	source, err := os.Open(bin)
	if err != nil {
		return "", false, err
	}
	defer source.Close()
	fi, err := source.Stat()
	if err != nil {
		return "", false, err
	}
	if !fi.Mode().IsRegular() || fi.Mode().Perm()&0111 == 0 {
		return "", false, errors.New("RexFold executable is not an executable regular file")
	}
	digest, err := imageDigest(source)
	if err != nil {
		return "", false, err
	}
	dir := a.imageDir()
	if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return "", false, err
	}
	if err := privateImageDir(dir); err != nil {
		return "", false, err
	}
	path = filepath.Join(dir, imagePrefix+digest)
	if err := verifyImage(path, digest); !errors.Is(err, os.ErrNotExist) {
		return path, false, err // Also handles invoking start from the installed image itself.
	}
	staged, err := os.CreateTemp(dir, ".install-*")
	if err != nil {
		return "", false, err
	}
	defer os.Remove(staged.Name())
	defer staged.Close()
	if _, err := source.Seek(0, io.SeekStart); err != nil {
		return "", false, err
	}
	hash := sha256.New()
	if _, err := io.Copy(io.MultiWriter(staged, hash), source); err != nil {
		return "", false, err
	}
	if hex.EncodeToString(hash.Sum(nil)) != digest {
		return "", false, errors.New("RexFold executable changed during installation")
	}
	if err := staged.Chmod(0700); err != nil {
		return "", false, err
	}
	if err := staged.Sync(); err != nil {
		return "", false, err
	}
	if err := staged.Close(); err != nil {
		return "", false, err
	}
	// A hard link publishes the completed copy atomically and never clobbers
	// an existing entry, even if another process raced the existence check.
	if err := os.Link(staged.Name(), path); err != nil {
		return "", false, err
	}
	return path, true, nil
}

func privateImageDir(dir string) error {
	fi, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !fi.IsDir() || fi.Mode().Perm() != 0700 || fi.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return errors.New("service-bin must be a private RexFold directory")
	}
	return nil
}

func imageDigest(r io.Reader) (string, error) {
	h := sha256.New()
	if _, err := io.Copy(h, r); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func verifyImage(path, digest string) error {
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	unsafe := func() error { return fmt.Errorf("refusing to replace or remove unverified service image %s", path) }
	if !fi.Mode().IsRegular() || fi.Mode().Perm() != 0700 || fi.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return unsafe()
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	opened, err := f.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(fi, opened) {
		return unsafe()
	}
	sum, err := imageDigest(f)
	if err != nil {
		return err
	}
	if sum != digest {
		return unsafe()
	}
	return nil
}

func (a agent) removeImage(path string) error {
	if filepath.Dir(path) != a.imageDir() {
		return nil // A manually installed caller binary is never ours to remove.
	}
	digest, ok := strings.CutPrefix(filepath.Base(path), imagePrefix)
	if !ok || len(digest) != sha256.Size*2 {
		return nil
	}
	if err := privateImageDir(a.imageDir()); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if err := verifyImage(path, digest); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	return os.Remove(path)
}
