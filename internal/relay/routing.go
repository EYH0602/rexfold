package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

type route struct {
	tab
	epoch   *generation
	project string
}

func (p *peer) target(a arguments, kind string) (route, *rex.APIError) {
	s := p.service
	s.mu.Lock()
	defer s.mu.Unlock()
	return p.targetLocked(a, kind)
}

func (p *peer) targetLocked(a arguments, kind string) (route, *rex.APIError) {
	if p.ctx.Err() != nil {
		return route{}, cancelled()
	}
	project := p.service.projects[a.SessionID]
	if project == nil {
		return route{}, missing("project not found")
	}
	var t tab
	var ok bool
	switch kind {
	case "block":
		t, ok = project.blocks[a.BlockID]
	case "anchor":
		for _, candidate := range project.windows {
			if !candidate.window.anchor(a.AnchorID) {
				continue
			}
			if ok {
				return route{}, missing("the split anchor is ambiguous")
			}
			t, ok = candidate, true
		}
	default:
		t, ok = project.windows[a.WindowID]
	}
	if !ok || a.WindowID != "" && t.window.ID != a.WindowID || a.BlockID != "" && !t.window.block(a.BlockID) {
		return route{}, missing("explicit tab or pane not found")
	}
	if !t.src.epoch.live() {
		return route{}, offline()
	}
	return route{tab: t, epoch: t.src.epoch, project: a.SessionID}, nil
}

func (p *peer) stillCurrent(t route, blocks ...string) bool {
	if p.ctx.Err() != nil || !t.epoch.live() {
		return false
	}
	s := p.service
	s.mu.Lock()
	defer s.mu.Unlock()
	if t.src.epoch != t.epoch {
		return false
	}
	current, ok := s.projects[t.project].windows[t.window.ID]
	if !ok || current.ref != t.ref {
		return false
	}
	for _, b := range blocks {
		if b != "" && !current.window.block(b) {
			return false
		}
	}
	return true
}

func (p *peer) requestContext(g *generation) (context.Context, context.CancelFunc) {
	return context.WithTimeout(p.lifeFor(g), requestTimeout)
}

func (p *peer) newWindow(a arguments) (any, *rex.APIError) {
	layout, err := validateLayout(a.Layout, true)
	if err != nil {
		return nil, err
	}
	if a.WindowLabel != nil && !validRawLabel(*a.WindowLabel) {
		return nil, bad("invalid window label")
	}
	s := p.service
	s.mu.Lock()
	project := s.projects[a.SessionID]
	if project == nil {
		s.mu.Unlock()
		return nil, missing("project not found")
	}
	var focusOrder uint64
	if a.Focus == nil || *a.Focus {
		focusOrder = project.nextFocusOrder()
	}
	type selected struct {
		source *source
		epoch  *generation
	}
	choices := make([]choice, 0, len(project.cfg.Sources))
	pinned := make(map[string]selected, len(project.cfg.Sources))
	for _, c := range project.cfg.Sources {
		src := s.sources[c.Key()]
		if !src.epoch.live() {
			continue
		}
		choices = append(choices, choice{ID: src.id, Title: c.Alias, Icon: "server"})
		pinned[src.id] = selected{src, src.epoch}
	}
	s.mu.Unlock()
	if len(choices) == 0 {
		return nil, offline()
	}
	id, err := p.ask("session.new_window", "Open Terminal on…", choices, nil)
	if err != nil {
		return nil, err
	}
	chosen := pinned[id]
	s.mu.Lock()
	valid := chosen.source.epoch == chosen.epoch && chosen.epoch.live()
	s.mu.Unlock()
	if !valid {
		return nil, offline()
	}
	args := map[string]any{"session_id": chosen.source.key.SessionID, "layout": layout, "focus": false}
	if a.WindowLabel != nil {
		args["window_label"] = *a.WindowLabel
	}
	return p.forward(chosen.source, chosen.epoch, a.SessionID, "session.new_window", args, true, focusIntent{order: focusOrder})
}

func (p *peer) closeTarget(method string, a arguments) (any, *rex.APIError) {
	s := p.service
	if a.Undoable || a.KeepLast {
		return nil, unsupported("only a confirmed permanent close is supported")
	}
	kind := "window"
	if method == "block.close" {
		kind = "block"
	}
	s.mu.Lock()
	project := s.projects[a.SessionID]
	if project != nil {
		if a.WindowID == "" && a.BlockID == "" {
			a.WindowID = project.view.Active
		}
		if kind == "block" && a.BlockID == "" {
			for _, w := range project.view.Windows {
				if w.ID == a.WindowID {
					a.BlockID = w.Focus
					break
				}
			}
		}
	}
	t, err := p.targetLocked(a, kind)
	var label string
	if err == nil {
		for _, w := range project.view.Windows {
			if w.ID == t.window.ID {
				label = w.Label
				break
			}
		}
	}
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}
	panes := []string{a.BlockID}
	wholeTab := kind == "window"
	if wholeTab {
		panes = t.window.sortedPaneIDs()
	}
	answer, err := p.ask(method, "Close "+config.CleanLabel(label)+"?", []choice{{ID: "cancel", Title: "Keep open"}, {ID: "close", Title: "Close permanently", Icon: "terminal"}}, t.epoch.lifetime)
	if err != nil {
		return nil, err
	}
	if answer != "close" {
		return nil, cancelled()
	}
	return p.closeCaptured(t, panes, wholeTab)
}

func (p *peer) closeCaptured(t route, panes []string, wholeTab bool) (any, *rex.APIError) {
	ctx, cancel := p.requestContext(t.epoch)
	defer cancel()
	defer t.src.scheduleRefresh()
	for i, id := range panes {
		if !p.stillCurrent(t, id) {
			return nil, stoppedClose(i, offline())
		}
		view, err := readSourceView(ctx, t.src, t.epoch)
		if err != nil {
			return nil, stoppedClose(i, offline())
		}
		match := false
		for _, w := range view.Windows {
			if w.ID == t.window.ID {
				match = w.block(id) && (!wholeTab || slices.Equal(w.sortedPaneIDs(), panes[i:]))
				break
			}
		}
		if !match {
			return nil, stoppedClose(i, apiError(409, "close_target_changed", "tab membership changed; confirm the current layout again"))
		}
		if !p.stillCurrent(t, id) || ctx.Err() != nil {
			return nil, stoppedClose(i, offline())
		}
		// Rex preview.23 treats window_id and block_id as mutually exclusive
		// and has no conditional close. Only send an exact captured pane ID:
		// a later insertion can never expand this operation's scope.
		args := map[string]string{"session_id": t.src.key.SessionID, "block_id": id}
		if err := t.epoch.client.Call(ctx, "block.close", args, nil); err != nil {
			return nil, stoppedClose(i, upstreamError(err))
		}
	}
	s := p.service
	fresh, _ := readSourceView(ctx, t.src, t.epoch)
	s.mu.Lock()
	s.publishSourceViewLocked(t.src, t.epoch, fresh)
	rev := s.projects[t.project].view.Revision
	s.mu.Unlock()
	result := map[string]any{"revision": rev}
	if !wholeTab {
		result["block_id"] = panes[0]
	}
	return result, nil
}

func stoppedClose(completed int, reason *rex.APIError) *rex.APIError {
	if completed == 0 {
		return reason
	}
	return apiError(409, "partial_close", "only part of the confirmed tab closed; stopped without retry: "+reason.Message)
}

// A fresh view catches an external move or a mixed pane added while the
// request was waiting. Rex does not offer conditional writes at a revision,
// so the mutation is still pinned to the original generation and exact IDs.
func (p *peer) verifyTarget(t route, anchor string, blocks ...string) *rex.APIError {
	if !p.stillCurrent(t, blocks...) {
		return offline()
	}
	ctx, cancel := p.requestContext(t.epoch)
	defer cancel()
	fresh, err := readSourceView(ctx, t.src, t.epoch)
	if err != nil {
		return offline()
	}
	for _, w := range fresh.Windows {
		if w.ID != t.window.ID {
			continue
		}
		if anchor != "" && !w.anchor(anchor) {
			break
		}
		for _, id := range blocks {
			if id != "" && !w.block(id) {
				return missing("the selected panes are no longer in the same tab")
			}
		}
		if p.stillCurrent(t, blocks...) {
			return nil
		}
		return offline()
	}
	return missing("the selected tab or anchor is no longer present")
}

func (p *peer) editLayout(method string, a arguments) (any, *rex.APIError) {
	kind := "block"
	switch method {
	case "session.set_window_label", "session.new_split":
		kind = "window"
	case "session.resize_pane":
		a.BlockID = a.BeforeBlockID
	}
	if method == "session.new_split" && a.WindowID == "" && a.AnchorID != "" {
		kind = "anchor"
	}
	t, err := p.target(a, kind)
	if err != nil {
		return nil, err
	}
	var focus focusIntent
	if method == "session.new_split" && a.Focus != nil && *a.Focus {
		s := p.service
		s.mu.Lock()
		focus = focusIntent{order: s.projects[a.SessionID].nextFocusOrder(), ref: t.ref}
		s.mu.Unlock()
	}
	args := map[string]any{"session_id": t.src.key.SessionID}
	switch method {
	case "session.set_window_label":
		if a.Label == nil || !validRawLabel(*a.Label) {
			return nil, bad("invalid window label")
		}
		args["window_id"], args["label"] = t.window.ID, *a.Label
	case "session.new_split":
		if a.AnchorID == "" {
			a.AnchorID = t.window.Focus
		}
		if a.AnchorID == "" || !t.window.anchor(a.AnchorID) {
			return nil, bad("an explicit anchor in the same tab is required")
		}
		layout, err := validateLayout(a.Layout, false)
		if err != nil {
			return nil, err
		}
		args["anchor_id"], args["layout"], args["focus"] = a.AnchorID, layout, false
	case "session.move_block":
		if a.AnchorBlockID == a.BlockID || !t.window.block(a.AnchorBlockID) {
			return nil, bad("panes must be distinct and in the same tab")
		}
		args["block_id"], args["anchor_block_id"] = a.BlockID, a.AnchorBlockID
	case "session.swap_blocks":
		if a.OtherBlockID == a.BlockID || !t.window.block(a.OtherBlockID) {
			return nil, bad("panes must be distinct and in the same tab")
		}
		args["block_id"], args["other_block_id"] = a.BlockID, a.OtherBlockID
	case "session.resize_pane":
		if a.AfterBlockID == a.BeforeBlockID || !t.window.block(a.AfterBlockID) || a.Ratio == nil {
			return nil, bad("explicit divider panes in the same tab and a ratio are required")
		}
		args["before_block_id"], args["after_block_id"] = a.BeforeBlockID, a.AfterBlockID
	}
	if method == "session.new_split" || method == "session.move_block" || method == "session.resize_pane" {
		if !direction(a.Direction) {
			return nil, bad("invalid split direction")
		}
		args["direction"] = a.Direction
		if method != "session.resize_pane" {
			if a.Side != "before" && a.Side != "after" {
				return nil, bad("invalid split side")
			}
			args["side"] = a.Side
		}
		if a.Ratio != nil {
			if !ratio(*a.Ratio) {
				return nil, bad("split ratio must be between zero and one")
			}
			args["ratio"] = *a.Ratio
		}
	}
	if err := p.verifyTarget(t, a.AnchorID, a.BlockID, a.AnchorBlockID, a.OtherBlockID, a.BeforeBlockID, a.AfterBlockID); err != nil {
		return nil, err
	}
	return p.forward(t.src, t.epoch, t.project, method, args, true, focus)
}

func (p *peer) forward(src *source, g *generation, project, method string, args any, topology bool, focus ...focusIntent) (json.RawMessage, *rex.APIError) {
	if p.ctx.Err() != nil {
		return nil, cancelled()
	}
	if !g.live() {
		return nil, offline()
	}
	ctx, cancel := p.requestContext(g)
	defer cancel()
	if ctx.Err() != nil {
		return nil, offline()
	}
	out, err := g.client.CallRaw(ctx, method, args)
	if err != nil {
		return nil, upstreamError(err)
	}
	if !topology {
		return out.Payload, nil
	}
	var result map[string]json.RawMessage
	_ = json.Unmarshal(out.Payload, &result)
	s := p.service
	registered := false
	if len(focus) != 0 && focus[0].order != 0 && result != nil {
		s.mu.Lock()
		registered = s.registerFocusLocked(s.projects[project], src, g, focus[0], result)
		s.mu.Unlock()
	}
	fresh, err := readSourceView(ctx, src, g)
	src.scheduleRefresh()

	s.mu.Lock()
	if err == nil {
		s.publishSourceViewLocked(src, g, fresh)
	}
	if registered && s.projects[project].pendingFocus != nil {
		s.reconcileLocked(s.projects[project])
	}
	current := s.projects[project].view.Revision
	s.mu.Unlock()
	if result != nil {
		result["revision"] = encode(current)
		return encode(result), nil
	}
	return out.Payload, nil
}

func validRawLabel(label string) bool {
	return utf8.ValidString(label) && utf8.RuneCountInString(label) <= 128 && !strings.ContainsFunc(label, func(r rune) bool {
		return unicode.IsControl(r) || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp)
	})
}

func ratio(n float64) bool { return n > 0 && n < 1 }

type layout struct {
	Block *layoutBlock `json:"block,omitempty"`
	Split *layoutSplit `json:"split,omitempty"`
}
type layoutBlock struct {
	Flavor  string         `json:"flavor"`
	Label   string         `json:"label,omitempty"`
	Options *layoutOptions `json:"options,omitempty"`
}

// Accept presentation options without letting a layout select a program,
// inject input, or override the source's shell.
type layoutOptions struct {
	Cwd  string `json:"cwd,omitempty"`
	Size *struct {
		Columns      uint32  `json:"columns"`
		Rows         uint32  `json:"rows"`
		CellWidthPX  *uint32 `json:"cell_width_px,omitempty"`
		CellHeightPX *uint32 `json:"cell_height_px,omitempty"`
	} `json:"size,omitempty"`
	Theme *struct {
		Foreground string   `json:"foreground,omitempty"`
		Background string   `json:"background,omitempty"`
		Cursor     string   `json:"cursor,omitempty"`
		Palette    []string `json:"palette,omitempty"`
		Scheme     string   `json:"scheme,omitempty"`
	} `json:"theme,omitempty"`
}
type layoutSplit struct {
	Direction string   `json:"direction"`
	Ratio     *float64 `json:"ratio,omitempty"`
	Before    *layout  `json:"before"`
	After     *layout  `json:"after"`
}

func validateLayout(raw json.RawMessage, defaultShell bool) (*layout, *rex.APIError) {
	var out layout
	if defaultShell && (len(raw) == 0 || bytes.Equal(raw, []byte("null"))) {
		return &layout{Block: &layoutBlock{Flavor: shellFlavor}}, nil
	}
	if len(raw) > 12<<10 {
		return nil, bad("terminal layout is too large")
	}
	if err := strictJSON(raw, &out); err != nil {
		if field, ok := strings.CutPrefix(err.Error(), "json: unknown field "); ok {
			return nil, bad("unsupported " + config.CleanLabel(field) + " in terminal layout")
		}
		return nil, bad("invalid terminal layout")
	}
	nodes := 0
	var validate func(*layout, int) bool
	validate = func(n *layout, depth int) bool {
		nodes++
		if n == nil || nodes > 31 || depth > 8 || (n.Block == nil) == (n.Split == nil) {
			return false
		}
		if b := n.Block; b != nil {
			if b.Flavor != shellFlavor || !validRawLabel(b.Label) {
				return false
			}
			if b.Options == nil || b.Options.Cwd == "" {
				return true
			}
			d := b.Options.Cwd
			return len(d) <= 1024 && strings.HasPrefix(d, "/") && !strings.ContainsFunc(d, unicode.IsControl)
		}
		s := n.Split
		return direction(s.Direction) && (s.Ratio == nil || ratio(*s.Ratio)) && validate(s.Before, depth+1) && validate(s.After, depth+1)
	}
	if !validate(&out, 0) {
		return nil, bad("a terminal-only shell layout is required")
	}
	return &out, nil
}
