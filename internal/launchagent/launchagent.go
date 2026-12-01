package launchagent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

type agent struct{ dir, label, path, domain string }

func scoped(store config.Store) (agent, error) {
	if runtime.GOOS != "darwin" {
		return agent{}, errors.New("RexFold LaunchAgents require macOS")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return agent{}, err
	}
	if !filepath.IsAbs(home) {
		return agent{}, errors.New("HOME must be absolute")
	}
	sum := sha256.Sum256([]byte(store.Dir))
	label := fmt.Sprintf("io.github.eyh0602.rexfold.%x", sum[:12])
	return agent{dir: store.Dir, label: label, path: filepath.Join(home, "Library", "LaunchAgents", label+".plist"), domain: fmt.Sprintf("gui/%d", os.Getuid())}, nil
}

func Path(store config.Store) (string, error) { a, err := scoped(store); return a.path, err }

func (a agent) target() string { return a.domain + "/" + a.label }

func lock(dir string, fn func() error) error {
	fd, err := syscall.Open(filepath.Join(dir, ".service-lock"), syscall.O_RDWR|syscall.O_CREAT|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)
	if err := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("another service lifecycle operation is in progress: %w", err)
	}
	return fn()
}

func Start(ctx context.Context, store config.Store, cfg config.Config, bin string) error {
	a, err := scoped(store)
	if err != nil {
		return err
	}
	if !filepath.IsAbs(bin) {
		return errors.New("RexFold requires an absolute executable path")
	}
	return lock(store.Dir, func() error {
		previous, err := a.plistProgram()
		if err != nil {
			return err
		}
		proc, err := a.loaded(ctx)
		if err != nil {
			return err
		}
		if proc.active {
			if previous == "" {
				return errors.New("loaded RexFold service has no verified matching plist")
			}
			return a.ready(ctx, cfg)
		}
		l, err := net.Listen("tcp4", cfg.Address())
		if err != nil {
			return fmt.Errorf("fixed RexFold address %s is unavailable: %w", cfg.Address(), err)
		}
		l.Close()
		image, created, err := a.installImage(bin)
		if err != nil {
			return fmt.Errorf("install private RexFold service executable: %w", err)
		}
		if err := a.writePlist(image); err != nil {
			if created {
				return errors.Join(err, a.removeImage(image))
			}
			return err
		}
		_, err = launch(ctx, "bootstrap", a.domain, a.path)
		if err == nil {
			err = a.ready(ctx, cfg)
		}
		if err != nil {
			clean, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			return errors.Join(err, a.stopLocked(clean))
		}
		if previous != image {
			return a.removeImage(previous)
		}
		return nil
	})
}

func Stop(ctx context.Context, store config.Store) error {
	a, err := scoped(store)
	if err != nil {
		return err
	}
	return lock(store.Dir, func() error { return a.stopLocked(ctx) })
}

func (a agent) stopLocked(ctx context.Context) error {
	program, err := a.plistProgram()
	if err != nil {
		return err
	}
	proc, err := a.loaded(ctx)
	if err != nil {
		return err
	}
	if proc.active {
		if program == "" {
			return errors.New("refusing to unload a service without a verified matching plist")
		}
		if _, err := launch(ctx, "bootout", a.target()); err != nil {
			return err
		}
	}
	if program != "" {
		if err := os.Remove(a.path); err != nil {
			return err
		}
		return a.removeImage(program)
	}
	return nil
}

type process struct {
	active bool
	pid    int
}

func (a agent) loaded(ctx context.Context) (process, error) {
	out, err := launch(ctx, "print", a.target())
	if err != nil {
		if strings.Contains(out, "Could not find service") {
			return process{}, nil
		}
		return process{}, err
	}
	// launchd prints the job's actual registered path, not just the target label.
	var path string
	var pid int
	for line := range strings.SplitSeq(out, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), " = ")
		if !ok {
			continue
		}
		switch k {
		case "path":
			path = v
		case "pid":
			pid, _ = strconv.Atoi(v)
		}
	}
	if path != a.path {
		// launchd resolves system aliases such as /var -> /private/var.
		// Only the actual canonical path of this scoped plist also matches.
		canonical, err := filepath.EvalSymlinks(a.path)
		if err != nil || path != canonical {
			return process{}, errors.New("loaded LaunchAgent does not match this configuration's plist path")
		}
	}
	return process{active: true, pid: pid}, nil
}

func (a agent) ready(ctx context.Context, cfg config.Config) error {
	ctx, cancel := context.WithTimeout(ctx, 7*time.Second)
	defer cancel()
	tick := time.NewTicker(150 * time.Millisecond)
	defer tick.Stop()
	endpoint := "http://" + cfg.Address()
	fingerprint := (config.Store{Dir: a.dir}).Fingerprint(cfg)
	for {
		proc, err := a.loaded(ctx)
		if err != nil {
			return err
		}
		if proc.pid > 0 {
			try, done := context.WithTimeout(ctx, 700*time.Millisecond)
			c, err := rex.Dial(try, endpoint)
			if err == nil {
				var status relay.Status
				var sessions relay.Sessions
				if c.Call(try, "server.status", nil, &status) == nil && status.PID == proc.pid && status.HostID == cfg.HostID && status.InstanceID != "" && status.Config["hash"] == fingerprint && c.Call(try, "session.list", nil, &sessions) == nil && len(sessions.Sessions) == len(cfg.Projects) {
					match := true
					for i, p := range cfg.Projects {
						if sessions.Sessions[i].ID != p.ID || sessions.Sessions[i].Label != p.Name {
							match = false
							break
						}
					}
					if match {
						c.Close()
						done()
						return nil
					}
				}
				c.Close()
			}
			done()
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("RexFold did not become ready at its fixed address %s: %w", cfg.Address(), ctx.Err())
		case <-tick.C:
		}
	}
}

func launch(ctx context.Context, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	data, err := exec.CommandContext(ctx, "/bin/launchctl", args...).CombinedOutput()
	if err != nil {
		return string(data), fmt.Errorf("launchctl %s: %w: %s", args[0], err, strings.TrimSpace(string(data)))
	}
	return string(data), nil
}

func (a agent) plistProgram() (string, error) {
	fi, err := os.Lstat(a.path)
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	if !fi.Mode().IsRegular() || fi.Mode().Perm()&0077 != 0 || fi.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || fi.Size() > 64<<10 {
		return "", errors.New("LaunchAgent plist is not a private RexFold-managed file")
	}
	f, err := os.Open(a.path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	label, args, err := plistIdentity(f)
	if err != nil || label != a.label || len(args) != 4 || !filepath.IsAbs(args[0]) || args[1] != "--config-dir" || args[2] != a.dir || args[3] != "serve" {
		return "", errors.New("LaunchAgent plist does not match this RexFold configuration")
	}
	return args[0], nil
}

func plistIdentity(r io.Reader) (label string, args []string, err error) {
	d := xml.NewDecoder(r)
	var key string
	for {
		t, err := d.Token()
		if errors.Is(err, io.EOF) {
			return label, args, nil
		}
		if err != nil {
			return "", nil, err
		}
		item, ok := t.(xml.StartElement)
		if !ok {
			continue
		}
		switch item.Name.Local {
		case "plist", "dict":
		case "key":
			if err := d.DecodeElement(&key, &item); err != nil {
				return "", nil, err
			}
		case "string":
			var value string
			if err := d.DecodeElement(&value, &item); err != nil {
				return "", nil, err
			}
			if key == "Label" {
				label = value
			}
			key = ""
		case "array":
			var items struct {
				Args []string `xml:"string"`
			}
			if err := d.DecodeElement(&items, &item); err != nil {
				return "", nil, err
			}
			if key == "ProgramArguments" {
				args = items.Args
			}
			key = ""
		default:
			if err := d.Skip(); err != nil {
				return "", nil, err
			}
			key = ""
		}
	}
}

func (a agent) writePlist(bin string) error {
	var b bytes.Buffer
	b.WriteString(xml.Header + `<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">` + "\n" + `<plist version="1.0"><dict>` + "\n")
	str := func(v string) {
		b.WriteString("<string>")
		_ = xml.EscapeText(&b, []byte(v))
		b.WriteString("</string>\n")
	}
	b.WriteString("<key>Label</key>\n")
	str(a.label)
	b.WriteString("<key>ProgramArguments</key><array>\n")
	for _, v := range []string{bin, "--config-dir", a.dir, "serve"} {
		str(v)
	}
	b.WriteString("</array>\n<key>RunAtLoad</key><true/>\n<key>KeepAlive</key><true/>\n<key>ProcessType</key><string>Interactive</string>\n")
	b.WriteString("<key>StandardErrorPath</key>\n")
	str(filepath.Join(a.dir, "service.log"))
	b.WriteString("</dict></plist>\n")
	dir := filepath.Dir(a.path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".rexfold-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(b.Bytes())
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err = errors.Join(err, closeErr); err != nil {
		return err
	}
	return os.Rename(f.Name(), a.path)
}
