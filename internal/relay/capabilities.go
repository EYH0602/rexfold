package relay

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

type Sessions struct {
	Sessions []Session `json:"sessions"`
}

func ListSessions(ctx context.Context, c *rex.Client) ([]Session, error) {
	var out struct {
		Sessions json.RawMessage `json:"sessions"`
	}
	if err := c.Call(ctx, "session.list", nil, &out); err != nil {
		return nil, err
	}
	var sessions []Session
	if len(out.Sessions) == 0 || json.Unmarshal(out.Sessions, &sessions) != nil {
		return nil, errors.New("invalid upstream session list")
	}
	for i := range sessions {
		if !config.UntrustedID(sessions[i].ID, "session:") {
			return nil, errors.New("invalid upstream session ID")
		}
		sessions[i].Label = config.CleanLabel(sessions[i].Label)
	}
	return sessions, nil
}

var terminalMethods = map[string]bool{
	"clear": true, "format": true, "input_mode": true, "modes": true, "process": true,
	"program_status": true, "pwd": true, "reset": true, "resize": true, "set_theme": true,
	"size": true, "title": true, "write": true,
}
var terminalEvents = map[string]bool{
	"bell": true, "child_exited": true, "process_changed": true,
	"progress_report": true, "pwd_changed": true, "size_changed": true, "title_changed": true,
}

var routedMethods = []string{
	"session.list", "session.attach_all", "session.attach", "session.view", "session.describe_block",
	"session.new_window", "session.set_window_label", "session.new_split",
	"session.move_block", "session.swap_blocks", "session.resize_pane", "session.own_block", "session.disown_block",
	"block.close", "block.event", "block.method", "client.key", "data.connect", "block_creator.list",
}

type TerminalAPI struct {
	Methods map[string]json.RawMessage `json:"methods"`
	Events  map[string]json.RawMessage `json:"events"`
}

type Creator struct {
	Name        string      `json:"name"`
	Title       string      `json:"title"`
	Description string      `json:"description"`
	HostID      string      `json:"host_id"`
	Flavors     []Flavor    `json:"flavors"`
	API         TerminalAPI `json:"api"`
}

type Flavor struct {
	Name        string          `json:"name"`
	ID          string          `json:"flavor"`
	Title       string          `json:"title"`
	Description string          `json:"description"`
	Options     json.RawMessage `json:"options_schema"`
}

func starterCreator(host string) Creator {
	// Offline fallback: tell clients the supported flavor and API envelope, but
	// don't guess arg schemas for an upstream we have not yet attached to.
	return Creator{Name: terminalCreator, Title: "Terminal", Description: "A shell on a project source.", HostID: host,
		Flavors: []Flavor{{Name: "shell", ID: shellFlavor, Title: "Shell", Options: json.RawMessage(`{"type":"object","additionalProperties":false}`)}},
		API:     TerminalAPI{Methods: map[string]json.RawMessage{}, Events: map[string]json.RawMessage{}}}
}

func readCreator(ctx context.Context, client *rex.Client) (Creator, error) {
	var out struct {
		Creators []Creator `json:"creators"`
	}
	if err := client.Call(ctx, "block_creator.list", nil, &out); err != nil {
		return Creator{}, err
	}
	for _, c := range out.Creators {
		if c.Name != terminalCreator {
			continue
		}
		var shell []Flavor
		for _, f := range c.Flavors {
			if f.ID == shellFlavor && f.Name == "shell" && len(f.Options) > 0 {
				// The relay only accepts cwd for a newly-created shell, not argv, env,
				// presets, or other behavior sourced from an arbitrary RPC payload.
				var options struct {
					Properties map[string]json.RawMessage `json:"properties"`
				}
				if json.Unmarshal(f.Options, &options) != nil {
					continue
				}
				properties := map[string]json.RawMessage{}
				if cwd := options.Properties["cwd"]; cwd != nil {
					properties["cwd"] = cwd
				}
				f.Options, _ = json.Marshal(map[string]any{"type": "object", "properties": properties, "additionalProperties": false})
				shell = append(shell, f)
			}
		}
		if len(shell) != 1 || c.API.Methods["write"] == nil || c.API.Methods["resize"] == nil || c.API.Methods["process"] == nil {
			break
		}
		c.Flavors = shell
		c.Title, c.Description = "Terminal", "A shell on a project source."
		c.Flavors[0].Title, c.Flavors[0].Description = "Shell", "Open a shell on the selected source."
		c.API = c.API.filtered()
		if encoded, _ := json.Marshal(c); len(encoded) > 48<<10 {
			return Creator{}, errors.New("terminal API catalog is too large")
		}
		return c, nil
	}
	return Creator{}, errors.New("required terminal shell flavor, write, resize, or process method missing")
}

func (a TerminalAPI) filtered() TerminalAPI {
	out := TerminalAPI{Methods: map[string]json.RawMessage{}, Events: map[string]json.RawMessage{}}
	for name, value := range a.Methods {
		if terminalMethods[name] {
			out.Methods[name] = value
		}
	}
	for name, value := range a.Events {
		if terminalEvents[name] {
			out.Events[name] = value
		}
	}
	return out
}

func CheckCapabilities(ctx context.Context, client *rex.Client) error {
	var out struct {
		Methods []struct {
			Name string `json:"name"`
		} `json:"methods"`
	}
	if err := client.Call(ctx, "help.all", nil, &out); err != nil {
		return err
	}
	present := make(map[string]bool, len(out.Methods))
	for _, m := range out.Methods {
		present[m.Name] = true
	}
	var missing []string
	for _, m := range routedMethods {
		if !present[m] {
			missing = append(missing, m)
		}
	}
	if len(missing) != 0 {
		sort.Strings(missing)
		return fmt.Errorf("missing methods: %v", missing)
	}
	_, err := readCreator(ctx, client)
	return err
}
