package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

const shell = "com.superlogical.terminal.shell"

var shellLayout = map[string]any{"block": map[string]any{"flavor": shell}}

type realSource struct {
	address, session, window, block string
	cli                             func(...string) []byte
}

func TestRealProjects(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("RexFold product admission requires macOS")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 17*time.Second)
	defer cancel()
	a, b := startRealSource(t, ctx, "A"), startRealSource(t, ctx, "B")
	aGate := gateRealSource(t, a.address)
	blank := a
	var createdEmpty struct {
		ID string `json:"session_id"`
	}
	if err := json.Unmarshal(a.cli("api", "call", "session.create", `{"label":"Blank"}`), &createdEmpty); err != nil || createdEmpty.ID == "" {
		t.Fatalf("isolated empty session creation: %+v (%v)", createdEmpty, err)
	}
	blank.session = createdEmpty.ID
	var emptySourceView relay.View
	readUpstream(t, blank, &emptySourceView)
	if emptySourceView.Revision != 0 || len(emptySourceView.Windows) != 0 {
		t.Fatalf("wanted an empty revision-zero fixture: %+v", emptySourceView)
	}
	dir := filepath.Join(t.TempDir(), "fixture & configuration")
	cli := func(in string, args ...string) string {
		t.Helper()
		var out bytes.Buffer
		if err := run(ctx, append([]string{"--config-dir", dir}, args...), strings.NewReader(in), &out, &out); err != nil {
			t.Fatalf("rexfold %v: %v\n%s", args, err, &out)
		}
		return out.String()
	}
	cli("", "init")
	store, err := config.Open(dir, false)
	if err != nil {
		t.Fatal(err)
	}
	empty, err := store.Load()
	if err != nil || len(empty.Projects) != 0 {
		t.Fatalf("empty init: %+v, %v", empty, err)
	}
	wizard := cli("Alpha\nWork A\n"+aGate.address()+"\n1\n", "project", "add")
	if !strings.Contains(wizard, a.session) {
		t.Fatalf("wizard did not list exact ID: %s", wizard)
	}
	cli("", "project", "add", "--name", "Beta", "--alias", "Work B", "--address", b.address, "--session-id", b.session)
	cli("", "source", "add", "--project", "Alpha", "--alias", "Also B", "--address", b.address, "--session-id", b.session)
	cli("", "source", "add", "--project", "Alpha", "--alias", "Blank A", "--address", a.address, "--session-id", blank.session)
	cli("", "source", "add", "--project", "Beta", "--alias", "Blank A", "--address", a.address, "--session-id", blank.session)
	diagnostic := cli("", "doctor")
	if strings.Count(diagnostic, "exact match") != 5 || strings.Count(diagnostic, "negotiated 19") != 5 || strings.Count(diagnostic, "capabilities: failed") != 0 {
		t.Fatalf("doctor did not validate all sources:\n%s", diagnostic)
	}
	cfg, err := store.Load()
	if err != nil {
		t.Fatal(err)
	}
	p, q := cfg.Projects[0].ID, cfg.Projects[1].ID
	endpoint := "http://" + cfg.Address()
	start := func() (*rex.Client, func()) {
		t.Helper()
		lifetime, stop := context.WithCancel(ctx)
		done := make(chan error, 1)
		go func() { done <- relay.Run(lifetime, store) }()
		finish := func() {
			stop()
			if err := <-done; err != nil {
				t.Errorf("relay serve: %v", err)
			}
		}
		var c *rex.Client
		until(t, ctx, func() bool {
			try, done := context.WithTimeout(ctx, 700*time.Millisecond)
			defer done()
			c, _ = rex.Dial(try, endpoint)
			return c != nil
		}, "authorized control connection")
		return c, finish
	}
	c, stop := start()
	defer func() { c.Close(); stop() }()
	events := projectTestEvents(ctx, c)
	companion, err := rex.Dial(ctx, endpoint)
	if err != nil {
		t.Fatal(err)
	}
	defer companion.Close()
	call := func(method string, args, out any) {
		t.Helper()
		if err := c.Call(ctx, method, args, out); err != nil {
			t.Fatalf("%s: %v", method, err)
		}
	}
	get := func(id string) relay.View {
		t.Helper()
		var v relay.View
		call("session.view", map[string]string{"session_id": id}, &v)
		return v
	}
	waitView := func(id string, test func(relay.View) bool, description string) relay.View {
		t.Helper()
		var v relay.View
		until(t, ctx, func() bool { v = get(id); return test(v) }, description)
		return v
	}
	waitView(p, func(v relay.View) bool {
		return len(v.Windows) == 2 && strings.Contains(viewLabel(v, a.window), "Work A ·")
	}, "two independent source tabs")
	waitView(q, func(v relay.View) bool { return slices.Equal(ids(v), []string{b.window}) }, "independent second project")
	var status struct {
		relay.Status
		ExitEmpty *bool `json:"exit_empty"`
	}
	call("server.status", nil, &status)
	if status.HostID != empty.HostID || status.Count != 2 || status.ExitEmpty == nil || *status.ExitEmpty {
		t.Fatalf("virtual status %+v", status)
	}
	var bootstrap struct {
		Status struct {
			ExitEmpty *bool `json:"exit_empty"`
		} `json:"server_status"`
		Selected struct {
			View relay.View `json:"view"`
		} `json:"selected_session"`
		Attach  relay.Sessions `json:"attach_all"`
		Tickets []struct {
			ID     string `json:"block_id"`
			Ticket string `json:"ticket"`
		} `json:"data_tickets"`
	}
	call("session.bootstrap", map[string]any{"event_scope": "all", "preferred_session_id": p, "data_tickets": []any{map[string]string{"creator_name": "com.superlogical.terminal", "data_ref_id": "terminal", "subprotocol": rex.TerminalSubprotocol}}}, &bootstrap)
	if bootstrap.Status.ExitEmpty == nil || *bootstrap.Status.ExitEmpty || bootstrap.Selected.View.ID != p || len(bootstrap.Attach.Sessions) != 2 || len(bootstrap.Tickets) != 2 {
		t.Fatalf("bootstrap did not attach and prepare the expected project: %+v", bootstrap)
	}
	var creator struct {
		Creators []relay.Creator `json:"creators"`
	}
	call("block_creator.list", nil, &creator)
	if len(creator.Creators) != 1 || creator.Creators[0].HostID != status.HostID || len(creator.Creators[0].Flavors) != 1 || creator.Creators[0].API.Methods["resize"] == nil || creator.Creators[0].API.Methods["upload_begin"] != nil {
		t.Fatal("unsafe or missing native terminal creator metadata")
	}
	for _, grant := range bootstrap.Tickets {
		if grant.ID == a.block {
			ws, _ := openProjectTerminal(t, ctx, endpoint, grant.Ticket)
			ws.CloseNow()
		}
	}
	call("session.own_block", map[string]any{"session_id": p, "block_ids": []string{a.block}}, nil)
	owner := c.Welcome().Client.ID
	if got := ownerOf(get(p), a.block); got != owner {
		t.Fatalf("view held owner %q, want virtual owner %q", got, owner)
	}
	var detail struct {
		Block relay.Block `json:"block"`
	}
	call("session.describe_block", map[string]string{"session_id": p, "block_id": a.block}, &detail)
	if detail.Block.Owner != owner {
		t.Fatalf("description held owner %q, want virtual owner %q", detail.Block.Owner, owner)
	}
	waitSessionEvent(t, ctx, c, events, p, "block_owner_changed", func(fields map[string]any) bool {
		return fields["block_id"] == a.block && fields["owner"] == owner
	})
	call("com.superlogical.terminal.resize", map[string]any{"session_id": p, "block_id": a.block, "args": map[string]int{"columns": 88, "rows": 32}}, nil)
	call("block.method", map[string]any{"session_id": p, "block_id": a.block, "method": "write", "args": map[string]string{"data": "REXFOLD_A\n"}}, nil)
	until(t, ctx, func() bool {
		return strings.Contains(string(a.cli("capture", "--block", a.block, "--trim")), "seen:REXFOLD_A size:32 88")
	}, "wrapped terminal input and direct terminal resize only at upstream A")
	if strings.Contains(string(b.cli("capture", "--block", b.block, "--trim")), "REXFOLD_A") {
		t.Fatal("terminal input crossed upstreams")
	}
	call("client.key", map[string]any{"session_id": p, "block_id": a.block, "key": map[string]string{"key": "key_k", "action": "press", "text": "k"}}, nil)
	call("com.superlogical.terminal.write", map[string]any{"session_id": p, "block_id": a.block, "args": map[string]string{"data": "\n"}}, nil)
	until(t, ctx, func() bool {
		return strings.Contains(string(a.cli("capture", "--block", a.block, "--trim")), "seen:k size:32 88")
	}, "ordered client.key at the selected pane")

	shellWithPresentation := json.RawMessage(`{"block":{"flavor":"com.superlogical.terminal.shell","options":{"size":{"columns":91,"rows":33,"cell_width_px":9,"cell_height_px":17},"theme":{"foreground":"#eeeeee","background":"#222222","cursor":"#ffffff","palette":["0=#000000"],"scheme":"dark"}}}}`)
	checkStartingSize := func(src realSource, block string) {
		t.Helper()
		var actual struct {
			Cols int `json:"columns"`
			Rows int `json:"rows"`
			W    int `json:"cell_width_px"`
			H    int `json:"cell_height_px"`
		}
		if err := json.Unmarshal(src.cli("block", "call", "-b", block, "size"), &actual); err != nil ||
			actual.Cols != 91 || actual.Rows != 33 || actual.W != 9 || actual.H != 17 {
			t.Fatalf("expected requested starting size in real upstream PTY, got %+v (%v)", actual, err)
		}
	}
	for _, tc := range []struct{ options, field string }{
		{`"command":["/bin/false"]`, "command"},
		{`"initial_input":"echo must not run"`, "initial_input"},
		{`"shell":"/bin/false"`, "shell"},
		{`"theme":{"command":"unexpected"}`, "command"},
	} {
		args := map[string]any{"session_id": p, "layout": json.RawMessage(`{"block":{"flavor":"` + shell + `","options":{` + tc.options + `}}}`)}
		var api *rex.APIError
		err := c.Call(ctx, "session.new_window", args, nil)
		if !errors.As(err, &api) || api.Code != "bad_request" || !strings.Contains(api.Message, tc.field) {
			t.Fatalf("expected rejection of %s before selecting a source, got %v", tc.field, err)
		}
	}

	var split struct {
		Blocks []string `json:"block_ids"`
	}
	call("session.new_split", map[string]any{"session_id": p, "window_id": a.window, "direction": "horizontal", "side": "after", "layout": shellWithPresentation, "focus": true}, &split)
	if len(split.Blocks) != 1 {
		t.Fatal("native split did not return a new pane")
	}
	other := split.Blocks[0]
	checkStartingSize(a, other)
	var sourceAfterSplit relay.View
	readUpstream(t, a, &sourceAfterSplit)
	if v := get(p); v.Active != a.window || focusOf(v, a.window) != other || focusOf(sourceAfterSplit, a.window) != a.block {
		t.Fatalf("split focus was not local: local=%q source=%q", focusOf(v, a.window), focusOf(sourceAfterSplit, a.window))
	}
	aLayout := func() *relay.Split {
		for _, w := range get(p).Windows {
			if w.ID == a.window {
				return w.Layers[0].Layout.Split
			}
		}
		return nil
	}
	if v := aLayout(); v == nil || v.Before.BlockID != a.block || v.After.BlockID != other {
		t.Fatalf("unexpected projected split: %+v", v)
	}
	call("session.new_split", map[string]any{"session_id": p, "window_id": a.window, "direction": "vertical", "side": "after", "layout": shellLayout}, &split)
	if v := aLayout(); len(split.Blocks) != 1 || v == nil || v.Before.BlockID != a.block || v.After.Split == nil || v.After.Split.Before.BlockID != other || v.After.Split.After.BlockID != split.Blocks[0] {
		t.Fatalf("window-only split must anchor at the locally focused pane, not the upstream focus: %+v", v)
	}
	readUpstream(t, a, &sourceAfterSplit)
	if focusOf(sourceAfterSplit, a.window) != a.block || focusOf(get(p), a.window) != other {
		t.Fatal("window-only split unexpectedly changed project or upstream focus")
	}
	replyPrompt(t, ctx, c, events, "block.close", map[string]string{"session_id": p, "block_id": split.Blocks[0]}, "Close permanently", nil, nil)
	call("session.resize_pane", map[string]any{"session_id": p, "before_block_id": a.block, "after_block_id": other, "direction": "horizontal", "ratio": 0.6}, nil)
	if v := aLayout(); v == nil || v.Ratio != 0.6 {
		t.Fatalf("divider gesture did not reach its source: %+v", v)
	}
	call("session.swap_blocks", map[string]string{"session_id": p, "block_id": a.block, "other_block_id": other}, nil)
	if v := aLayout(); v == nil || v.Before.BlockID != other || v.After.BlockID != a.block {
		t.Fatalf("swap did not stay in the selected tab: %+v", v)
	}
	if err := c.Call(ctx, "session.swap_blocks", map[string]string{"session_id": p, "block_id": a.block, "other_block_id": b.block}, nil); err == nil {
		t.Fatal("cross-window swap was accepted")
	}
	call("session.focus_block", map[string]string{"session_id": p, "block_id": a.block}, nil)
	stream, streamID := openProjectTerminal(t, ctx, endpoint, projectTerminalTicket(t, ctx, c, p, a.block).Ticket)
	defer stream.CloseNow()
	roundTripTerminal(t, ctx, c, p, a.block, stream, "RFX_BEFORE_DRAG", "size:32 88")
	replyPrompt(t, ctx, c, events, "session.close_window", map[string]string{"session_id": p, "window_id": a.window}, "", nil, errors.New("cancelled"))
	roundTripTerminal(t, ctx, c, p, a.block, stream, "RFX_AFTER_CANCEL", "size:32 88")
	crossTab := map[string]string{"session_id": p, "block_id": a.block, "anchor_block_id": b.block, "direction": "horizontal", "side": "before"}
	requireAPICode(t, c.Call(ctx, "session.move_block", crossTab, nil), "bad_request")
	call("session.move_block", map[string]string{"session_id": p, "block_id": a.block, "anchor_block_id": other, "direction": "horizontal", "side": "before"}, nil)
	if v := aLayout(); v == nil || v.Before.BlockID != a.block || v.After.BlockID != other {
		t.Fatalf("move did not stay in the selected tab: %+v", v)
	}
	if v := get(p); v.Active != a.window || focusOf(v, a.window) != a.block {
		t.Fatal("moving the focused pane lost app focus")
	}
	call("com.superlogical.terminal.resize", map[string]any{"session_id": p, "block_id": a.block, "args": map[string]int{"columns": 91, "rows": 33}}, nil)
	waitTerminalResize(t, ctx, stream, streamID, 91, 33)
	roundTripTerminal(t, ctx, c, p, a.block, stream, "RFX_AFTER_DRAG", "size:33 91")
	stream.CloseNow()
	anchor := aLayout().ID
	call("session.new_split", map[string]any{"session_id": p, "anchor_id": anchor, "direction": "vertical", "side": "after", "layout": shellLayout}, &split)
	if v := aLayout(); len(split.Blocks) != 1 || v == nil || v.Before.Split == nil || v.Before.Split.ID != anchor || v.After.BlockID != split.Blocks[0] {
		t.Fatalf("split-ID-only anchor did not preserve its original split: %+v", v)
	}
	replyPrompt(t, ctx, c, events, "block.close", map[string]string{"session_id": p, "block_id": split.Blocks[0]}, "Close permanently", nil, nil)
	call("session.focus_block", map[string]string{"session_id": p, "block_id": other}, nil)
	replyPrompt(t, ctx, c, events, "block.close", map[string]string{"session_id": p}, "Close permanently", nil, nil, func() {
		mustCall(t, ctx, companion, "session.focus_block", map[string]string{"session_id": p, "block_id": a.block}, nil)
	})
	if layout := requireProjectWindow(t, get(p), a.window).Layers[0].Layout; layout.BlockID != a.block || layout.Split != nil {
		t.Fatalf("pane close did not close only the originally focused pane: %s", jsonString(layout))
	}

	attachOnly, err := rex.Dial(ctx, endpoint)
	if err != nil {
		t.Fatal(err)
	}
	defer attachOnly.Close()
	allOnly, err := rex.Dial(ctx, endpoint)
	if err != nil {
		t.Fatal(err)
	}
	defer allOnly.Close()
	mustCall(t, ctx, attachOnly, "session.attach", map[string]string{"session_id": p}, nil)
	mustCall(t, ctx, allOnly, "session.attach_all", map[string]string{"event_scope": "all"}, nil)
	call("com.superlogical.terminal.write", map[string]any{"session_id": p, "block_id": a.block, "args": map[string]string{"data": "RFX_BELL\n"}}, nil)
	for _, listening := range []*rex.Client{attachOnly, allOnly} {
		waitSessionEvent(t, ctx, listening, listening.Events(), p, "block_event", func(fields map[string]any) bool {
			return fields["block_id"] == a.block && fields["name"] == "bell"
		})
	}
	mustCall(t, ctx, attachOnly, "session.attach", map[string]string{"session_id": q}, nil)
	mustCall(t, ctx, attachOnly, "session.own_block", map[string]any{"session_id": q, "block_ids": []string{b.block}}, nil)
	for _, project := range []string{p, q} {
		if got := ownerOf(get(project), b.block); got != attachOnly.Welcome().Client.ID {
			t.Fatalf("shared pane owner in %s: %q", project, got)
		}
	}
	mustCall(t, ctx, allOnly, "session.own_block", map[string]any{"session_id": p, "block_ids": []string{b.block}, "mode": "request"}, nil)
	call("session.own_block", map[string]any{"session_id": p, "block_ids": []string{b.block}, "mode": "request"}, nil)
	if got := ownerOf(get(p), b.block); got != attachOnly.Welcome().Client.ID {
		t.Fatalf("requesting peers displaced the current owner: %q", got)
	}
	mustCall(t, ctx, attachOnly, "session.detach", map[string]string{"session_id": p}, nil)
	if got := ownerOf(get(q), b.block); got != attachOnly.Welcome().Client.ID {
		t.Fatalf("detaching another sharing project released the owner's claim: %q", got)
	}
	mustCall(t, ctx, attachOnly, "session.detach", map[string]string{"session_id": q}, nil)
	if got := ownerOf(get(p), b.block); got != allOnly.Welcome().Client.ID {
		t.Fatalf("detaching the owning client did not promote the first waiter: %q", got)
	}
	mustCall(t, ctx, allOnly, "session.disown_block", map[string]any{"session_id": p, "block_ids": []string{b.block}}, nil)
	if got := ownerOf(get(q), b.block); got != owner {
		t.Fatalf("disown did not promote the second waiter: %q", got)
	}
	direct, err := rex.Dial(ctx, b.address)
	if err != nil {
		t.Fatal(err)
	}
	defer direct.Close()
	mustCall(t, ctx, direct, "session.attach", map[string]string{"session_id": b.session}, nil)
	directClaim := map[string]any{"session_id": b.session, "block_ids": []string{b.block}}
	mustCall(t, ctx, direct, "session.own_block", directClaim, nil)
	waitView(p, func(v relay.View) bool { return ownerOf(v, b.block) == "" }, "external ownership hides the virtual claimant")
	if got := ownerOf(get(q), b.block); got != "" {
		t.Fatalf("another sharing project published the displaced claimant: %q", got)
	}
	mustCall(t, ctx, direct, "session.disown_block", directClaim, nil)
	waitView(p, func(v relay.View) bool { return ownerOf(v, b.block) == owner }, "source reacquisition restores the original virtual owner")
	direct.Close()
	attachOnly.Close()
	allOnly.Close()

	a2, b2 := directWindow(t, a, "Upstream A 2"), directWindow(t, b, "Upstream B 2")
	waitView(p, func(v relay.View) bool {
		windows := ids(v)
		return len(windows) == 4 && slices.Contains(windows[2:], a2) && slices.Contains(windows[2:], b2)
	}, "direct creation on both sources appends")
	waitView(q, func(v relay.View) bool { return slices.Equal(ids(v), []string{b.window, b2}) }, "direct creation is shared with second project")
	directRename(a, a.window, "Manual A")
	directRename(b, b.window, "Manual B")
	waitView(p, func(v relay.View) bool {
		return viewLabel(v, a.window) == "Manual A" && viewLabel(v, b.window) == "Manual B"
	}, "raw manual names synchronize on both sources")
	waitView(q, func(v relay.View) bool { return viewLabel(v, b.window) == "Manual B" }, "raw manual name synchronizes in sharing project")
	manual := strings.Repeat("窗口", 35)
	call("session.set_window_label", map[string]string{"session_id": p, "window_id": a.window, "label": manual}, nil)
	var rawLabelView relay.View
	readUpstream(t, a, &rawLabelView)
	if local, raw := viewLabel(get(p), a.window), viewLabel(rawLabelView, a.window); local != manual || raw != manual {
		t.Fatalf("manual label changed during relay: local=%q raw=%q", local, raw)
	}
	call("session.set_window_label", map[string]string{"session_id": p, "window_id": a.window, "label": ""}, nil)
	waitView(p, func(v relay.View) bool { return strings.HasPrefix(viewLabel(v, a.window), "Work A ·") }, "clearing a manual name restores auto-title")
	readUpstream(t, a, &rawLabelView)
	if label := viewLabel(rawLabelView, a.window); strings.Contains(label, "Work A ·") || label == manual {
		t.Fatalf("clearing a manual label wrote the generated title or left the old name: %q", label)
	}
	var upstreamBefore relay.View
	readUpstream(t, b, &upstreamBefore)
	call("session.move_window", map[string]string{"session_id": p, "window_id": b2, "before_window_id": get(p).Windows[0].ID}, nil)
	call("session.focus_window", map[string]string{"session_id": p, "window_id": b2}, nil)
	if got := get(q); !slices.Equal(ids(got), []string{b.window, b2}) || got.Active != b.window {
		t.Fatalf("local focus or order crossed project boundary: %+v", got)
	}
	var upstreamAfter relay.View
	readUpstream(t, b, &upstreamAfter)
	if !slices.Equal(ids(upstreamBefore), ids(upstreamAfter)) || upstreamBefore.Active != upstreamAfter.Active {
		t.Fatal("local focus or order changed upstream state")
	}
	testRealSourceLoss(t, ctx, c, endpoint, p, a, b, a2, aGate, get)

	var made struct {
		ID     string   `json:"window_id"`
		Blocks []string `json:"block_ids"`
	}
	replyPrompt(t, ctx, c, events, "session.new_window", map[string]any{"session_id": p, "layout": shellWithPresentation}, "Also B", &made, nil)
	if len(made.Blocks) != 1 {
		t.Fatalf("new tab returned %d panes, want one", len(made.Blocks))
	}
	checkStartingSize(b, made.Blocks[0])
	for _, id := range []string{p, q} {
		waitView(id, func(v relay.View) bool { return len(v.Windows) > 0 && v.Windows[len(v.Windows)-1].ID == made.ID }, "new source tab is last in every sharing project")
	}
	var viewA, viewB relay.View
	readUpstream(t, a, &viewA)
	readUpstream(t, b, &viewB)
	if slices.Contains(ids(viewA), made.ID) || !slices.Contains(ids(viewB), made.ID) {
		t.Fatal("native picker did not select the exact upstream")
	}
	closeArgs := map[string]string{"session_id": p, "window_id": made.ID}
	var added struct {
		Blocks []string `json:"block_ids"`
	}
	replyPrompt(t, ctx, c, events, "session.close_window", closeArgs, "Close permanently", nil, errors.New("close_target_changed"), func() {
		out := b.cli("api", "call", "session.new_split", jsonString(map[string]any{"session_id": b.session, "window_id": made.ID, "direction": "vertical", "side": "after", "layout": shellLayout}))
		if err := json.Unmarshal(out, &added); err != nil || len(added.Blocks) != 1 {
			t.Fatalf("direct split while close prompt was open: %q (%v)", out, err)
		}
	})
	readUpstream(t, b, &viewB)
	var exactMembers int
	for _, w := range viewB.Windows {
		if w.ID == made.ID {
			exactMembers = len(w.Layers[0].Blocks)
		}
	}
	if exactMembers != 2 {
		t.Fatalf("changed close scope was not fully preserved: %d panes", exactMembers)
	}
	waitView(p, func(v relay.View) bool {
		for _, w := range v.Windows {
			if w.ID == made.ID {
				return len(w.Layers[0].Blocks) == 2
			}
		}
		return false
	}, "both panes before fresh consent")
	replyPrompt(t, ctx, c, events, "session.close_window", map[string]string{"session_id": p}, "Close permanently", nil, nil, func() {
		// The first peer's ordered request is waiting for the confirmation.
		// Change the project's active tab and order from another native peer.
		mustCall(t, ctx, companion, "session.focus_window", map[string]string{"session_id": p, "window_id": b2}, nil)
		mustCall(t, ctx, companion, "session.move_window", map[string]string{"session_id": p, "window_id": made.ID, "before_window_id": b2}, nil)
	})
	waitView(q, func(v relay.View) bool { return !slices.Contains(ids(v), made.ID) }, "confirmed close reaches every sharing project")
	readUpstream(t, b, &viewB)
	if slices.Contains(ids(viewB), made.ID) || !slices.Contains(ids(viewB), b2) {
		t.Fatal("confirmed close did not close only the pinned tab")
	}

	replyPrompt(t, ctx, c, events, "session.new_window", map[string]any{"session_id": p, "focus": false}, "Blank A", &made, nil)
	readUpstream(t, blank, &emptySourceView)
	if !slices.Equal(ids(emptySourceView), []string{made.ID}) {
		t.Fatalf("picker did not open the empty source's first tab: %v", ids(emptySourceView))
	}
	for _, id := range []string{p, q} {
		waitView(id, func(v relay.View) bool { return len(v.Windows) > 0 && v.Windows[len(v.Windows)-1].ID == made.ID }, "new tab from a previously empty upstream")
	}
	blank.cli("api", "call", "session.destroy", jsonString(map[string]string{"session_id": blank.session}))
	for _, id := range []string{p, q} {
		waitView(id, func(v relay.View) bool { return !slices.Contains(ids(v), made.ID) }, "a confirmed missing upstream prunes shared tabs")
	}
	beforeP, beforeQ := get(p), get(q)
	c.Close()
	stop()
	stop = func() {}
	cli("", "project", "rename", "--project", p, "--name", "Renamed")
	cli("", "project", "move", "--project", q, "--before", p)
	c, stop = start()
	currentP := waitView(p, func(v relay.View) bool { return len(v.Windows) == len(beforeP.Windows) }, "all tabs after service restart")
	currentQ := waitView(q, func(v relay.View) bool { return len(v.Windows) == len(beforeQ.Windows) }, "second project after service restart")
	var after relay.Status
	var list relay.Sessions
	call("server.status", nil, &after)
	call("session.list", nil, &list)
	if status.HostID != after.HostID || status.InstanceID == after.InstanceID || !reflect.DeepEqual(list.Sessions, []relay.Session{{ID: q, Label: "Beta"}, {ID: p, Label: "Renamed"}}) {
		t.Fatalf("unexpected virtual identities after restart: %+v %+v", after, list)
	}
	if !slices.Equal(ids(beforeP), ids(currentP)) || !slices.Equal(ids(beforeQ), ids(currentQ)) || beforeP.Active != currentP.Active || beforeQ.Active != currentQ.Active {
		t.Fatalf("project order or focus changed across restart: %v / %v", ids(currentP), ids(currentQ))
	}
	data, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(data, []byte("REXFOLD_A")) || bytes.Contains(data, []byte("/bin/sh")) {
		t.Fatal("terminal contents or process args were persisted")
	}
}

func startRealSource(t *testing.T, ctx context.Context, name string) realSource {
	t.Helper()
	configured := os.Getenv("REX_BIN")
	command := configured
	if command == "" {
		command = "rex"
	}
	bin, err := exec.LookPath(command)
	if err != nil && configured == "" {
		t.Skip("install Rex preview.23 or set REX_BIN for the isolated integration")
	}
	if err != nil {
		t.Fatal(err)
	}
	bin, err = filepath.Abs(bin)
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("/tmp", "rxfold-project-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket, configFile := filepath.Join(dir, "r.sock"), filepath.Join(dir, "empty.lua")
	if err := os.WriteFile(configFile, nil, 0600); err != nil {
		t.Fatal(err)
	}
	logs, err := os.Create(filepath.Join(dir, "server.log"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { logs.Close() })
	var env []string
	for _, v := range os.Environ() {
		key, _, _ := strings.Cut(v, "=")
		if key != "HOME" && key != "ZDOTDIR" && key != "SHELL" && !strings.HasPrefix(key, "XDG_") && !strings.HasPrefix(key, "REX_") {
			env = append(env, v)
		}
	}
	env = append(env, "HOME="+dir, "XDG_RUNTIME_DIR="+dir, "ZDOTDIR="+dir, "SHELL=/bin/sh")
	makeCommand := func(args ...string) *exec.Cmd {
		cmd := exec.CommandContext(ctx, bin, args...)
		cmd.Dir, cmd.Env = dir, env
		return cmd
	}
	ver, err := makeCommand("version").Output()
	if err != nil || !bytes.Contains(ver, []byte("rex 0.1.0-preview.23")) || !bytes.Contains(ver, []byte("api: revision 19")) {
		t.Fatalf("isolated acceptance requires release-matching Rex preview.23 API 19; got %q (%v)", ver, err)
	}
	cmd := makeCommand("server", "run", "--listen", socket, "--state-dir", filepath.Join(dir, "state"), "--config", configFile, "--restore=false")
	cmd.Stdout, cmd.Stderr = logs, logs
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		<-done
		if t.Failed() {
			raw, _ := os.ReadFile(logs.Name())
			t.Logf("isolated Rex %s: %s", name, raw)
		}
	})
	until(t, ctx, func() bool { f, e := os.Stat(socket); return e == nil && f.Mode()&os.ModeSocket != 0 }, "isolated Rex socket")
	address := "unix://" + socket
	cli := func(args ...string) []byte {
		t.Helper()
		out, err := makeCommand(append([]string{"--autostart=false", "--server", address}, args...)...).Output()
		if err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) {
				t.Fatalf("isolated Rex %s %v: %v: %s", name, args, err, exit.Stderr)
			}
			t.Fatal(err)
		}
		return out
	}
	var created struct {
		Session string `json:"session_id"`
		Windows []struct {
			ID     string   `json:"window_id"`
			Blocks []string `json:"block_ids"`
		} `json:"initial_windows"`
	}
	script := `stty -echo; while IFS= read -r line; do
		if [ "$line" = RFX_BELL ]; then printf '\a'; fi
		printf 'seen:%s size:%s\nstate:%s pid:%s\n' "$line" "$(stty size)" "${state-unset}" "$$"
		case "$line" in state=*) state=${line#state=};; esac
	done`
	if err := json.Unmarshal(cli("new", name, "--shell=none", "--json", "--", "/bin/sh", "-c", script), &created); err != nil || len(created.Windows) != 1 || len(created.Windows[0].Blocks) != 1 {
		t.Fatalf("fixture setup: %+v (%v)", created, err)
	}
	return realSource{address: address, session: created.Session, window: created.Windows[0].ID, block: created.Windows[0].Blocks[0], cli: cli}
}

func until(t *testing.T, ctx context.Context, check func() bool, description string) {
	t.Helper()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for !check() {
		select {
		case <-ctx.Done():
			t.Fatalf("timed out waiting for %s: %v", description, ctx.Err())
		case <-tick.C:
		}
	}
}

func ids(v relay.View) []string {
	out := make([]string, len(v.Windows))
	for i, w := range v.Windows {
		out[i] = w.ID
	}
	return out
}
func viewLabel(v relay.View, id string) string {
	for _, w := range v.Windows {
		if w.ID == id {
			return w.Label
		}
	}
	return ""
}
func focusOf(v relay.View, window string) string {
	for _, w := range v.Windows {
		if w.ID == window {
			return w.Focus
		}
	}
	return ""
}
func ownerOf(v relay.View, block string) string {
	for _, w := range v.Windows {
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				if b.ID == block {
					return b.Owner
				}
			}
		}
	}
	return ""
}
func mustCall(t *testing.T, ctx context.Context, client *rex.Client, method string, args, out any) {
	t.Helper()
	if err := client.Call(ctx, method, args, out); err != nil {
		t.Fatalf("%s: %v", method, err)
	}
}

// Keep consuming native events even while the test is inspecting an
// upstream. Only the primary connection's assertions need these two types.
func projectTestEvents(ctx context.Context, c *rex.Client) <-chan rex.Message {
	out := make(chan rex.Message, 64)
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-c.Done():
				return
			case msg := <-c.Events():
				var event struct {
					Type    string `json:"type"`
					Payload struct {
						Event struct {
							Type string `json:"type"`
						} `json:"event"`
					} `json:"payload"`
				}
				if json.Unmarshal(msg.Payload, &event) != nil ||
					event.Type != "client_prompt_requested" && event.Payload.Event.Type != "block_owner_changed" {
					continue
				}
				select {
				case out <- msg:
				case <-ctx.Done():
					return
				case <-c.Done():
					return
				}
			}
		}
	}()
	return out
}

func waitSessionEvent(t *testing.T, ctx context.Context, client *rex.Client, events <-chan rex.Message, session, kind string, match func(map[string]any) bool) {
	t.Helper()
	for {
		select {
		case <-ctx.Done():
			t.Fatalf("no matching %s event for %s: %v", kind, session, ctx.Err())
		case <-client.Done():
			t.Fatalf("control disconnected while waiting for %s: %v", kind, client.Err())
		case msg := <-events:
			var event struct {
				Type    string `json:"type"`
				Payload struct {
					Session string `json:"session_id"`
					Event   struct {
						Type   string         `json:"type"`
						Fields map[string]any `json:"payload"`
					} `json:"event"`
				} `json:"payload"`
			}
			if json.Unmarshal(msg.Payload, &event) == nil && event.Type == "session_event" && event.Payload.Session == session && event.Payload.Event.Type == kind && match(event.Payload.Event.Fields) {
				return
			}
		}
	}
}
func directWindow(t *testing.T, s realSource, label string) string {
	t.Helper()
	var w struct {
		ID string `json:"window_id"`
	}
	if err := json.Unmarshal(s.cli("api", "call", "session.new_window", jsonString(map[string]any{"session_id": s.session, "window_label": label, "layout": shellLayout})), &w); err != nil || w.ID == "" {
		t.Fatalf("direct window: %v", err)
	}
	return w.ID
}
func directRename(s realSource, window, label string) {
	s.cli("api", "call", "session.set_window_label", jsonString(map[string]string{"session_id": s.session, "window_id": window, "label": label}))
}
func readUpstream(t *testing.T, s realSource, v *relay.View) {
	t.Helper()
	// Decode a fresh snapshot so an omitted field, such as a leaf block_id
	// replaced by a split, cannot survive from the previous CLI reply.
	*v = relay.View{}
	if err := json.Unmarshal(s.cli("api", "call", "session.view", jsonString(map[string]string{"session_id": s.session})), v); err != nil {
		t.Fatal(err)
	}
}
func jsonString(v any) string { raw, _ := json.Marshal(v); return string(raw) }

func replyPrompt(t *testing.T, ctx context.Context, c *rex.Client, events <-chan rex.Message, method string, args any, selection string, out any, expected error, beforeReply ...func()) {
	t.Helper()
	done := make(chan error, 1)
	go func() { done <- c.Call(ctx, method, args, out) }()
	for {
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case err := <-done:
			t.Fatalf("%s completed without targeted prompt: %v", method, err)
		case message := <-events:
			var event struct {
				Type    string `json:"type"`
				Payload struct {
					ID     string `json:"call_id"`
					Prompt struct {
						Items []struct {
							ID    string `json:"id"`
							Title string `json:"title"`
						} `json:"items"`
					} `json:"prompt"`
				} `json:"payload"`
			}
			if json.Unmarshal(message.Payload, &event) != nil || event.Type != "client_prompt_requested" {
				continue
			}
			for _, step := range beforeReply {
				step()
			}
			response := map[string]any{"cancelled": true}
			if selection != "" {
				var selected string
				for _, item := range event.Payload.Prompt.Items {
					if item.Title == selection {
						selected = item.ID
					}
				}
				if selected == "" {
					t.Fatalf("missing prompt choice %q: %+v", selection, event.Payload.Prompt.Items)
				}
				response = map[string]any{"ids": []string{selected}}
			}
			if err := c.Call(ctx, "client.reply", map[string]any{"call_id": event.Payload.ID, "result": response}, nil); err != nil {
				t.Fatal(err)
			}
			select {
			case <-ctx.Done():
				t.Fatal(ctx.Err())
			case err := <-done:
				if expected == nil && err != nil || expected != nil && (err == nil || !strings.Contains(err.Error(), expected.Error())) {
					t.Fatal(fmt.Errorf("%s after prompt: %v, expected %v", method, err, expected))
				}
			}
			return
		}
	}
}
