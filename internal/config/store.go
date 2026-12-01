package config

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"syscall"
)

// Store is scoped to a private directory, including the configuration lock.
type Store struct{ Dir string }

// Fingerprint binds a validated configuration to its resolved private directory.
func (s Store) Fingerprint(cfg Config) string {
	data, _ := json.Marshal(cfg) // The configuration contains only JSON-native fields.
	hash := sha256.New()
	_, _ = io.WriteString(hash, s.Dir)
	_, _ = hash.Write([]byte{0})
	_, _ = hash.Write(data)
	return fmt.Sprintf("%x", hash.Sum(nil))
}

func Open(dir string, create bool) (Store, error) {
	if !filepath.IsAbs(dir) || filepath.Clean(dir) == "/" {
		return Store{}, errors.New("config directory must be an absolute private directory")
	}
	if create {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return Store{}, err
		}
	}
	fi, err := os.Lstat(filepath.Clean(dir))
	if err != nil {
		return Store{}, err
	}
	if !fi.IsDir() || fi.Mode().Perm()&0077 != 0 || !owned(fi) {
		return Store{}, errors.New("config directory must be owned by this user and have mode 0700")
	}
	resolved, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return Store{}, err
	}
	return Store{resolved}, nil
}

func owned(fi os.FileInfo) bool { return fi.Sys().(*syscall.Stat_t).Uid == uint32(os.Getuid()) }

func (s Store) locked(edit func() error) error {
	fd, err := syscall.Open(filepath.Join(s.Dir, ".lock"), syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)
	for {
		err = syscall.Flock(fd, syscall.LOCK_EX)
		if !errors.Is(err, syscall.EINTR) {
			break
		}
	}
	if err != nil {
		return err
	}
	return edit()
}

// Init never replaces an existing identity. Port zero selects a local ephemeral
// port once, and future service starts must bind that exact port or fail.
func (s Store) Init(hostID string, port int) (cfg Config, err error) {
	err = s.locked(func() error {
		cfg, err = s.Load()
		if err == nil {
			if hostID != "" && hostID != cfg.HostID || port != 0 && port != cfg.Port {
				return errors.New("configuration already has a different identity or port")
			}
			return nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if hostID == "" {
			hostID = NewID("")
		}
		if port == 0 {
			socket, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				return err
			}
			defer socket.Close()
			port = socket.Addr().(*net.TCPAddr).Port
		}
		cfg = Config{Version: Version, HostID: hostID, Port: port, Projects: []Project{}}
		if err := cfg.Validate(); err != nil {
			return err
		}
		return writeJSON(s.Dir, "config.json", cfg)
	})
	return cfg, err
}

func (s Store) Load() (Config, error) {
	var cfg Config
	if err := readJSON(s.Dir, "config.json", &cfg); err != nil {
		return cfg, err
	}
	return cfg, cfg.Validate()
}

func (s Store) Update(edit func(*Config) error) error {
	return s.locked(func() error {
		cfg, err := s.Load()
		if err != nil {
			return err
		}
		if err := edit(&cfg); err != nil {
			return err
		}
		if err := cfg.Validate(); err != nil {
			return err
		}
		return writeJSON(s.Dir, "config.json", cfg)
	})
}

// CreateMigrated publishes the configuration and its state together. The
// destination must not exist; a competing init or import cannot be overwritten.
func CreateMigrated(dir string, cfg Config, state State) error {
	if !filepath.IsAbs(dir) || filepath.Clean(dir) == "/" {
		return errors.New("migration destination must be an absolute path to a new directory")
	}
	if err := cfg.Validate(); err != nil {
		return err
	}
	if len(cfg.Projects) != 1 {
		return errors.New("migration requires exactly one project")
	}
	dir = filepath.Clean(dir)
	parent := filepath.Dir(dir)
	info, err := os.Stat(parent)
	if err != nil {
		return err
	}
	if !info.IsDir() || !owned(info) || info.Mode().Perm()&0022 != 0 {
		return errors.New("migration destination's parent must be owned by this user and not writable by others")
	}
	stage, err := os.MkdirTemp(parent, ".rexfold-import-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	if err := (Store{Dir: stage}).SaveState(cfg.Projects[0].ID, state); err != nil {
		return err
	}
	if err := writeJSON(stage, "migration-windows.json", state.Order); err != nil {
		return err
	}
	if err := writeJSON(stage, "config.json", cfg); err != nil {
		return err
	}
	return publishDirectory(stage, dir)
}

type WindowRef struct {
	Source string `json:"source"`
	Window string `json:"window"`
}

type Focus struct {
	WindowRef
	Block string `json:"block"`
}

// State holds only project-local presentation IDs, never terminal data.
type State struct {
	Order  []WindowRef `json:"order"`
	Active WindowRef   `json:"active"`
	Focus  []Focus     `json:"focus,omitempty"`
}

// LoadMigrationWindows reads import-time assignments, not mutable tab state.
func (s Store) LoadMigrationWindows() ([]WindowRef, error) {
	var windows []WindowRef
	err := readJSON(s.Dir, "migration-windows.json", &windows)
	return windows, err
}

func (s Store) LoadState(project string) (State, error) {
	var state State
	if !validSessionID(project) {
		return state, errors.New("invalid project ID")
	}
	err := readJSON(s.Dir, stateName(project), &state)
	if errors.Is(err, os.ErrNotExist) {
		return state, nil
	}
	return state, err
}

// SaveState is also used to seed migrated local tab order before starting.
func (s Store) SaveState(project string, state State) error {
	if !validSessionID(project) {
		return errors.New("invalid project ID")
	}
	return writeJSON(s.Dir, stateName(project), state)
}

func stateName(project string) string { return "state-" + project[len("session:"):] + ".json" }

// ReadPrivateJSON uses the same permissions and size limits as the config store.
func ReadPrivateJSON(path string, value any) error {
	return readJSON(filepath.Dir(path), filepath.Base(path), value)
}

const maxFileSize = 8 << 20

func readJSON(dir, name string, result any) error {
	path := filepath.Join(dir, name)
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return err
	}
	if !fi.Mode().IsRegular() || fi.Mode().Perm()&0077 != 0 || !owned(fi) || fi.Size() > maxFileSize {
		return fmt.Errorf("%s must be a private regular file of at most %d bytes", name, maxFileSize)
	}
	d := json.NewDecoder(io.LimitReader(f, maxFileSize+1))
	d.DisallowUnknownFields()
	if err := d.Decode(result); err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	if err := d.Decode(new(any)); !errors.Is(err, io.EOF) {
		return fmt.Errorf("%s contains extra data", name)
	}
	return nil
}

func writeJSON(dir, name string, value any) error {
	f, err := os.CreateTemp(dir, ".write-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	d := json.NewEncoder(f)
	d.SetIndent("", "  ")
	err = d.Encode(value)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err = errors.Join(err, closeErr); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), filepath.Join(dir, name)); err != nil {
		return err
	}
	parent, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer parent.Close()
	return parent.Sync()
}
