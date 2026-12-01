package relay

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

const (
	fixtureWindow       = "window:fixture"
	fixtureBlock        = "block:fixture"
	fixtureSecondWindow = "window:second"
	fixtureSecondBlock  = "block:second"
	writeWithoutAck     = "RFX_STEP3_LOST_ACK\n"
	fixtureClient       = "client:fixture"
)

func TestClosePromptStopsOnLossOrExpiry(t *testing.T) {
	for _, test := range []struct {
		name     string
		duration time.Duration
	}{
		{"timeout", 100 * time.Millisecond},
		{"downstream loss", time.Minute},
		{"source loss", time.Minute},
		{"lost upstream reply", time.Minute},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := startRelayProtocolFixture(t, []Creator{fixtureCreator()}, test.duration, nil)
			c := f.dial(t)
			f.waitOnline(t, c, true)
			if test.name == "downstream loss" {
				f.call(t, c, "session.own_block", map[string]any{"session_id": f.project, "block_ids": []string{fixtureBlock}}, nil)
			}
			prompt, done := f.requestClose(t, c)
			answer := func(c *rex.Client) error {
				return f.answerClose(c, prompt)
			}
			closeError := func(code string) {
				t.Helper()
				select {
				case err := <-done:
					expectProtocolError(t, err, code)
				case <-f.ctx.Done():
					t.Fatal("close request did not stop")
				}
			}
			switch test.name {
			case "timeout":
				closeError("cancelled")
				waitPromptEnd(t, f.ctx, c, prompt, "timeout")
				expectProtocolError(t, answer(c), "not_found")
			case "downstream loss":
				c.Close()
				select {
				case err := <-done:
					if !errors.Is(err, rex.ErrClosed) {
						t.Fatalf("close did not fail with the downstream transport: %v", err)
					}
				case <-f.ctx.Done():
					t.Fatal("close did not unblock when the downstream disconnected")
				}
				select {
				case <-f.released:
					// Source-side disown runs only after the primary peer's
					// ordered worker (including the pending close) stopped.
				case <-f.ctx.Done():
					t.Fatal("relay did not finish tearing down the disconnected client")
				}
				c = f.dial(t)
				expectProtocolError(t, answer(c), "not_found")
			case "source loss":
				f.blocked.Store(true)
				if err := f.source.Load().Close(); err != nil {
					t.Fatal(err)
				}
				closeError("source_offline")
				waitPromptEnd(t, f.ctx, c, prompt, "failed")
				expectProtocolError(t, answer(c), "not_found")
				f.waitOnline(t, c, false)
				f.blocked.Store(false)
				f.waitOnline(t, c, true)
			case "lost upstream reply":
				f.loseReply.Store(true)
				if err := answer(c); err != nil {
					t.Fatal(err)
				}
				closeError("source_unavailable")
				f.waitOnline(t, c, false)
				f.blocked.Store(false)
				f.waitOnline(t, c, true)
			}
			// Exercise an operation through the current connection before
			// checking the source's observations, not a sleep-based timeout.
			f.call(t, c, "block.method", map[string]string{"session_id": f.project, "block_id": fixtureBlock, "method": "write"}, nil)
			observed := f.observedCloses()
			if test.name == "lost upstream reply" {
				if len(observed) != 1 || observed[0] != "block.close "+fixtureBlock {
					t.Fatalf("expected one dispatch to the confirmed pane and no retry, got %v", observed)
				}
			} else if len(observed) != 0 {
				t.Fatalf("unconfirmed close reached the source: %v", observed)
			}
		})
	}
}

func TestPartialTabCloseStopsAfterLostReply(t *testing.T) {
	const (
		second = "block:partial-second"
		third  = "block:partial-third"
	)
	const (
		allOpen = iota
		firstClosed
		layoutRead
		secondReplyLost
	)
	// The source acknowledges the first close, serves the updated layout,
	// then loses the second reply. Leave the second pane visible so a
	// retry would still reach the source after reconnecting.
	var stage atomic.Int32
	f := startRelayProtocolFixture(t, []Creator{fixtureCreator()}, promptTimeout, func(req rex.Message, reply *rex.Message, raw View) bool {
		switch req.Method {
		case "session.attach", "session.view":
			if req.Method == "session.view" {
				stage.CompareAndSwap(firstClosed, layoutRead)
			}
			raw = partialCloseView(raw, second, third, stage.Load() == allOpen)
			if req.Method == "session.attach" {
				reply.Payload = encode(map[string]any{"client_id": fixtureClient, "view": raw})
			} else {
				reply.Payload = encode(raw)
			}
		case "block.close":
			var args arguments
			if json.Unmarshal(req.Payload, &args) == nil && args.SessionID == raw.ID {
				switch args.BlockID {
				case fixtureBlock:
					stage.CompareAndSwap(allOpen, firstClosed)
				case second:
					return stage.CompareAndSwap(layoutRead, secondReplyLost)
				}
			}
		}
		return false
	})
	c := f.dial(t)
	f.waitOnline(t, c, true)
	if target := f.view(t, c).Windows[0]; target.ID != fixtureWindow || !slices.Equal(target.sortedPaneIDs(), []string{fixtureBlock, second, third}) {
		t.Fatalf("fixture did not publish the three-pane close target: %+v", target)
	}
	prompt, done := f.requestClose(t, c)
	if err := f.answerClose(c, prompt); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		expectProtocolError(t, err, "partial_close")
	case <-f.ctx.Done():
		t.Fatal("tab close did not report its partial result")
	}
	if stage.Load() != secondReplyLost {
		t.Fatal("second close did not follow an acknowledged first close and an updated source view")
	}

	f.waitOnline(t, c, false)
	f.blocked.Store(false)
	f.waitOnline(t, c, true)
	if target := f.view(t, c).Windows[0]; target.ID != fixtureWindow || !slices.Equal(target.sortedPaneIDs(), []string{second, third}) {
		t.Fatalf("expected the acknowledged pane gone and the other two preserved after reconnect: %+v", target)
	}
	// Barrier through the recovered source, targeting the untouched pane.
	f.call(t, c, "block.method", map[string]string{"session_id": f.project, "block_id": third, "method": "title"}, nil)
	want := []string{"block.close " + fixtureBlock, "block.close " + second}
	if got := f.observedCloses(); !slices.Equal(got, want) {
		t.Fatalf("close requests that reached the source: %v; want %v (no retry or continuation)", got, want)
	}
}

func partialCloseView(raw View, second, third string, firstOpen bool) View {
	raw.Windows = slices.Clone(raw.Windows)
	window := &raw.Windows[0]
	window.Layers = slices.Clone(window.Layers)
	layer := &window.Layers[0]
	leaf := func(id string, x, width float64) *Node {
		return &Node{BlockID: id, Rect: []float64{x, 0, width, 1}}
	}
	split := func(id string, x, width float64, before, after *Node) *Node {
		return &Node{Rect: []float64{x, 0, width, 1}, Split: &Split{ID: id, Direction: "horizontal", Ratio: 0.5, Before: before, After: after}}
	}
	base := layer.Blocks[0]
	b, c := base, base
	b.ID, c.ID = second, third
	if firstOpen {
		pair := split("split:pair", 0.5, 0.5, leaf(second, 0.5, 0.25), leaf(third, 0.75, 0.25))
		layer.Layout = split("split:all", 0, 1, leaf(base.ID, 0, 0.5), pair)
		layer.Blocks = []Block{base, b, c}
	} else {
		layer.Layout = split("split:pair", 0, 1, leaf(second, 0, 0.5), leaf(third, 0.5, 0.5))
		layer.Blocks, window.Focus, raw.Revision = []Block{b, c}, second, 2
	}
	return raw
}

func TestTerminalInputIsNotReplayedAfterLostReply(t *testing.T) {
	f := startRelayProtocolFixture(t, []Creator{fixtureCreator()}, promptTimeout, nil)
	c := f.dial(t)
	f.waitOnline(t, c, true)
	send := func(data string) error {
		return c.Call(f.ctx, "block.method", map[string]any{
			"session_id": f.project, "block_id": fixtureBlock, "method": "write", "args": map[string]string{"data": data},
		}, nil)
	}
	f.loseReply.Store(true)
	expectProtocolError(t, send(writeWithoutAck), "source_unavailable")
	f.waitOnline(t, c, false)
	f.blocked.Store(false)
	f.waitOnline(t, c, true)
	const nextWrite = "RFX_STEP3_AFTER_RECOVERY\n"
	if err := send(nextWrite); err != nil {
		t.Fatalf("the recovered source could not accept another write: %v", err)
	}
	var writes []fixtureWrite
	for len(f.writes) != 0 {
		writes = append(writes, <-f.writes)
	}
	want := []fixtureWrite{{f.session, fixtureBlock, writeWithoutAck}, {f.session, fixtureBlock, nextWrite}}
	if !slices.Equal(writes, want) {
		t.Fatalf("writes that reached the source: %+v; want one dispatch each: %+v", writes, want)
	}
}

func TestUnconfirmedSourceAbsenceKeepsCachedLayout(t *testing.T) {
	const updatedLabel = "Renamed while disconnected"
	const (
		inconclusive = iota + 1
		recovered
	)
	var phase atomic.Int32
	requests := make(chan string, 8)
	f := startRelayProtocolFixture(t, []Creator{fixtureCreator()}, promptTimeout, func(req rex.Message, reply *rex.Message, raw View) bool {
		switch phase.Load() {
		case inconclusive:
			switch req.Method {
			case "session.view":
				reply.Payload, reply.Error = nil, apiError(404, "session_not_found", "fixture view cannot find the session")
			case "session.attach_all":
				reply.Payload = encode(Sessions{Sessions: []Session{}})
			case "session.list":
				reply.Error = apiError(503, "list_unavailable", "fixture cannot confirm session membership")
			default:
				return false
			}
			select {
			case requests <- req.Method:
			default:
			}
		case recovered:
			if req.Method != "session.attach" && req.Method != "session.view" {
				return false
			}
			raw.Windows = slices.Clone(raw.Windows)
			raw.Windows[0].Label = updatedLabel
			switch req.Method {
			case "session.attach":
				reply.Payload = encode(map[string]any{"client_id": fixtureClient, "view": raw})
			case "session.view":
				reply.Payload = encode(raw)
			}
		}
		return false
	})
	c := f.dial(t)
	f.waitOnline(t, c, true)
	f.call(t, c, "session.move_window", map[string]string{
		"session_id": f.project, "window_id": fixtureSecondWindow, "before_window_id": fixtureWindow,
	}, nil)
	f.call(t, c, "session.focus_window", map[string]string{"session_id": f.project, "window_id": fixtureSecondWindow}, nil)
	baseline := f.view(t, c)
	if len(baseline.Windows) != 2 || baseline.Windows[0].ID != fixtureSecondWindow || baseline.Active != fixtureSecondWindow {
		t.Fatalf("fixture did not establish independent project order and focus: %+v", baseline)
	}

	phase.Store(inconclusive)
	conn := f.source.Load()
	if err := conn.Write(f.ctx, rex.Message{Type: "event", Seq: 1, Payload: encode(sessionNotification(f.session, "session_view_changed", encode(map[string]int{"revision": 2})))}); err != nil {
		t.Fatal(err)
	}
	// Observe the failed confirmation after the live refresh and again
	// after discovery on a fresh connection. EOF means the relay handled
	// each rejection before we inspect its offline projection.
	f.waitSourceDisconnect(t)
	f.waitSourceDisconnect(t)
	for _, want := range []string{"session.view", "session.list", "session.attach_all", "session.list"} {
		select {
		case got := <-requests:
			if got != want {
				t.Fatalf("source saw %q, want %q before cache inspection", got, want)
			}
		default:
			t.Fatalf("source did not see %q before cache inspection", want)
		}
	}
	wantOffline := slices.Clone(baseline.Windows)
	for i := range wantOffline {
		wantOffline[i].Label = "[Offline] " + wantOffline[i].Label
	}
	if offline := f.view(t, c); offline.Active != baseline.Active || !reflect.DeepEqual(offline.Windows, wantOffline) {
		t.Fatalf("unconfirmed absence changed cached order, focus, or layout: %+v", offline)
	}

	phase.Store(recovered)
	f.waitOnline(t, c, true)
	wantRecovered := slices.Clone(baseline.Windows)
	wantRecovered[1].Label = updatedLabel
	if after := f.view(t, c); after.Active != baseline.Active || !reflect.DeepEqual(after.Windows, wantRecovered) {
		t.Fatalf("authoritative reconnect did not recover the existing project layout and order: %+v", after)
	}
}

func TestTerminalCatalogFitsNativeControlFrame(t *testing.T) {
	const nativeLimit = 65536
	substantial := encode(map[string]string{"type": "string", "description": strings.Repeat("application-defined option ", 1100)})
	supported := fixtureCreator()
	supported.API.Events["bell"] = json.RawMessage(`{"type":"object"}`)
	supported.API.Events["upload_progress"] = substantial
	supported.API.Methods["upload_begin"] = substantial
	cwd := json.RawMessage(`{"type":"string"}`)
	object := json.RawMessage(`{"type":"object"}`)
	properties := map[string]json.RawMessage{"cwd": cwd, "size": object, "theme": object, "command": substantial}
	supported.Flavors[0].Options = encode(map[string]any{"properties": properties})
	supported.Flavors = append(supported.Flavors, Flavor{Name: "alternate", ID: terminalCreator + ".alternate", Options: substantial})
	catalog := []Creator{supported}
	for i, name := range []string{"browser", "editor", "remote"} {
		catalog = append(catalog, Creator{Name: "fixture." + name, Flavors: []Flavor{{ID: fmt.Sprintf("fixture.%d", i), Options: substantial}},
			API: TerminalAPI{Methods: map[string]json.RawMessage{"run": substantial}}})
	}
	if size := len(encode(catalog)); size <= nativeLimit || size > rex.MaxControlBytes/2 {
		t.Fatalf("fixture must exceed the native limit but fit in an upstream control message: %d bytes", size)
	}
	f := startRelayProtocolFixture(t, catalog, promptTimeout, nil)
	c := f.dial(t)
	f.waitOnline(t, c, true)
	reply, err := c.CallRaw(f.ctx, "block_creator.list", nil)
	if err != nil {
		t.Fatal(err)
	}
	if size := len(encode(reply)); size >= nativeLimit {
		t.Fatalf("serialized catalog reply is %d bytes; native limit is %d", size, nativeLimit)
	}
	var out struct {
		Creators []Creator `json:"creators"`
	}
	if err := json.Unmarshal(reply.Payload, &out); err != nil || len(out.Creators) != 1 {
		t.Fatalf("expected one projected terminal creator: %v", err)
	}
	local := out.Creators[0]
	if local.Name != terminalCreator || local.HostID != f.host || len(local.Flavors) != 1 || local.Flavors[0].ID != shellFlavor {
		t.Fatalf("expected only the local terminal shell flavor, got %s (%s), %d flavors", local.Name, local.HostID, len(local.Flavors))
	}
	if len(local.API.Methods) != 3 || local.API.Methods["write"] == nil || local.API.Methods["resize"] == nil ||
		local.API.Methods["process"] == nil || len(local.API.Events) != 1 || local.API.Events["bell"] == nil {
		t.Fatal("expected the upstream's supported terminal methods and events only")
	}
	var options struct {
		Properties           map[string]json.RawMessage `json:"properties"`
		AdditionalProperties *bool                      `json:"additionalProperties"`
	}
	if err := json.Unmarshal(local.Flavors[0].Options, &options); err != nil || len(options.Properties) != 3 ||
		string(options.Properties["cwd"]) != string(cwd) ||
		string(options.Properties["size"]) != string(object) || string(options.Properties["theme"]) != string(object) ||
		options.AdditionalProperties == nil || *options.AdditionalProperties {
		t.Fatalf("expected cwd and presentation options only: %s (%v)", local.Flavors[0].Options, err)
	}
}

func TestTerminalCatalogRejectsOversizedAllowedSchema(t *testing.T) {
	creator := fixtureCreator()
	// Resize is allowed by the filter. This schema alone exceeds the relay
	// guard, but the full reply still fits under the native WS frame limit.
	creator.API.Methods["resize"] = encode(map[string]string{"type": "object", "description": strings.Repeat("x", 52<<10)})
	var requested, enableNormal atomic.Bool
	f := startRelayProtocolFixture(t, []Creator{creator}, promptTimeout, func(req rex.Message, reply *rex.Message, _ View) bool {
		if req.Method != "block_creator.list" {
			return false
		}
		requested.Store(true)
		if enableNormal.Load() {
			reply.Payload = encode(map[string]any{"creators": []Creator{fixtureCreator()}})
		}
		return false
	})
	c := f.dial(t)
	f.waitSourceDisconnect(t)
	if !requested.Load() {
		t.Fatal("the source disconnected before the relay requested the oversized catalog")
	}
	var out struct {
		Creators []Creator `json:"creators"`
	}
	f.call(t, c, "block_creator.list", nil, &out)
	if projected := f.view(t, c); len(projected.Windows) != 0 || len(out.Creators) != 1 || len(out.Creators[0].API.Methods) != 0 {
		t.Fatal("the relay published a source or method after rejecting its oversized allowed schema")
	}
	enableNormal.Store(true)
	f.waitOnline(t, c, true)
	f.call(t, c, "block_creator.list", nil, &out)
	if len(out.Creators) != 1 || out.Creators[0].API.Methods["resize"] == nil {
		t.Fatal("the relay did not publish the allowed resize method with a bounded schema")
	}
}

type fixtureWrite struct {
	session, block, data string
}

type relayProtocolFixture struct {
	ctx                              context.Context
	endpoint, project, host, session string
	source                           atomic.Pointer[rex.Control]
	blocked, loseReply               atomic.Bool
	closed                           chan string
	released, disconnected           chan struct{}
	writes                           chan fixtureWrite
}

func fixtureCreator() Creator {
	creator := starterCreator("fixture")
	for _, method := range []string{"write", "resize", "process"} {
		creator.API.Methods[method] = json.RawMessage(`{"type":"object"}`)
	}
	return creator
}

// A script can override a response or return true to disconnect without replying.
func startRelayProtocolFixture(t *testing.T, catalog []Creator, duration time.Duration, script func(rex.Message, *rex.Message, View) bool) *relayProtocolFixture {
	t.Helper()
	if runtime.GOOS != "darwin" {
		t.Skip("product peer admission requires macOS")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	t.Cleanup(cancel)
	f := &relayProtocolFixture{
		ctx: ctx, project: config.NewID("session:"), session: config.NewID("session:"),
		closed: make(chan string, 16), released: make(chan struct{}, 1), disconnected: make(chan struct{}, 4), writes: make(chan fixtureWrite, 16),
	}
	window := func(id, block, layer, label string) Window {
		return Window{ID: id, Label: label, Focus: block, Layers: []Layer{{
			ID: layer, Kind: "tiled", Bounds: []float64{0, 0, 1, 1}, Layout: &Node{Rect: []float64{0, 0, 1, 1}, BlockID: block},
			Blocks: []Block{{ID: block, Creator: terminalCreator, Flavor: shellFlavor, Owner: fixtureClient}},
		}}}
	}
	view := View{Session: Session{f.session, "Fixture"}, Revision: 1, Active: fixtureWindow, Windows: []Window{
		window(fixtureWindow, fixtureBlock, "layer:fixture", "Fixture window"),
		window(fixtureSecondWindow, fixtureSecondBlock, "layer:second", "Second fixture window"),
	}}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if f.blocked.Load() {
			http.Error(w, "isolated source unavailable", http.StatusServiceUnavailable)
			return
		}
		c, _, err := rex.AcceptControl(r.Context(), w, r, fixtureClient, nil)
		if err != nil {
			return
		}
		f.source.Store(c)
		defer func() {
			c.Close()
			select {
			case f.disconnected <- struct{}{}:
			default:
			}
		}()
		for {
			req, err := c.Read(ctx)
			if err != nil {
				return
			}
			reply := rex.Message{Type: "response", ID: req.ID}
			switch req.Method {
			case "session.attach_all":
				reply.Payload = encode(Sessions{Sessions: []Session{view.Session}})
			case "session.attach":
				reply.Payload = encode(map[string]any{"client_id": fixtureClient, "view": view})
			case "session.view":
				reply.Payload = encode(view)
			case "block_creator.list":
				reply.Payload = encode(map[string]any{"creators": catalog})
			case "block.method":
				var args arguments
				var input struct {
					Data string `json:"data"`
				}
				if json.Unmarshal(req.Payload, &args) == nil && args.Method == "write" && json.Unmarshal(args.Args, &input) == nil {
					select {
					case f.writes <- fixtureWrite{args.SessionID, args.BlockID, input.Data}:
					case <-ctx.Done():
						return
					}
					if input.Data == writeWithoutAck && f.loseReply.Swap(false) {
						f.blocked.Store(true)
						return // The input reached the source, but no reply did.
					}
				}
				reply.Payload = json.RawMessage(`{}`)
			case "session.own_block":
				reply.Payload = encode(ownership{Blocks: []owner{{ID: fixtureBlock, Client: fixtureClient}}})
			case "session.disown_block":
				reply.Payload = encode(ownership{Blocks: []owner{{ID: fixtureBlock}}})
				select {
				case f.released <- struct{}{}:
				default:
				}
			case "session.close_window", "block.close":
				var args arguments
				_ = json.Unmarshal(req.Payload, &args)
				select {
				case f.closed <- req.Method + " " + args.BlockID:
				case <-ctx.Done():
					return
				}
				if f.loseReply.Swap(false) {
					f.blocked.Store(true)
					return // The request crossed the wire, but no reply did.
				}
				reply.Payload = json.RawMessage(`{"revision":2}`)
			default:
				reply.Error = missing("fixture method not found")
			}
			if script != nil && script(req, &reply, view) {
				f.blocked.Store(true)
				return
			}
			if c.Write(ctx, reply) != nil {
				return
			}
		}
	}))
	t.Cleanup(upstream.Close)
	store, err := config.Open(filepath.Join(t.TempDir(), "config"), true)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := store.Init("", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Update(func(c *config.Config) error {
		c.Projects = []config.Project{{ID: f.project, Name: "Fixture", Sources: []config.Source{{Alias: "Source", Address: upstream.URL, SessionID: view.ID}}}}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	f.endpoint, f.host = "http://"+cfg.Address(), cfg.HostID
	lifespan, stop := context.WithCancel(ctx)
	done := make(chan error, 1)
	go func() { done <- serve(lifespan, store, duration) }()
	t.Cleanup(func() {
		stop()
		if err := <-done; err != nil {
			t.Error(err)
		}
	})
	return f
}

func (f *relayProtocolFixture) dial(t *testing.T) *rex.Client {
	t.Helper()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for {
		if c, err := rex.Dial(f.ctx, f.endpoint); err == nil {
			t.Cleanup(c.Close)
			return c
		}
		select {
		case <-f.ctx.Done():
			t.Fatal("no relay control connection", f.ctx.Err())
		case <-tick.C:
		}
	}
}

func (f *relayProtocolFixture) call(t *testing.T, c *rex.Client, method string, args, out any) {
	t.Helper()
	if err := c.Call(f.ctx, method, args, out); err != nil {
		t.Fatalf("%s: %v", method, err)
	}
}

func (f *relayProtocolFixture) requestClose(t *testing.T, c *rex.Client) (string, <-chan error) {
	t.Helper()
	done := make(chan error, 1)
	go func() {
		done <- c.Call(f.ctx, "session.close_window", map[string]string{"session_id": f.project, "window_id": fixtureWindow}, nil)
	}()
	for {
		select {
		case <-f.ctx.Done():
			t.Fatal("close confirmation did not arrive")
		case msg := <-c.Events():
			var event sourceEvent
			var body struct {
				ID string `json:"call_id"`
			}
			if json.Unmarshal(msg.Payload, &event) == nil && event.Type == "client_prompt_requested" &&
				json.Unmarshal(event.Payload, &body) == nil && body.ID != "" {
				return body.ID, done
			}
		}
	}
}

func (f *relayProtocolFixture) answerClose(c *rex.Client, prompt string) error {
	return c.Call(f.ctx, "client.reply", map[string]any{"call_id": prompt, "result": map[string]any{"ids": []string{"close"}}}, nil)
}

func (f *relayProtocolFixture) observedCloses() []string {
	observed := make([]string, len(f.closed))
	for i := range observed {
		observed[i] = <-f.closed
	}
	return observed
}

func (f *relayProtocolFixture) waitSourceDisconnect(t *testing.T) {
	t.Helper()
	select {
	case <-f.disconnected:
	case <-f.ctx.Done():
		t.Fatal("relay did not disconnect from the source")
	}
}

func (f *relayProtocolFixture) view(t *testing.T, c *rex.Client) View {
	t.Helper()
	var v View
	f.call(t, c, "session.view", map[string]string{"session_id": f.project}, &v)
	return v
}

func (f *relayProtocolFixture) waitOnline(t *testing.T, c *rex.Client, online bool) {
	t.Helper()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for {
		v := f.view(t, c)
		if len(v.Windows) == 2 && strings.HasPrefix(v.Windows[0].Label, "[Offline] ") != online {
			return
		}
		select {
		case <-f.ctx.Done():
			t.Fatalf("source never reached online=%t: %+v", online, v)
		case <-tick.C:
		}
	}
}

func expectProtocolError(t *testing.T, err error, code string) {
	t.Helper()
	var api *rex.APIError
	if !errors.As(err, &api) || api.Code != code {
		t.Fatalf("got %v, want Rex API error %q", err, code)
	}
}

func waitPromptEnd(t *testing.T, ctx context.Context, c *rex.Client, id, reason string) {
	t.Helper()
	for {
		select {
		case <-ctx.Done():
			t.Fatalf("prompt did not end with reason %q", reason)
		case msg := <-c.Events():
			var event sourceEvent
			var body struct {
				ID     string `json:"call_id"`
				Reason string `json:"reason"`
			}
			if json.Unmarshal(msg.Payload, &event) == nil && event.Type == "client_prompt_ended" &&
				json.Unmarshal(event.Payload, &body) == nil && body.ID == id {
				if body.Reason != reason {
					t.Fatalf("prompt ended with reason %q, want %q", body.Reason, reason)
				}
				return
			}
		}
	}
}
