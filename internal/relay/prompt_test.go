package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestExpiredCloseDoesNotReachSource(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("product peer admission requires macOS")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	sessionID, projectID := config.NewID("session:"), config.NewID("session:")
	const windowID = "window:fixture"
	const blockID = "block:fixture"
	rect := []float64{0, 0, 1, 1}
	view := View{Session: Session{sessionID, "Fixture"}, Revision: 1, Active: windowID, Windows: []Window{{
		ID: windowID, Label: "Fixture window", Focus: blockID, Layers: []Layer{{
			ID: "layer:fixture", Kind: "tiled", Bounds: rect, Layout: &Node{Rect: rect, BlockID: blockID},
			Blocks: []Block{{ID: blockID, Creator: terminalCreator, Flavor: shellFlavor}},
		}},
	}}}
	creator := starterCreator("fixture")
	for _, method := range []string{"write", "resize", "process"} {
		creator.API.Methods[method] = json.RawMessage(`{}`)
	}
	var closes atomic.Int64
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, _, err := rex.AcceptControl(r.Context(), w, r, "client:fixture", nil)
		if err != nil {
			return
		}
		defer c.Close()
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
				reply.Payload = encode(map[string]any{"client_id": "client:fixture", "view": view})
			case "session.view":
				reply.Payload = encode(view)
			case "block_creator.list":
				reply.Payload = encode(map[string]any{"creators": []Creator{creator}})
			case "block.method":
				reply.Payload = json.RawMessage(`{}`)
			case "session.close_window", "block.close":
				closes.Add(1)
				reply.Payload = json.RawMessage(`{"revision":2}`)
			default:
				reply.Error = missing("fixture method not found")
			}
			if c.Write(ctx, reply) != nil {
				return
			}
		}
	}))
	defer upstream.Close()
	store, err := config.Open(filepath.Join(t.TempDir(), "config"), true)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := store.Init("", 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Update(func(c *config.Config) error {
		c.Projects = []config.Project{{ID: projectID, Name: "Fixture", Sources: []config.Source{{Alias: "Source", Address: upstream.URL, SessionID: sessionID}}}}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	lifespan, stop := context.WithCancel(ctx)
	done := make(chan error, 1)
	go func() { done <- serve(lifespan, store, 100*time.Millisecond) }()
	defer func() {
		stop()
		if err := <-done; err != nil {
			t.Error(err)
		}
	}()
	endpoint := "http://" + cfg.Address()
	var client *rex.Client
	args := map[string]string{"session_id": projectID, "window_id": windowID}
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for {
		if client == nil {
			client, _ = rex.Dial(ctx, endpoint)
		}
		if client != nil {
			var projected View
			if err := client.Call(ctx, "session.view", args, &projected); err != nil {
				t.Fatal(err)
			}
			if len(projected.Windows) == 1 {
				break
			}
		}
		select {
		case <-ctx.Done():
			t.Fatal("fixture never attached")
		case <-tick.C:
		}
	}
	defer client.Close()
	closed := make(chan error, 1)
	go func() { closed <- client.Call(ctx, "session.close_window", args, nil) }()
	var callID string
	for {
		select {
		case <-ctx.Done():
			t.Fatal("close did not present and expire a confirmation")
		case msg := <-client.Events():
			var event sourceEvent
			var body struct {
				ID     string `json:"call_id"`
				Reason string `json:"reason"`
			}
			if json.Unmarshal(msg.Payload, &event) != nil || json.Unmarshal(event.Payload, &body) != nil {
				continue
			}
			if event.Type == "client_prompt_requested" {
				callID = body.ID
			}
			if event.Type == "client_prompt_ended" && callID != "" && body.ID == callID && body.Reason == "timeout" {
				goto expired
			}
		}
	}
expired:
	err = client.Call(ctx, "client.reply", map[string]any{"call_id": callID, "result": map[string]any{"ids": []string{"close"}}}, nil)
	var late *rex.APIError
	if !errors.As(err, &late) || late.Code != "not_found" && late.Code != "cancelled" {
		t.Fatalf("expired close reply was not rejected: %v", err)
	}
	select {
	case err := <-closed:
		var api *rex.APIError
		if !errors.As(err, &api) || api.Code != "cancelled" {
			t.Fatalf("close after timeout: %v", err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if closes.Load() != 0 {
		t.Fatal("expired confirmation sent a permanent close upstream")
	}
}
