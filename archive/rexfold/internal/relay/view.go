package relay

import (
	"encoding/json"
	"errors"
	"math"
	"path"
	"slices"
	"strings"

	"github.com/EYH0602/rexfold/internal/config"
)

const (
	terminalCreator = "com.superlogical.terminal"
	shellFlavor     = terminalCreator + ".shell"
)

type Session struct {
	ID    string `json:"session_id"`
	Label string `json:"label"`
}

type View struct {
	Session
	Revision uint64   `json:"revision"`
	Active   string   `json:"active_window_id,omitempty"`
	Windows  []Window `json:"windows"`
}

type Window struct {
	ID     string  `json:"window_id"`
	Label  string  `json:"label"`
	Focus  string  `json:"focused_block_id,omitempty"`
	Layers []Layer `json:"layers"`
}

type Layer struct {
	ID     string    `json:"layer_id"`
	Kind   string    `json:"kind"`
	Bounds []float64 `json:"bounds"`
	Layout *Node     `json:"layout"`
	Blocks []Block   `json:"blocks"`
}

type Node struct {
	Rect    []float64 `json:"rect"`
	BlockID string    `json:"block_id,omitempty"`
	Split   *Split    `json:"split,omitempty"`
}

type Split struct {
	ID        string  `json:"split_id"`
	Direction string  `json:"direction,omitempty"`
	Ratio     float64 `json:"ratio,omitempty"`
	Before    *Node   `json:"before,omitempty"`
	After     *Node   `json:"after,omitempty"`
}

type Block struct {
	ID      string `json:"block_id"`
	Label   string `json:"label"`
	Creator string `json:"creator_name"`
	Flavor  string `json:"flavor"`
	HostID  string `json:"host_id"`
	Owner   string `json:"owner,omitempty"`
}

func (w Window) block(id string) bool {
	for _, l := range w.Layers {
		for _, b := range l.Blocks {
			if b.ID == id {
				return true
			}
		}
	}
	return false
}

func (w Window) anchor(id string) bool {
	var contains func(*Node) bool
	contains = func(n *Node) bool {
		return n != nil && (n.BlockID == id || n.Split != nil && (n.Split.ID == id || contains(n.Split.Before) || contains(n.Split.After)))
	}
	for _, l := range w.Layers {
		if contains(l.Layout) {
			return true
		}
	}
	return false
}

func (w Window) firstBlock() string { return w.Layers[0].Blocks[0].ID }

func (w Window) sortedPaneIDs() []string {
	ids := make([]string, 0, len(w.Layers[0].Blocks))
	for _, layer := range w.Layers {
		for _, b := range layer.Blocks {
			ids = append(ids, b.ID)
		}
	}
	slices.Sort(ids)
	return ids
}

func (w Window) display(hostID, alias, foreground string, epoch *generation) Window {
	if !validRawLabel(w.Label) {
		w.Label = config.CleanLabel(w.Label)
	}
	if w.Label == "" || automaticLabel(w.ID, w.Label) {
		if foreground == "" {
			foreground = "Shell"
		}
		w.Label = config.CleanLabel(alias + " · " + foreground)
	}
	if !epoch.live() {
		w.Label = "[Offline] " + w.Label
	}
	// Source snapshots are immutable after publication.
	layers := make([]Layer, len(w.Layers))
	for i, layer := range w.Layers {
		layer.Blocks = append([]Block(nil), layer.Blocks...)
		for j := range layer.Blocks {
			block := &layer.Blocks[j]
			block.HostID = hostID
			block.Owner = epoch.virtualOwner(block.ID, block.Owner)
		}
		layers[i] = layer
	}
	w.Layers = layers
	return w
}

func automaticLabel(id, label string) bool {
	id = strings.TrimPrefix(id, "window:")
	return len(id) >= 8 && label == "Window "+id[len(id)-8:]
}

func projectedView(payload json.RawMessage, session string) (*View, error) {
	return decodeView(payload, session, false)
}

// MigrationView rejects any window the relay would otherwise omit.
func MigrationView(payload json.RawMessage, session string) (*View, error) {
	return decodeView(payload, session, true)
}

// MigrationSourceView applies the same projection used for live sources.
func MigrationSourceView(payload json.RawMessage, session string) (*View, error) {
	return projectedView(payload, session)
}

func decodeView(payload json.RawMessage, session string, strict bool) (*View, error) {
	var v View
	if err := json.Unmarshal(payload, &v); err != nil {
		return nil, errors.New("invalid upstream session view")
	}
	if v.ID != session {
		return nil, errors.New("upstream view does not identify the requested session")
	}
	if strict && v.Windows == nil {
		return nil, errors.New("migration view must include a windows array")
	}
	windows := v.Windows[:0]
	seen := make(map[string]bool, len(v.Windows))
	for _, w := range v.Windows {
		if seen[w.ID] || !config.UntrustedID(w.ID, "window:") {
			return nil, errors.New("upstream window identity is ambiguous")
		}
		seen[w.ID] = true
		if w.terminal() {
			windows = append(windows, w)
		} else if strict {
			return nil, errors.New("migration view contains an unsupported terminal layout")
		}
	}
	v.Windows = windows
	return &v, nil
}

func (w Window) terminal() bool {
	// Do not expose stacked, floating, or mixed-creator windows: a window
	// operation must never act on a pane outside the projected view.
	if len(w.Layers) != 1 {
		return false
	}
	l := w.Layers[0]
	if l.Kind != "tiled" || !config.UntrustedID(l.ID, "layer:") || !validRect(l.Bounds) || len(l.Blocks) == 0 || len(l.Blocks) > 64 {
		return false
	}
	blocks := make(map[string]bool, len(l.Blocks))
	for i, b := range l.Blocks {
		if b.Creator != terminalCreator || b.Flavor != shellFlavor || !config.UntrustedID(b.ID, "block:") || blocks[b.ID] {
			return false
		}
		l.Blocks[i].Label = config.CleanLabel(b.Label)
		blocks[b.ID] = true
	}
	splits := map[string]bool{}
	var check func(*Node, int) bool
	check = func(n *Node, depth int) bool {
		if n == nil || depth > 32 || !validRect(n.Rect) {
			return false
		}
		if n.BlockID != "" {
			if !blocks[n.BlockID] || n.Split != nil {
				return false
			}
			delete(blocks, n.BlockID)
			return true
		}
		s := n.Split
		if s == nil || !config.UntrustedID(s.ID, "split:") || splits[s.ID] || !direction(s.Direction) || s.Ratio <= 0 || s.Ratio >= 1 {
			return false
		}
		splits[s.ID] = true
		return check(s.Before, depth+1) && check(s.After, depth+1)
	}
	return check(l.Layout, 0) && len(blocks) == 0
}

func validRect(rect []float64) bool {
	if len(rect) != 4 {
		return false
	}
	for _, x := range rect {
		if math.IsNaN(x) || x < 0 || x > 1 {
			return false
		}
	}
	return rect[2] > 0 && rect[3] > 0
}

func direction(s string) bool { return s == "horizontal" || s == "vertical" }

func titleFromProcess(name, cwd string) string {
	name = config.CleanLabel(path.Base(name))
	if name == "." || name == "/" {
		name = ""
	}
	cwd = config.CleanLabel(cwd)
	if cwd != "" && name != "" {
		return name + " · " + cwd
	}
	return name + cwd
}
