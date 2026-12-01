package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func testRealSourceLoss(t *testing.T, ctx context.Context, c *rex.Client, endpoint, project string, a, b realSource, removed string, gate *sourceGate, get func(string) relay.View) {
	t.Helper()
	aStream, _ := openProjectTerminal(t, ctx, endpoint, projectTerminalTicket(t, ctx, c, project, a.block).Ticket)
	defer aStream.CloseNow()
	bStream, _ := openProjectTerminal(t, ctx, endpoint, projectTerminalTicket(t, ctx, c, project, b.block).Ticket)
	defer bStream.CloseNow()
	roundTripTerminal(t, ctx, c, project, a.block, aStream, "state=persistent", "size:33 91")
	roundTripTerminal(t, ctx, c, project, a.block, aStream, "RFX_BEFORE_LOSS", "size:33 91", "state:persistent")
	pid := regexp.MustCompile(`(?m)^state:persistent pid:[0-9]+$`)
	var before []byte
	until(t, ctx, func() bool {
		before = pid.Find(a.cli("capture", "--block", a.block, "--trim"))
		return before != nil
	}, "independently captured PTY process and state")
	roundTripTerminal(t, ctx, c, project, b.block, bStream, "RFX_B_BEFORE_LOSS")

	old := projectTerminalTicket(t, ctx, c, project, a.block)
	issuedAt := time.Now()
	oldAfterRecovery := projectTerminalTicket(t, ctx, c, project, a.block)
	baseline := get(project)
	beforeLayout := requireProjectWindow(t, baseline, a.window).Layers[0].Layout
	removePane := requireProjectWindow(t, baseline, removed).Layers[0].Blocks[0].ID
	requireAPICode(t, c.Call(ctx, "session.move_block", map[string]string{
		"session_id": project, "block_id": a.block, "anchor_block_id": removePane, "direction": "horizontal", "side": "after",
	}, nil), "bad_request")

	// Keep Rex and its PTYs running. Only connections made by the relay to A
	// pass through this gate; the isolated Rex CLI still uses the real socket.
	gate.setBlocked(true)
	defer gate.setBlocked(false)
	until(t, ctx, func() bool { return strings.HasPrefix(viewLabel(get(project), a.window), "[Offline] ") }, "source A offline marker")
	offline := get(project)
	if !slices.Equal(ids(offline), ids(baseline)) || offline.Active != baseline.Active || !reflect.DeepEqual(requireProjectWindow(t, offline, a.window).Layers[0].Layout, beforeLayout) ||
		!strings.HasPrefix(viewLabel(offline, removed), "[Offline] ") || viewLabel(offline, b.window) != viewLabel(baseline, b.window) {
		t.Fatalf("offline projection lost layout, order, active tab, or independent source: %+v", offline)
	}
	requireAPICode(t, writeTerminal(ctx, c, project, a.block, "RFX_OFFLINE_WRITE"), "source_offline")
	_, err := c.TerminalTicket(ctx, project, a.block)
	requireAPICode(t, err, "source_offline")
	requireStaleTicket(t, ctx, endpoint, old.Ticket)
	readCtx, stopRead := context.WithTimeout(ctx, time.Second)
	defer stopRead()
	for {
		_, _, err := aStream.Read(readCtx)
		if err != nil {
			if readCtx.Err() != nil {
				t.Fatal("active terminal data socket survived the source loss")
			}
			break
		}
	}
	roundTripTerminal(t, ctx, c, project, b.block, bStream, "RFX_B_DURING_LOSS")

	// Observe changes made directly to A while RexFold has no A connection.
	a.cli("api", "call", "block.close", jsonString(map[string]string{"session_id": a.session, "block_id": removePane}))
	added := directWindow(t, a, "Added during the outage")
	directRename(a, a.window, "Updated during the outage")
	a.cli("api", "call", "session.new_split", jsonString(map[string]any{"session_id": a.session, "anchor_id": a.block, "direction": "vertical", "side": "after", "layout": shellLayout}))
	var raw relay.View
	readUpstream(t, a, &raw)
	if slices.Contains(ids(raw), removed) || !slices.Contains(ids(raw), added) {
		t.Fatalf("direct source changes were not recorded: %v", ids(raw))
	}
	stillOffline := get(project)
	if !slices.Equal(ids(stillOffline), ids(baseline)) || !reflect.DeepEqual(requireProjectWindow(t, stillOffline, a.window).Layers[0].Layout, beforeLayout) {
		t.Fatalf("disconnected source's last known layout was replaced before reconciliation: %+v", stillOffline)
	}
	wantOrder := append(slices.DeleteFunc(ids(baseline), func(id string) bool { return id == removed }), added)
	gate.setBlocked(false)
	until(t, ctx, func() bool { return viewLabel(get(project), a.window) == "Updated during the outage" }, "reconciled source A")
	v := get(project)
	gotLayout := requireProjectWindow(t, v, a.window).Layers[0].Layout
	wantLayout := requireProjectWindow(t, raw, a.window).Layers[0].Layout
	if !slices.Equal(ids(v), wantOrder) || v.Active != baseline.Active || viewLabel(v, added) != "Added during the outage" || !reflect.DeepEqual(gotLayout, wantLayout) {
		t.Fatalf("reconciled order %v (want %v), active %q (want %q), new label %q, layout %s (want %s)",
			ids(v), wantOrder, v.Active, baseline.Active, viewLabel(v, added), jsonString(gotLayout), jsonString(wantLayout))
	}
	connections := gate.connections()
	requireStaleTicket(t, ctx, endpoint, oldAfterRecovery.Ticket)
	if gate.connections() != connections {
		t.Fatal("using the old grant opened a connection to the recovered source")
	}
	if !time.Now().Before(issuedAt.Add(time.Duration(oldAfterRecovery.ExpiresInMS) * time.Millisecond)) {
		t.Fatal("outage test outlasted the previous grant; cannot distinguish expiry from revocation")
	}
	mustCall(t, ctx, c, "session.own_block", map[string]any{"session_id": project, "block_ids": []string{a.block}}, nil)
	recovered, _ := openProjectTerminal(t, ctx, endpoint, projectTerminalTicket(t, ctx, c, project, a.block).Ticket)
	defer recovered.CloseNow()
	roundTripTerminal(t, ctx, c, project, a.block, recovered, "RFX_A_RECOVERED", "size:33 91", string(before))
	roundTripTerminal(t, ctx, c, project, b.block, bStream, "RFX_B_AFTER_RECOVERY")
	captureA := a.cli("capture", "--block", a.block, "--trim")
	captureB := b.cli("capture", "--block", b.block, "--trim")
	if !bytes.Contains(captureA, []byte("seen:RFX_A_RECOVERED size:33 91")) || !bytes.Contains(captureA, before) ||
		bytes.Contains(captureA, []byte("seen:RFX_B_")) || bytes.Contains(captureA, []byte("seen:RFX_OFFLINE_WRITE")) ||
		!bytes.Contains(captureB, []byte("seen:RFX_B_DURING_LOSS")) || bytes.Contains(captureB, []byte("seen:RFX_A_RECOVERED")) {
		t.Fatalf("PTY capture disagreed with isolated terminal streams:\nA: %s\nB: %s", captureA, captureB)
	}
}

func requireProjectWindow(t *testing.T, v relay.View, id string) relay.Window {
	t.Helper()
	for _, w := range v.Windows {
		if w.ID == id {
			return w
		}
	}
	t.Fatalf("tab %s absent from session %s: %v", id, v.ID, ids(v))
	return relay.Window{}
}

func requireAPICode(t *testing.T, err error, want string) {
	t.Helper()
	var api *rex.APIError
	if !errors.As(err, &api) || api.Code != want {
		t.Fatalf("got %v, want Rex API error %q", err, want)
	}
}

func projectTerminalTicket(t *testing.T, ctx context.Context, c *rex.Client, project, block string) rex.DataTicket {
	t.Helper()
	grant, err := c.TerminalTicket(ctx, project, block)
	if err != nil {
		t.Fatal(err)
	}
	return grant
}

func projectTerminalHello(t *testing.T, ctx context.Context, endpoint, ticket string) (*websocket.Conn, rex.TerminalWelcome, error) {
	t.Helper()
	token, err := rex.ParseTicket(ticket)
	if err != nil {
		t.Fatal(err)
	}
	ws, _, err := dialProjectWS(ctx, endpoint, rex.DataPath, rex.TerminalSubprotocol, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ws.CloseNow() })
	ws.SetReadLimit(8 << 20)
	hello := token.Hello()
	if err := ws.Write(ctx, websocket.MessageBinary, hello[:]); err != nil {
		t.Fatal(err)
	}
	kind, data, err := ws.Read(ctx)
	if err != nil || kind != websocket.MessageBinary {
		t.Fatalf("terminal data welcome: %v", err)
	}
	welcome, err := rex.ParseTerminalWelcome(data)
	return ws, welcome, err
}

func openProjectTerminal(t *testing.T, ctx context.Context, endpoint, ticket string) (*websocket.Conn, uint64) {
	t.Helper()
	ws, welcome, err := projectTerminalHello(t, ctx, endpoint, ticket)
	if err != nil {
		t.Fatal(err)
	}
	kind, snapshot, err := ws.Read(ctx)
	if err != nil || kind != websocket.MessageBinary || !bytes.HasPrefix(snapshot, []byte("GHOSTSNP\x01\x00")) {
		t.Fatalf("terminal did not deliver its initial snapshot: %v", err)
	}
	return ws, welcome.Nonce
}

func requireStaleTicket(t *testing.T, ctx context.Context, endpoint, ticket string) {
	t.Helper()
	ws, _, err := projectTerminalHello(t, ctx, endpoint, ticket)
	defer ws.CloseNow()
	var reject *rex.DataReject
	if !errors.As(err, &reject) || reject.Reason != 1 {
		t.Fatalf("revoked grant did not return unknown-ticket rejection: %v", err)
	}
}

func writeTerminal(ctx context.Context, c *rex.Client, project, block, input string) error {
	return c.Call(ctx, "com.superlogical.terminal.write", map[string]any{
		"session_id": project, "block_id": block, "args": map[string]string{"data": input + "\n"},
	}, nil)
}

func roundTripTerminal(t *testing.T, ctx context.Context, c *rex.Client, project, block string, ws *websocket.Conn, input string, fragments ...string) {
	t.Helper()
	if err := writeTerminal(ctx, c, project, block, input); err != nil {
		t.Fatal(err)
	}
	want := append([]string{"seen:" + input}, fragments...)
	waitTerminalOutput(t, ctx, ws, input, func(output []byte) bool {
		return !slices.ContainsFunc(want, func(s string) bool { return !bytes.Contains(output, []byte(s)) })
	})
}

func waitTerminalResize(t *testing.T, ctx context.Context, ws *websocket.Conn, nonce uint64, cols, rows int) {
	t.Helper()
	prefix := fmt.Appendf(nil, "\x1b_rex1;%d;", nonce)
	waitTerminalOutput(t, ctx, ws, fmt.Sprintf("resize %dx%d for stream %d", cols, rows, nonce), func(output []byte) bool {
		for {
			_, frame, ok := bytes.Cut(output, prefix)
			if !ok {
				return false
			}
			payload, tail, ok := bytes.Cut(frame, []byte("\x1b\\"))
			if !ok {
				return false
			}
			var resize struct {
				Type string `json:"type"`
				Cols int    `json:"cols"`
				Rows int    `json:"rows"`
			}
			if json.Unmarshal(payload, &resize) == nil && resize.Type == "resize" && resize.Cols == cols && resize.Rows == rows {
				return true
			}
			output = tail
		}
	})
}

func waitTerminalOutput(t *testing.T, ctx context.Context, ws *websocket.Conn, description string, match func([]byte) bool) {
	t.Helper()
	var output []byte
	for {
		kind, data, err := ws.Read(ctx)
		if err != nil || kind != websocket.MessageBinary {
			t.Fatalf("reading %q on the original terminal socket: %v; got %q", description, err, output)
		}
		output = append(output, data...)
		if match(output) {
			return
		}
	}
}

// sourceGate interrupts one source's real Unix control and data sockets,
// without restarting its server or interfering with direct CLI access.
type sourceGate struct {
	listener *net.UnixListener
	mu       sync.Mutex
	blocked  bool
	opened   int
	active   map[net.Conn]net.Conn
	hold     chan struct{}
}

func gateRealSource(t *testing.T, address string) *sourceGate {
	t.Helper()
	upstream := strings.TrimPrefix(address, "unix://")
	path := filepath.Join(filepath.Dir(upstream), "gate.sock")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	gate := &sourceGate{listener: listener, active: make(map[net.Conn]net.Conn)}
	acceptDone := make(chan struct{})
	var workers sync.WaitGroup
	go func() {
		defer close(acceptDone)
		for {
			client, err := listener.Accept()
			if err != nil {
				return
			}
			gate.mu.Lock()
			if gate.blocked {
				gate.mu.Unlock()
				client.Close()
				continue
			}
			server, err := net.DialTimeout("unix", upstream, time.Second)
			if err != nil {
				gate.mu.Unlock()
				client.Close()
				continue
			}
			gate.active[client] = server
			gate.opened++
			gate.mu.Unlock()
			workers.Add(1)
			go func() {
				defer workers.Done()
				done := make(chan struct{})
				go func() {
					io.Copy(sourceGateWriter{gate, server}, client)
					server.Close()
					close(done)
				}()
				io.Copy(client, server)
				client.Close()
				<-done
				gate.mu.Lock()
				delete(gate.active, client)
				gate.mu.Unlock()
			}()
		}
	}()
	t.Cleanup(func() {
		listener.Close()
		<-acceptDone
		gate.setBlocked(true)
		workers.Wait()
	})
	return gate
}

func (g *sourceGate) address() string { return "unix://" + g.listener.Addr().String() }

// The gate can blackhole requests while both socket endpoints remain open.
type sourceGateWriter struct {
	gate *sourceGate
	conn net.Conn
}

func (w sourceGateWriter) Write(data []byte) (int, error) {
	w.gate.mu.Lock()
	hold := w.gate.hold
	w.gate.mu.Unlock()
	if hold != nil {
		<-hold
	}
	return w.conn.Write(data)
}

func (g *sourceGate) holdWrites() func() {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.hold = make(chan struct{})
	return func() {
		g.mu.Lock()
		defer g.mu.Unlock()
		g.resumeWritesLocked()
	}
}

func (g *sourceGate) resumeWritesLocked() {
	if g.hold != nil {
		close(g.hold)
		g.hold = nil
	}
}

func (g *sourceGate) connections() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.opened
}

func (g *sourceGate) setBlocked(blocked bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.blocked = blocked
	if blocked {
		g.resumeWritesLocked()
		for client, server := range g.active {
			client.Close()
			server.Close()
		}
	}
}
