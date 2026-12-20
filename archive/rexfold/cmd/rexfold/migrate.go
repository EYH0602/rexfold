package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

const migrationVersion = 1

type migrationCapture struct {
	Version int             `json:"version"`
	Address string          `json:"address"`
	HostID  string          `json:"host_id"`
	Before  json.RawMessage `json:"before"`
}

type migrationManifest struct {
	migrationCapture
	Sources       []config.Source `json:"sources"`
	PreviousOrder []string        `json:"previous_order"`
}

func migrate(ctx context.Context, dir string, args []string, out, stderr io.Writer) error {
	const usage = "Usage: rexfold migrate capture --address URL --session-id ID\n       rexfold --config-dir NEW_PATH migrate import --manifest FILE\n       rexfold --config-dir PATH migrate verify --manifest FILE\n"
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		_, err := io.WriteString(out, usage)
		return err
	}
	cmd := args[0]
	f := flags("migrate "+cmd, stderr)
	f.Usage = func() { fmt.Fprint(out, usage) }
	if cmd == "capture" {
		address := f.String("address", "", "existing loopback relay URL")
		id := f.String("session-id", "", "existing project session ID")
		if err := parse(f, args[1:]); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				return nil
			}
			return err
		}
		return captureMigration(ctx, *address, *id, out)
	}
	if cmd != "import" && cmd != "verify" {
		return fmt.Errorf("unknown migration command %q", cmd)
	}
	path := f.String("manifest", "", "private migration JSON file")
	if err := parse(f, args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return err
	}
	if dir == "" || *path == "" {
		return errors.New("migration requires an explicit --config-dir and --manifest")
	}
	var manifest migrationManifest
	if err := config.ReadPrivateJSON(*path, &manifest); err != nil {
		return err
	}
	cfg, before, err := manifest.validate()
	if err != nil {
		return err
	}
	if cmd == "import" {
		state, err := migrationState(ctx, cfg.Projects[0], before)
		if err != nil {
			return err
		}
		if err := config.CreateMigrated(dir, cfg, state); err != nil {
			return err
		}
		fmt.Fprintln(out, "Migration saved. No service was started and no source was changed.")
		return nil
	}
	if err := verifyMigration(ctx, dir, cfg, before); err != nil {
		return err
	}
	fmt.Fprintln(out, "Relay identity, project, tab order, focus, and pane layout match the backup.")
	return nil
}

func migrationPort(address string) (int, error) {
	p, _ := strings.CutPrefix(address, "http://127.0.0.1:")
	port, err := strconv.Atoi(p)
	if err != nil || port < 1 || port > 65535 || address != "http://127.0.0.1:"+strconv.Itoa(port) {
		return 0, errors.New("migration address must be the existing http://127.0.0.1:PORT URL")
	}
	return port, nil
}

func captureMigration(ctx context.Context, addr, id string, out io.Writer) error {
	port, err := migrationPort(addr)
	if err != nil {
		return err
	}
	if !config.UntrustedID(id, "session:") {
		return errors.New("capture requires the old project --session-id")
	}
	status, view, raw, err := migrationRelayView(ctx, addr, id)
	if err != nil {
		return err
	}
	identity := config.Config{Version: config.Version, HostID: status.HostID, Port: port}
	if err := identity.Validate(); err != nil {
		return err
	}
	if err := checkMigrationFocus(view); err != nil {
		return err
	}
	return json.NewEncoder(out).Encode(migrationCapture{Version: migrationVersion, Address: addr, HostID: status.HostID, Before: raw})
}

func migrationRelayView(ctx context.Context, addr, id string) (relay.Status, *relay.View, json.RawMessage, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var status relay.Status
	client, err := rex.Dial(ctx, addr)
	if err != nil {
		return status, nil, nil, err
	}
	defer client.Close()
	if err := client.Call(ctx, "server.status", nil, &status); err != nil {
		return status, nil, nil, err
	}
	view, raw, err := readMigrationView(ctx, client, id, true)
	return status, view, raw, err
}

func readMigrationView(ctx context.Context, client *rex.Client, id string, strict bool) (*relay.View, json.RawMessage, error) {
	sessions, err := relay.ListSessions(ctx, client)
	if err != nil {
		return nil, nil, err
	}
	if !hasSession(sessions, id) {
		return nil, nil, errors.New("session.list does not contain the exact session ID")
	}
	// Rex requires a control-stream attachment before session.view. This is
	// scoped to the connection; it does not acquire a pane or open terminal I/O.
	if err := inspectSession(ctx, client, id); err != nil {
		return nil, nil, err
	}
	reply, err := client.CallRaw(ctx, "session.view", map[string]string{"session_id": id})
	if err != nil {
		return nil, nil, err
	}
	decode := relay.MigrationView
	if !strict {
		decode = relay.MigrationSourceView
	}
	view, err := decode(reply.Payload, id)
	return view, reply.Payload, err
}

func (m migrationManifest) validate() (config.Config, *relay.View, error) {
	if m.Version != migrationVersion {
		return config.Config{}, nil, errors.New("migration manifest version must be 1")
	}
	port, err := migrationPort(m.Address)
	if err != nil {
		return config.Config{}, nil, err
	}
	var session relay.Session
	if err := json.Unmarshal(m.Before, &session); err != nil {
		return config.Config{}, nil, fmt.Errorf("invalid before snapshot: %w", err)
	}
	cfg := config.Config{Version: config.Version, HostID: m.HostID, Port: port,
		Projects: []config.Project{{ID: session.ID, Name: session.Label, Sources: m.Sources}}}
	if err := cfg.Validate(); err != nil {
		return config.Config{}, nil, err
	}
	before, err := relay.MigrationView(m.Before, session.ID)
	if err != nil {
		return config.Config{}, nil, err
	}
	if m.PreviousOrder == nil || len(m.PreviousOrder) != len(before.Windows) {
		return config.Config{}, nil, errors.New("previous_order must list every captured tab")
	}
	for i, w := range before.Windows {
		if m.PreviousOrder[i] != w.ID {
			return config.Config{}, nil, fmt.Errorf("previous_order disagrees with the captured view at tab %d", i+1)
		}
	}
	return cfg, before, checkMigrationFocus(before)
}

func checkMigrationFocus(v *relay.View) error {
	active := v.Active == "" && len(v.Windows) == 0
	for i, w := range v.Windows {
		active = active || w.ID == v.Active
		if !slices.ContainsFunc(w.Layers[0].Blocks, func(b relay.Block) bool { return b.ID == w.Focus }) {
			return fmt.Errorf("captured tab %d is missing a valid focused pane", i+1)
		}
	}
	if !active {
		return errors.New("capture is missing a valid active tab")
	}
	return nil
}

func migrationState(ctx context.Context, p config.Project, before *relay.View) (config.State, error) {
	var state config.State
	type sourceWindow struct {
		source string
		window relay.Window
	}
	found := make(map[string]sourceWindow, len(before.Windows))
	blocks := map[string]bool{}
	for i, src := range p.Sources {
		view, err := probeMigrationSource(ctx, src)
		if err != nil {
			return state, fmt.Errorf("source %d could not be verified: %w", i+1, err)
		}
		sourceID := src.Key().ID()
		for _, w := range view.Windows {
			if _, duplicate := found[w.ID]; duplicate {
				return state, errors.New("source sessions have duplicate tab IDs")
			}
			found[w.ID] = sourceWindow{sourceID, w}
			for _, b := range w.Layers[0].Blocks {
				if blocks[b.ID] {
					return state, errors.New("source sessions have duplicate pane IDs")
				}
				blocks[b.ID] = true
			}
		}
	}
	if len(found) != len(before.Windows) {
		return state, errors.New("number of source tabs differs from the captured view")
	}
	for i, w := range before.Windows {
		owner, ok := found[w.ID]
		if !ok || !sameMigrationLayout(w, owner.window) {
			return state, fmt.Errorf("captured tab %d has no matching source layout", i+1)
		}
		ref := config.WindowRef{Source: owner.source, Window: w.ID}
		state.Order = append(state.Order, ref)
		state.Focus = append(state.Focus, config.Focus{WindowRef: ref, Block: w.Focus})
		if w.ID == before.Active {
			state.Active = ref
		}
	}
	return state, nil
}

func probeMigrationSource(ctx context.Context, src config.Source) (*relay.View, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	client, err := rex.Dial(ctx, src.Address)
	if err != nil {
		return nil, err
	}
	defer client.Close()
	view, _, err := readMigrationView(ctx, client, src.SessionID, false)
	if err != nil {
		return nil, err
	}
	return view, relay.CheckCapabilities(ctx, client)
}

func sameMigrationLayout(a, b relay.Window) bool {
	x, y := a.Layers[0], b.Layers[0]
	return x.ID == y.ID && reflect.DeepEqual(x.Layout, y.Layout) && slices.Equal(x.Bounds, y.Bounds) &&
		slices.EqualFunc(x.Blocks, y.Blocks, func(a, b relay.Block) bool { return a.ID == b.ID })
}

func verifyMigration(ctx context.Context, dir string, cfg config.Config, before *relay.View) error {
	store, err := config.Open(dir, false)
	if err != nil {
		return err
	}
	installed, err := store.Load()
	if err != nil {
		return err
	}
	if !reflect.DeepEqual(installed, cfg) {
		return errors.New("saved configuration does not match the migration manifest")
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	client, err := rex.Dial(ctx, "http://"+cfg.Address())
	if err != nil {
		return err
	}
	defer client.Close()
	var status relay.Status
	if err := client.Call(ctx, "server.status", nil, &status); err != nil {
		return err
	}
	if status.InstanceID == "" || status.PID <= 0 || status.Config["hash"] != store.Fingerprint(installed) {
		return errors.New("running relay was not started with the selected configuration")
	}
	after, _, err := readMigrationView(ctx, client, before.ID, true)
	if err != nil {
		return err
	}
	if status.HostID != cfg.HostID || status.Count != 1 || after.Label != before.Label {
		return errors.New("running relay host or project identity does not match the backup")
	}
	if after.Active != before.Active || len(after.Windows) != len(before.Windows) {
		return errors.New("running relay active tab or tab count does not match the backup")
	}
	windows, err := store.LoadMigrationWindows()
	if err != nil {
		return err
	}
	check := relay.MigrationRoutes{SessionID: before.ID, Revision: after.Revision,
		Windows: make(map[string]string, len(windows)), Blocks: make(map[string]string)}
	for _, tab := range windows {
		check.Windows[tab.Window] = tab.Source
	}
	for i, w := range before.Windows {
		now := after.Windows[i]
		if now.ID != w.ID || now.Focus != w.Focus || !sameMigrationLayout(now, w) {
			return fmt.Errorf("relay tab %d does not match the saved ID, focus, and layout", i+1)
		}
		for _, block := range w.Layers[0].Blocks {
			check.Blocks[block.ID] = w.ID
		}
	}
	return client.Call(ctx, "rexfold.migration_routes", check, nil)
}
