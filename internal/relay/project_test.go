package relay

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestCreateFocusWaitsForExactFreshView(t *testing.T) {
	for _, op := range []string{"window", "split"} {
		for _, supersede := range []bool{false, true} {
			name := op + "/delayed"
			if supersede {
				name = op + "/newer-choice"
			}
			t.Run(name, func(t *testing.T) {
				const original = "window:original"
				const newWindow = "window:new"
				const initialPane = "block:original"
				const newPane = "block:new"
				pid := config.NewID("session:")
				key := config.SourceKey{Address: "unix:///tmp/fixture.sock", SessionID: config.NewID("session:")}
				store, err := config.Open(filepath.Join(t.TempDir(), "config"), true)
				if err != nil {
					t.Fatal(err)
				}
				g := &generation{client: &rex.Client{}, lifetime: context.Background()}
				rect := []float64{0, 0, 1, 1}
				window := func(id, block string) Window {
					return Window{ID: id, Layers: []Layer{{Bounds: rect, Blocks: []Block{{ID: block}}}}}
				}
				initial := window(original, initialPane)
				src := &source{key: key, id: key.ID(), epoch: g, view: &View{Revision: 1, Windows: []Window{initial}}}
				cfg := config.Project{ID: pid, Name: "Test", Sources: []config.Source{{Alias: "Source", Address: key.Address, SessionID: key.SessionID}}}
				p := &project{cfg: cfg, view: View{Session: Session{pid, "Test"}}}
				src.projects = map[*project]bool{p: true}
				s := &Service{store: store, projects: map[string]*project{pid: p}, sources: map[config.SourceKey]*source{key: src}}
				s.reconcileLocked(p)
				intent := focusIntent{order: p.nextFocusOrder()}
				result := map[string]json.RawMessage{"window_id": encode(newWindow)}
				newView := &View{Revision: 2, Windows: []Window{initial, window(newWindow, newPane)}}
				wantActive, wantPane := newWindow, newPane
				if op == "split" {
					intent.ref = config.WindowRef{Source: src.id, Window: original}
					result = map[string]json.RawMessage{"block_ids": encode([]string{newPane})}
					split := window(original, initialPane)
					split.Layers[0].Blocks = append(split.Layers[0].Blocks, Block{ID: newPane})
					newView.Windows = []Window{split}
					wantActive = original
				}
				if !s.registerFocusLocked(p, src, g, intent, result) {
					t.Fatal("created operation did not record focus intent")
				}
				s.reconcileLocked(p) // Immediate refresh still does not show the created target.
				if p.view.Active != original || p.view.Windows[0].Focus != initialPane {
					t.Fatalf("focus moved before the source published the target: %+v", p.view)
				}
				if supersede {
					// Reaffirming the same pane is still a newer explicit choice.
					if _, err := s.local("session.focus_block", arguments{SessionID: pid, BlockID: initialPane}); err != nil {
						t.Fatal(err)
					}
					wantActive, wantPane = original, initialPane
				}
				s.publishSourceViewLocked(src, g, newView)
				for _, w := range p.view.Windows {
					if w.ID == p.view.Active && w.ID == wantActive && w.Focus == wantPane {
						return
					}
				}
				t.Fatalf("after delayed view wanted %s/%s, got %+v", wantActive, wantPane, p.view)
			})
		}
	}
}

func TestAttachAllPreservesPendingLayoutEvent(t *testing.T) {
	old := config.Project{ID: "session:old", Name: "Old"}
	new := config.Project{ID: "session:new", Name: "New"}
	s := &Service{cfg: config.Config{Projects: []config.Project{old, new}}, projects: map[string]*project{
		old.ID: {cfg: old, view: View{Revision: 8}}, new.ID: {cfg: new, view: View{Revision: 5}},
	}}
	p := &peer{service: s, attached: map[string]bool{old.ID: true}, seen: map[string]uint64{old.ID: 7}}
	if _, err := p.dispatch(rex.Message{Method: "session.attach_all", Payload: encode(arguments{EventScope: "all"})}); err != nil {
		t.Fatal(err)
	}
	// Change scope again before the event worker has sent the layout update.
	if _, err := p.dispatch(rex.Message{Method: "session.attach_all", Payload: encode(arguments{EventScope: "session"})}); err != nil {
		t.Fatal(err)
	}
	events := p.viewEvents()
	if len(events) != 1 {
		t.Fatalf("expected exactly one queued layout change, got %+v", events)
	}
	var event sessionEvent
	if json.Unmarshal(events[0].Payload, &event) != nil || event.SessionID != old.ID || event.Event.Type != "session_view_changed" || string(event.Event.Payload) != `{"revision":8}` {
		t.Fatalf("lost the queued change for the previously attached project: %+v", event)
	}
}
