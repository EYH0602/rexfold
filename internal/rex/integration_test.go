package rex

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestRealTerminalRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 12*time.Second)
	defer cancel()
	upstreamEndpoint, rexCLI := startRex(t, ctx)
	var fixture struct {
		SessionID string `json:"session_id"`
		Windows   []struct {
			BlockIDs []string `json:"block_ids"`
		} `json:"initial_windows"`
	}
	script := `stty -echo
while IFS= read -r line; do
  printf 'REXFOLD_RECEIVED=%s\nREXFOLD_SIZE=' "$line"
  stty size
 done`
	data := rexCLI("new", "relay-regression", "--shell=none", "--json", "--", "/bin/sh", "-c", script)
	if err := json.Unmarshal(data, &fixture); err != nil {
		t.Fatal(err)
	}
	if fixture.SessionID == "" || len(fixture.Windows) != 1 || len(fixture.Windows[0].BlockIDs) != 1 {
		t.Fatalf("unexpected fixture layout: %s", data)
	}
	blockID := fixture.Windows[0].BlockIDs[0]
	upstream, err := upstreamEndpoint.Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	var version struct {
		APIRevision int `json:"api_revision"`
	}
	if err := upstream.Call(ctx, "server.version", nil, &version); err != nil {
		t.Fatal(err)
	}
	welcome := upstream.Welcome()
	if welcome.APIRevision != min(version.APIRevision, MaxRevision) || welcome.Client.ID == "" {
		t.Fatalf("unexpected Rex handshake: API revision %d, server revision %d, has client ID %t", welcome.APIRevision, version.APIRevision, welcome.Client.ID != "")
	}
	if err := upstream.Call(ctx, "session.attach", map[string]string{"session_id": fixture.SessionID}, nil); err != nil {
		t.Fatal(err)
	}
	if err := upstream.Call(ctx, "session.own_block", map[string]any{"session_id": fixture.SessionID, "block_ids": []string{blockID}}, nil); err != nil {
		t.Fatal(err)
	}

	// This test handler forwards only the fixture's named terminal operations.
	// It deliberately has no virtual session, product routing, or authorization policy.
	tickets := NewTicketStore(16)
	mux := http.NewServeMux()
	mux.HandleFunc(ControlPath, func(w http.ResponseWriter, r *http.Request) {
		conn, _, err := AcceptControl(r.Context(), w, r, "client:relay-fixture", nil)
		if err != nil {
			return
		}
		defer conn.Close()
		lifetime, endRoute := context.WithCancel(r.Context())
		defer endRoute()
		for {
			request, err := conn.Read(lifetime)
			if err != nil {
				return
			}
			reply := Message{Type: "response", ID: request.ID}
			switch request.Method {
			case "data.connect":
				started := time.Now()
				grant, err := upstream.TerminalTicket(lifetime, fixture.SessionID, blockID)
				if err != nil {
					t.Error(err)
					return
				}
				ticket, err := ParseTicket(grant.Ticket)
				if err != nil {
					t.Error(err)
					return
				}
				local, err := tickets.Issue(TerminalRoute{Endpoint: upstreamEndpoint, Ticket: ticket, Lifetime: lifetime},
					started.Add(time.Duration(grant.ExpiresInMS)*time.Millisecond))
				if err != nil {
					t.Error(err)
					return
				}
				reply.Payload, _ = json.Marshal(local)
			case "com.superlogical.terminal.resize", "com.superlogical.terminal.write":
				reply, err = upstream.CallRaw(lifetime, request.Method, request.Payload)
				reply.ID = request.ID
				if err != nil && reply.Error == nil {
					t.Error(err)
					return
				}
			default:
				t.Errorf("unexpected fixture request %s", request.Method)
				return
			}
			if err := conn.Write(lifetime, reply); err != nil {
				t.Error(err)
				return
			}
		}
	})
	mux.HandleFunc(DataPath, func(w http.ResponseWriter, r *http.Request) {
		_ = RelayTerminal(r.Context(), w, r, tickets.Consume)
	})
	relay := httptest.NewServer(mux)
	defer relay.Close()
	endpoint, err := ParseEndpoint(relay.URL)
	if err != nil {
		t.Fatal(err)
	}
	downstream, err := endpoint.Dial(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer downstream.Close()
	stream, streamWelcome := openTerminalFixture(t, ctx, downstream, endpoint, fixture.SessionID, blockID)
	defer stream.CloseNow()
	_, snapshot, err := stream.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix(snapshot, []byte("GHOSTSNP\x01\x00")) {
		t.Fatal("PTY did not send its initial terminal snapshot")
	}

	callTerminal := func(method string, args map[string]any) {
		t.Helper()
		if err := downstream.Call(ctx, "com.superlogical.terminal."+method, map[string]any{
			"session_id": fixture.SessionID, "block_id": blockID, "args": args,
		}, nil); err != nil {
			t.Fatal(err)
		}
	}
	callTerminal("resize", map[string]any{"columns": 97, "rows": 31, "cell_width_px": 8, "cell_height_px": 16})
	callTerminal("write", map[string]any{"data": "input-round-trip\n"})
	const received = "REXFOLD_RECEIVED=input-round-trip"
	const size = "REXFOLD_SIZE=31 97"
	apc := []byte(fmt.Sprintf("\x1b_rex1;%d;", streamWelcome.Nonce))
	var output []byte
	for !bytes.Contains(output, []byte(size)) {
		_, frame, err := stream.Read(ctx)
		if err != nil {
			t.Fatalf("reading streamed PTY output: %v; got %q", err, output)
		}
		output = append(output, frame...)
	}
	if !bytes.Contains(output, []byte(received)) || !resizeAPC(output, apc) {
		t.Fatalf("stream did not preserve terminal output and resize metadata: %q", output)
	}
	capture := rexCLI("capture", "--block", blockID, "--trim")
	if !bytes.Contains(capture, []byte(received)) || !bytes.Contains(capture, []byte(size)) {
		t.Fatalf("upstream rex capture did not confirm input and PTY size: %q", capture)
	}

	stream.CloseNow()
	resume, err := endpoint.dial(ctx, DataPath, TerminalSubprotocol, 32)
	if err != nil {
		t.Fatal(err)
	}
	var frame [25]byte
	frame[0] = 2
	copy(frame[1:17], streamWelcome.ResumeToken[:])
	binary.LittleEndian.PutUint64(frame[17:], uint64(len(snapshot)+len(output)))
	err = resume.Write(ctx, websocket.MessageBinary, frame[:])
	if err != nil {
		resume.CloseNow()
		t.Fatal(err)
	}
	_, response, err := resume.Read(ctx)
	resume.CloseNow()
	if err != nil || !bytes.Equal(response, []byte{0x82, 0x01}) {
		t.Fatalf("expected unknown-resume rejection, got %x: %v", response, err)
	}
	fresh, _ := openTerminalFixture(t, ctx, downstream, endpoint, fixture.SessionID, blockID)
	defer fresh.CloseNow()
	_, snapshot, err = fresh.Read(ctx)
	if err != nil || !bytes.HasPrefix(snapshot, []byte("GHOSTSNP\x01\x00")) {
		t.Fatalf("fresh-ticket fallback did not deliver a new snapshot: %v", err)
	}
}

func resizeAPC(stream, prefix []byte) bool {
	for _, suffix := range bytes.Split(stream, prefix)[1:] {
		payload, _, ok := bytes.Cut(suffix, []byte("\x1b\\"))
		if !ok {
			continue
		}
		var resize struct {
			Type string `json:"type"`
			Cols int    `json:"cols"`
			Rows int    `json:"rows"`
		}
		if json.Unmarshal(payload, &resize) == nil && resize.Type == "resize" && resize.Cols == 97 && resize.Rows == 31 {
			return true
		}
	}
	return false
}

func openTerminalFixture(t *testing.T, ctx context.Context, control *Client, endpoint Endpoint, sessionID, blockID string) (*websocket.Conn, TerminalWelcome) {
	t.Helper()
	grant, err := control.TerminalTicket(ctx, sessionID, blockID)
	if err != nil {
		t.Fatal(err)
	}
	ticket, err := ParseTicket(grant.Ticket)
	if err != nil {
		t.Fatal(err)
	}
	stream, err := endpoint.dial(ctx, DataPath, TerminalSubprotocol, maxTerminalBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stream.CloseNow() })
	hello := ticket.Hello()
	if err := stream.Write(ctx, websocket.MessageBinary, hello[:]); err != nil {
		t.Fatal(err)
	}
	kind, welcome, err := stream.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if kind != websocket.MessageBinary {
		t.Fatal("terminal welcome was not binary")
	}
	parsed, err := ParseTerminalWelcome(welcome)
	if err != nil {
		t.Fatal(err)
	}
	return stream, parsed
}

func startRex(t *testing.T, ctx context.Context) (Endpoint, func(...string) []byte) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("real Rex fixture requires Unix sockets")
	}
	configured := os.Getenv("REX_BIN")
	name := configured
	if name == "" {
		name = "rex"
	}
	bin, err := exec.LookPath(name)
	if err != nil && configured == "" {
		t.Skip("install Superlogical Rex or set REX_BIN to run the isolated upstream regression")
	}
	if err != nil {
		t.Fatalf("REX_BIN: %v", err)
	}
	bin, err = filepath.Abs(bin)
	if err != nil {
		t.Fatal(err)
	}
	// Keep the socket path short even when TMPDIR is deeply nested.
	dir, err := os.MkdirTemp("/tmp", "rexfold-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, "r.sock")
	config := filepath.Join(dir, "empty.lua")
	if err := os.WriteFile(config, nil, 0600); err != nil {
		t.Fatal(err)
	}
	logFile, err := os.Create(filepath.Join(dir, "server.log"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { logFile.Close() })
	var env []string
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if key != "HOME" && !strings.HasPrefix(key, "REX_") && !strings.HasPrefix(key, "XDG_") {
			env = append(env, entry)
		}
	}
	env = append(env, "HOME="+dir, "XDG_RUNTIME_DIR="+dir)
	if err := probeRex(ctx, bin, dir, env); err != nil {
		if configured != "" {
			t.Fatalf("REX_BIN is not a compatible Superlogical Rex executable: %v", err)
		}
		t.Skipf("Superlogical Rex not found on PATH; set REX_BIN: %v", err)
	}
	cmd := exec.CommandContext(ctx, bin, "server", "run", "--listen", socket, "--state-dir", filepath.Join(dir, "state"), "--config", config, "--restore=false")
	cmd.Dir, cmd.Env = dir, env
	cmd.Stdout, cmd.Stderr = logFile, logFile
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	finished := make(chan struct{})
	var result error
	go func() { result = cmd.Wait(); close(finished) }()
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		<-finished
		if t.Failed() {
			log, _ := os.ReadFile(logFile.Name())
			t.Logf("isolated Rex log:\n%s", log)
		}
	})
	poll := time.NewTicker(10 * time.Millisecond)
	defer poll.Stop()
	for {
		if stat, err := os.Stat(socket); err == nil && stat.Mode()&os.ModeSocket != 0 {
			break
		}
		select {
		case <-finished:
			t.Fatalf("isolated Rex exited before opening its socket: %v", result)
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-poll.C:
		}
	}
	raw := "unix://" + socket
	endpoint, err := ParseEndpoint(raw)
	if err != nil {
		t.Fatal(err)
	}
	return endpoint, func(args ...string) []byte {
		t.Helper()
		cmd := exec.CommandContext(ctx, bin, append([]string{"--autostart=false", "--server", raw}, args...)...)
		cmd.Dir, cmd.Env = dir, env
		out, err := cmd.Output()
		if err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) {
				t.Fatalf("rex %s: %v: %s", args[0], err, exit.Stderr)
			}
			t.Fatalf("rex %s: %v", args[0], err)
		}
		return out
	}
}

func probeRex(ctx context.Context, bin, dir string, env []string) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "version")
	cmd.Dir, cmd.Env = dir, env
	out, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("rex version: %w", err)
	}
	first, rest, _ := strings.Cut(string(out), "\n")
	if strings.HasPrefix(first, "rex ") {
		for line := range strings.SplitSeq(rest, "\n") {
			var revision int
			if _, err := fmt.Sscanf(line, "api: revision %d", &revision); err == nil && revision >= MinRevision {
				return nil
			}
		}
	}
	return errors.New("rex version lacks a compatible Superlogical API revision")
}
