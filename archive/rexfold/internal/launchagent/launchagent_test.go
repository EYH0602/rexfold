package launchagent

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestPrivateServiceImage(t *testing.T) {
	a := agent{dir: t.TempDir()}
	input := filepath.Join(t.TempDir(), "explicit fixture name")
	if err := os.WriteFile(input, []byte("#!/bin/sh\nprintf '%s' 'persistent image'"), 0700); err != nil {
		t.Fatal(err)
	}
	path, created, err := a.installImage(input)
	if err != nil || !created || filepath.Dir(path) != a.imageDir() {
		t.Fatalf("install service image = %q, %v, %v", path, created, err)
	}
	if err := os.Remove(input); err != nil {
		t.Fatal(err)
	}
	if output, err := exec.Command(path).Output(); err != nil || string(output) != "persistent image" {
		t.Fatalf("private service image could not run without original: %q, %v", output, err)
	}
	if same, created, err := a.installImage(path); err != nil || created || same != path {
		t.Fatalf("starting from the private image must reuse it: %q, %v, %v", same, created, err)
	}
	other := agent{dir: t.TempDir()}
	otherPath, created, err := other.installImage(path)
	if err != nil || !created || filepath.Dir(otherPath) != other.imageDir() {
		t.Fatalf("isolated config directory reused another config's image: %q, %v, %v", otherPath, created, err)
	}
	const foreign = "someone else's file"
	if err := os.WriteFile(otherPath, []byte(foreign), 0700); err != nil {
		t.Fatal(err)
	}
	if _, _, err := other.installImage(path); err == nil {
		t.Fatal("install replaced an unverified file")
	}
	if err := other.removeImage(otherPath); err == nil {
		t.Fatal("cleanup removed an unverified file")
	}
	if data, err := os.ReadFile(otherPath); err != nil || string(data) != foreign {
		t.Fatalf("unverified file was changed: %q, %v", data, err)
	}
}

func TestGoRunLaunchAgentSurvivesGoWorkCleanup(t *testing.T) {
	if runtime.GOOS != "darwin" || os.Getenv("REXFOLD_TEST_LAUNCHD") != "1" {
		t.Skip("set REXFOLD_TEST_LAUNCHD=1 from a macOS GUI login to run isolated launchd acceptance")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 14*time.Second)
	defer cancel()
	caches, err := exec.CommandContext(ctx, "go", "env", "GOCACHE", "GOMODCACHE").Output()
	if err != nil {
		t.Fatal(err)
	}
	buildCache, moduleCache, ok := strings.Cut(strings.TrimSpace(string(caches)), "\n")
	if !ok {
		t.Fatalf("could not resolve Go cache paths: %q", caches)
	}
	t.Setenv("GOCACHE", buildCache)
	t.Setenv("GOMODCACHE", moduleCache)
	home, goWork := t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("GOTMPDIR", goWork)
	store, err := config.Open(filepath.Join(home, "RexFold & Fixture"), true)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := store.Init("", 0)
	if err != nil {
		t.Fatal(err)
	}
	a, err := scoped(store)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		cleanup, done := context.WithTimeout(context.Background(), 3*time.Second)
		defer done()
		if err := Stop(cleanup, store); err != nil {
			t.Errorf("stop isolated LaunchAgent: %v", err)
		}
	})
	// Run the real CLI through the Go tool. HOME and the LaunchAgent label
	// are unique to this test; no installed agent or Go cache is removed.
	cmd := exec.CommandContext(ctx, "go", "run", "../../cmd/rexfold", "--config-dir", store.Dir, "start")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("go run start: %v\n%s", err, out)
	}
	program, err := a.plistProgram()
	if err != nil || filepath.Dir(program) != a.imageDir() {
		t.Fatalf("LaunchAgent must use a private image, not Go's work or cache path: %q, %v", program, err)
	}
	instance := func() string {
		t.Helper()
		client, err := rex.Dial(ctx, "http://"+cfg.Address())
		if err != nil {
			t.Fatal(err)
		}
		defer client.Close()
		var status relay.Status
		if err := client.Call(ctx, "server.status", nil, &status); err != nil {
			t.Fatal(err)
		}
		return status.InstanceID
	}
	before := instance()
	if _, err := launch(ctx, "bootout", a.target()); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(goWork); err != nil {
		t.Fatal(err)
	}
	if _, err := launch(ctx, "bootstrap", a.domain, a.path); err != nil {
		t.Fatal(err)
	}
	if err := a.ready(ctx, cfg); err != nil {
		t.Fatal(err)
	}
	if after := instance(); after == "" || after == before {
		t.Fatalf("launchd did not start a new process after Go work cleanup: %q -> %q", before, after)
	}
	if err := Stop(ctx, store); err != nil {
		t.Fatal(err)
	}
	for _, file := range []string{a.path, program} {
		if _, err := os.Stat(file); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("stop left a LaunchAgent artifact %s: %v", file, err)
		}
	}
}
