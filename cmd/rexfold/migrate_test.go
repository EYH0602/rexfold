package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestRealMigrationAndRollback(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("RexFold product admission requires macOS")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 16*time.Second)
	defer cancel()
	a, b := startRealSource(t, ctx, "A"), startRealSource(t, ctx, "B")
	gate := gateRealSource(t, a.address)
	a.cli("api", "call", "session.new_split", jsonString(map[string]any{
		"session_id": a.session, "window_id": a.window, "direction": "vertical", "side": "after", "layout": shellLayout,
	}))
	var originalA, originalB relay.View
	readUpstream(t, a, &originalA)
	readUpstream(t, b, &originalB)
	pane := originalA.Windows[0].Layers[0].Layout.Split.After.BlockID
	processID := func(src realSource, block string) int {
		t.Helper()
		var result struct {
			Foreground struct{ PID int } `json:"foreground"`
		}
		if err := json.Unmarshal(src.cli("api", "call", "block.method", jsonString(map[string]string{
			"session_id": src.session, "block_id": block, "method": "process",
		})), &result); err != nil || result.Foreground.PID <= 0 {
			t.Fatalf("isolated terminal PID: %+v (%v)", result, err)
		}
		return result.Foreground.PID
	}
	pids := [3]int{processID(a, a.block), processID(a, pane), processID(b, b.block)}
	base := t.TempDir()
	oldDir, newDir := filepath.Join(base, "old relay"), filepath.Join(base, "replacement relay")
	cli := func(dir string, args ...string) (string, error) {
		t.Helper()
		var out bytes.Buffer
		err := run(ctx, append([]string{"--config-dir", dir}, args...), strings.NewReader(""), &out, &out)
		return out.String(), err
	}
	mustRun := func(dir string, args ...string) string {
		t.Helper()
		out, err := cli(dir, args...)
		if err != nil {
			t.Fatalf("%s: %v (%s)", args[0], err, out)
		}
		return out
	}
	old, err := config.Open(oldDir, true)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := old.Init("", 0)
	if err != nil {
		t.Fatal(err)
	}
	p := config.Project{ID: config.NewID("session:"), Name: "Example Project", Sources: []config.Source{
		{Alias: "One", Address: gate.address(), SessionID: a.session},
		{Alias: "Two", Address: b.address, SessionID: b.session},
	}}
	if err := old.Update(func(c *config.Config) error { c.Projects = []config.Project{p}; return nil }); err != nil {
		t.Fatal(err)
	}
	refA := config.WindowRef{Source: p.Sources[0].Key().ID(), Window: a.window}
	refB := config.WindowRef{Source: p.Sources[1].Key().ID(), Window: b.window}
	state := config.State{Order: []config.WindowRef{refB, refA}, Active: refA,
		Focus: []config.Focus{{WindowRef: refB, Block: b.block}, {WindowRef: refA, Block: pane}}}
	if err := old.SaveState(p.ID, state); err != nil {
		t.Fatal(err)
	}
	start := func(store config.Store) func() {
		t.Helper()
		life, stop := context.WithCancel(ctx)
		done := make(chan struct{})
		go func() {
			defer close(done)
			if err := relay.Run(life, store); err != nil {
				t.Errorf("disposable relay: %v", err)
			}
		}()
		finish := func() { stop(); <-done }
		t.Cleanup(finish)
		return finish
	}
	endpoint := "http://" + cfg.Address()
	stopOld := start(old)
	until(t, ctx, func() bool {
		_, v, _, err := migrationRelayView(ctx, endpoint, p.ID)
		return err == nil && len(v.Windows) == 2 && v.Windows[1].Focus == pane
	}, "existing relay loaded both sources and local focus")
	var capture migrationCapture
	if err := json.Unmarshal([]byte(mustRun(oldDir, "migrate", "capture", "--address", endpoint, "--session-id", p.ID)), &capture); err != nil {
		t.Fatal(err)
	}
	// Record the old presentation order independently of the capture.
	path := filepath.Join(base, "migration.json")
	manifest := migrationManifest{migrationCapture: capture, Sources: p.Sources, PreviousOrder: []string{b.window, a.window}}
	writeManifest := func(m migrationManifest) {
		t.Helper()
		raw, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		name, message string
		change        func(*migrationManifest)
	}{
		{"stale order", "previous_order disagrees", func(m *migrationManifest) { m.PreviousOrder = []string{a.window, b.window} }},
		{"wrong session", "exact session ID", func(m *migrationManifest) { m.Sources[0].SessionID = config.NewID("session:") }},
		{"changed split", "no matching source layout", func(m *migrationManifest) {
			var snap relay.View
			if err := json.Unmarshal(m.Before, &snap); err != nil {
				t.Fatal(err)
			}
			snap.Windows[1].Layers[0].Layout.Split.Ratio = 0.42
			m.Before = json.RawMessage(jsonString(snap))
		}},
	} {
		bad := manifest
		bad.Sources = append([]config.Source(nil), manifest.Sources...)
		tc.change(&bad)
		writeManifest(bad)
		if _, err := cli(newDir, "migrate", "import", "--manifest", path); err == nil || !strings.Contains(err.Error(), tc.message) {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if _, err := os.Lstat(newDir); !os.IsNotExist(err) {
			t.Fatalf("%s left a destination behind: %v", tc.name, err)
		}
	}
	writeManifest(manifest)
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := cli(newDir, "migrate", "import", "--manifest", path); err == nil || !strings.Contains(err.Error(), "private") {
		t.Fatalf("non-private manifest was accepted: %v", err)
	}
	if err := os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := cli(oldDir, "migrate", "import", "--manifest", path); !os.IsExist(err) {
		t.Fatalf("existing destination was accepted: %v", err)
	}
	beforeStatus, _, _, err := migrationRelayView(ctx, endpoint, p.ID)
	if err != nil {
		t.Fatal(err)
	}
	mustRun(newDir, "migrate", "import", "--manifest", path)
	stillOld, _, _, err := migrationRelayView(ctx, endpoint, p.ID)
	if err != nil || stillOld.InstanceID != beforeStatus.InstanceID {
		t.Fatalf("import changed the running relay: %v", err)
	}
	if _, err := cli(newDir, "migrate", "verify", "--manifest", path); err == nil || !strings.Contains(err.Error(), "selected configuration") {
		t.Fatalf("verify accepted the old listener: %v", err)
	}
	newStore, err := config.Open(newDir, false)
	if err != nil {
		t.Fatal(err)
	}
	imported, err := newStore.LoadState(p.ID)
	if err != nil || !reflect.DeepEqual(imported, state) {
		t.Fatalf("imported order or source assignment: %+v (%v)", imported, err)
	}
	stopOld()
	stopNew := start(newStore)
	until(t, ctx, func() bool {
		_, err := cli(newDir, "migrate", "verify", "--manifest", path)
		return err == nil
	}, "replacement relay preserves identity, layout, order and focus")
	rewritten := state
	rewritten.Order = []config.WindowRef{{Source: refA.Source, Window: refB.Window}, refA}
	if err := newStore.SaveState(p.ID, rewritten); err != nil {
		t.Fatal(err)
	}
	until(t, ctx, func() bool {
		_, err := cli(newDir, "migrate", "verify", "--manifest", path)
		return err == nil
	}, "verification uses original source assignments, not rewritten state")
	if err := newStore.SaveState(p.ID, state); err != nil {
		t.Fatal(err)
	}
	func() {
		client, err := rex.Dial(ctx, endpoint)
		if err != nil {
			t.Fatal(err)
		}
		defer client.Close()
		check := relay.MigrationRoutes{SessionID: p.ID,
			Windows: map[string]string{a.window: refA.Source, b.window: refB.Source},
			Blocks:  map[string]string{a.block: a.window, b.block: b.window, pane: b.window},
		}
		until(t, ctx, func() bool {
			v, _, err := readMigrationView(ctx, client, p.ID, true)
			if err != nil {
				t.Fatal(err)
			}
			check.Revision = v.Revision
			err = client.Call(ctx, "rexfold.migration_routes", check, nil)
			if err != nil && strings.Contains(err.Error(), "revision or route count") {
				return false // A startup title update may advance the view revision.
			}
			if err == nil || !strings.Contains(err.Error(), "does not route to its saved tab and source") {
				t.Fatalf("wrong pane route returned: %v", err)
			}
			return true
		}, "replacement rejects a pane assigned to the wrong window")
	}()
	resumeWrites := gate.holdWrites()
	_, err = cli(newDir, "migrate", "verify", "--manifest", path)
	resumeWrites()
	if err == nil || !strings.Contains(err.Error(), "did not reply through the replacement relay") {
		t.Fatalf("verify accepted a silent source socket: %v", err)
	}
	gate.setBlocked(true)
	until(t, ctx, func() bool {
		_, v, _, err := migrationRelayView(ctx, endpoint, p.ID)
		return err == nil && len(v.Windows) == 2 && strings.HasPrefix(v.Windows[1].Label, "[Offline] ")
	}, "replacement retains the disconnected source's cached tab")
	if _, err := probeMigrationSource(ctx, config.Source{Address: a.address, SessionID: a.session}); err != nil {
		t.Fatalf("independent upstream probe while the replacement is offline: %v", err)
	}
	if _, err := cli(newDir, "migrate", "verify", "--manifest", path); err == nil || !strings.Contains(err.Error(), "source_offline") {
		t.Fatalf("verify accepted a cached tab without live routes: %v", err)
	}
	gate.setBlocked(false)
	until(t, ctx, func() bool {
		_, err := cli(newDir, "migrate", "verify", "--manifest", path)
		return err == nil
	}, "migration verifies again after the replacement reconnects")
	stopNew()
	stopRestored := start(old)
	defer stopRestored()
	_, expected, err := manifest.validate()
	if err != nil {
		t.Fatal(err)
	}
	until(t, ctx, func() bool {
		status, view, _, err := migrationRelayView(ctx, endpoint, p.ID)
		if err != nil || status.HostID != cfg.HostID || view.Active != expected.Active || len(view.Windows) != len(expected.Windows) {
			return false
		}
		for i, w := range view.Windows {
			old := expected.Windows[i]
			if w.ID != old.ID || w.Focus != old.Focus || !sameMigrationLayout(w, old) {
				return false
			}
		}
		return true
	}, "old relay restored at the same address with its untouched order")
	if after := [3]int{processID(a, a.block), processID(a, pane), processID(b, b.block)}; after != pids {
		t.Fatalf("cutover or rollback replaced a source shell: %v -> %v", pids, after)
	}
	var afterA, afterB relay.View
	readUpstream(t, a, &afterA)
	readUpstream(t, b, &afterB)
	for i, pair := range [][2]relay.View{{originalA, afterA}, {originalB, afterB}} {
		if len(pair[1].Windows) != 1 {
			t.Fatalf("source %d tab count changed during cutover or rollback", i+1)
		}
		first, last := pair[0].Windows[0], pair[1].Windows[0]
		if pair[0].Active != pair[1].Active ||
			first.ID != last.ID || first.Focus != last.Focus || !sameMigrationLayout(first, last) {
			t.Fatalf("source %d changed during cutover or rollback", i+1)
		}
	}
}
