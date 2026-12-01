package relay

import (
	"encoding/json"
	"reflect"
	"slices"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

type project struct {
	cfg                      config.Project
	state                    config.State
	unsaved                  bool
	view                     View
	windows                  map[string]tab
	blocks                   map[string]tab
	focusClock, focusDecided uint64
	pendingFocus             *focusIntent
}

type tab struct {
	src    *source
	ref    config.WindowRef
	window Window
	alias  string
}

type focusIntent struct {
	order uint64
	ref   config.WindowRef
	block string
	src   *source
	epoch *generation
}

func (p *project) nextFocusOrder() uint64 {
	p.focusClock++
	return p.focusClock
}

func (s *Service) registerFocusLocked(p *project, src *source, epoch *generation, intent focusIntent, result map[string]json.RawMessage) bool {
	if intent.order <= p.focusDecided || src.epoch != epoch || !epoch.live() {
		return false
	}
	if intent.ref.Window == "" {
		_ = json.Unmarshal(result["window_id"], &intent.ref.Window)
		intent.ref.Source = src.id
		if !config.UntrustedID(intent.ref.Window, "window:") {
			return false
		}
	} else {
		var ids []string
		if json.Unmarshal(result["block_ids"], &ids) != nil || len(ids) == 0 || !config.UntrustedID(ids[0], "block:") {
			return false
		}
		intent.block = ids[0]
	}
	intent.src, intent.epoch = src, epoch
	p.focusDecided, p.pendingFocus = intent.order, &intent
	return true
}

func (s *Service) reconcileLocked(p *project) {
	tabs := map[config.WindowRef]tab{}
	known := map[string]bool{}
	var discovered []config.WindowRef
	windows, blocks := map[string]int{}, map[string]int{}
	for _, c := range p.cfg.Sources {
		src := s.sources[c.Key()]
		known[src.id] = src.view != nil
		if src.view == nil {
			continue
		}
		for _, w := range src.view.Windows {
			ref := config.WindowRef{Source: src.id, Window: w.ID}
			tabs[ref] = tab{src: src, ref: ref, window: w, alias: c.Alias}
			discovered = append(discovered, ref)
			windows[w.ID]++
			for _, l := range w.Layers {
				for _, b := range l.Blocks {
					blocks[b.ID]++
				}
			}
		}
	}
	state := config.State{Active: p.state.Active}
	appended := make(map[config.WindowRef]bool, len(p.state.Order))
	for _, ref := range p.state.Order {
		ready, configured := known[ref.Source]
		if _, exists := tabs[ref]; !exists && (!configured || ready) {
			continue
		}
		if !appended[ref] {
			state.Order = append(state.Order, ref)
			appended[ref] = true
		}
	}
	for _, ref := range discovered {
		if !appended[ref] {
			state.Order = append(state.Order, ref)
		}
	}
	for _, focus := range p.state.Focus {
		t, visible := tabs[focus.WindowRef]
		if ready, exists := known[focus.Source]; visible && t.window.block(focus.Block) || exists && !ready {
			state.Focus = append(state.Focus, focus)
		}
	}
	if intent := p.pendingFocus; intent != nil {
		switch {
		case intent.src.epoch != intent.epoch || !intent.epoch.live():
			p.pendingFocus = nil
		default:
			t, found := tabs[intent.ref]
			if found && windows[t.window.ID] == 1 && (intent.block == "" || t.window.block(intent.block)) &&
				!slices.ContainsFunc(t.window.Layers[0].Blocks, func(b Block) bool { return blocks[b.ID] != 1 }) {
				p.pendingFocus = nil
				focusState(&state, intent.ref, intent.block)
			}
		}
	}
	localFocus := make(map[config.WindowRef]string, len(state.Focus))
	for _, f := range state.Focus {
		localFocus[f.WindowRef] = f.Block
	}
	out := View{Session: p.view.Session, Revision: p.view.Revision, Windows: make([]Window, 0, len(tabs))}
	windowRoute, blockRoute := make(map[string]tab, len(tabs)), make(map[string]tab, len(blocks))
	for _, ref := range state.Order {
		t, exists := tabs[ref]
		if !exists || windows[t.window.ID] != 1 {
			continue
		}
		distinct := true
		for _, l := range t.window.Layers {
			for _, b := range l.Blocks {
				if blocks[b.ID] != 1 {
					distinct = false
				}
			}
		}
		if !distinct {
			continue
		}
		focus := localFocus[ref]
		if focus == "" {
			focus = t.window.firstBlock()
		}
		t.window.Focus = focus
		title := t.src.titles[focus].String()
		w := t.window.display(s.cfg.HostID, t.alias, title, t.src.epoch)
		out.Windows = append(out.Windows, w)
		windowRoute[w.ID] = t
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				blockRoute[b.ID] = t
			}
		}
	}
	if t, ok := windowRoute[state.Active.Window]; ok && t.ref == state.Active {
		out.Active = state.Active.Window
	} else if len(out.Windows) > 0 {
		out.Active = out.Windows[0].ID
		// While reconnecting, keep the saved choice for a source which has not
		// published an authoritative snapshot yet.
		if ready, exists := known[state.Active.Source]; !exists || ready {
			state.Active = windowRoute[out.Active].ref
		}
	} else if ready, exists := known[state.Active.Source]; !exists || ready {
		state.Active = config.WindowRef{}
	}
	if !reflect.DeepEqual(p.state, state) {
		p.state, p.unsaved = state, true
	}
	if p.unsaved {
		if err := s.store.SaveState(p.cfg.ID, p.state); err != nil {
			s.reportPersistence(p, err)
		} else {
			p.unsaved = false
		}
	}
	p.windows, p.blocks = windowRoute, blockRoute
	if reflect.DeepEqual(p.view, out) {
		return
	}
	out.Revision++
	s.publishOwnerChangesLocked(p.cfg.ID, p.view, out)
	p.view = out
	for peer := range s.peers {
		if peer.subscribed || peer.attached[p.cfg.ID] {
			peer.wake()
		}
	}
}

func (s *Service) local(method string, args arguments) (any, *rex.APIError) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rev, err := s.localLocked(method, args)
	if err != nil {
		return nil, err
	}
	return map[string]uint64{"revision": rev}, nil
}

func (s *Service) localLocked(method string, args arguments) (uint64, *rex.APIError) {
	p := s.projects[args.SessionID]
	if p == nil {
		return 0, missing("project not found")
	}
	var t tab
	var ok bool
	if method == "session.focus_block" {
		t, ok = p.blocks[args.BlockID]
	} else {
		t, ok = p.windows[args.WindowID]
	}
	if !ok || args.WindowID != "" && t.window.ID != args.WindowID {
		return 0, missing("tab or pane not found")
	}
	state := p.state
	switch method {
	case "session.focus_window", "session.focus_block":
		block := ""
		if method == "session.focus_block" {
			block = args.BlockID
		}
		focusState(&state, t.ref, block)
	case "session.move_window":
		if args.BeforeWindowID == args.WindowID {
			return p.view.Revision, nil
		}
		state.Order = slices.DeleteFunc(slices.Clone(state.Order), func(ref config.WindowRef) bool { return ref == t.ref })
		at := len(state.Order)
		if args.BeforeWindowID != "" {
			anchor, ok := p.windows[args.BeforeWindowID]
			if !ok {
				return 0, missing("destination tab not found")
			}
			at = slices.Index(state.Order, anchor.ref)
		}
		state.Order = slices.Insert(state.Order, at, t.ref)
	}
	hadChanges := !reflect.DeepEqual(state, p.state)
	if hadChanges {
		if err := s.store.SaveState(p.cfg.ID, state); err != nil {
			return 0, apiError(500, "state_write_failed", "could not save project tab state")
		}
		p.state, p.unsaved = state, false
	}
	if method != "session.move_window" {
		p.focusDecided, p.pendingFocus = p.nextFocusOrder(), nil
	}
	if hadChanges {
		s.reconcileLocked(p)
	}
	return p.view.Revision, nil
}

func focusState(state *config.State, ref config.WindowRef, block string) {
	state.Active = ref
	if block != "" {
		state.Focus = slices.DeleteFunc(slices.Clone(state.Focus), func(f config.Focus) bool { return f.WindowRef == ref })
		state.Focus = append(state.Focus, config.Focus{WindowRef: ref, Block: block})
	}
}
