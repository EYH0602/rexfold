package rex

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestEndpointValidation(t *testing.T) {
	for _, endpoint := range []string{
		"unix:///tmp/rex.sock", "unix:///tmp/with%20space", "http://rex.example:8080/",
		"https://rex.example", "ws://127.0.0.1:8080", "wss://[::1]:8443",
	} {
		if _, err := ParseEndpoint(endpoint); err != nil {
			t.Errorf("rejected %q: %v", endpoint, err)
		}
	}
	for _, endpoint := range []string{
		"/tmp/rex.sock", "unix://remote/rex.sock", "unix:relative", "unix:/absolute", "unix:///", "unix:///tmp/%00",
		"ssh://rex.example", "https://", "ws:rex.example", "https://rex.example/api", "https://rex.example/%2f",
		"https://user:secret@rex.example", "https://rex.example?secret=true", "ws://rex.example?", "http://rex.example#",
		"ws://rex.example:", "https://rex.example:65536", "https://rex.example:0", "ws://::1",
		"http://localhost]", "http://local[host", "http://[::1%25zone]]",
	} {
		if _, err := ParseEndpoint(endpoint); err == nil || strings.Contains(err.Error(), "secret") {
			t.Errorf("invalid endpoint %q: %v", endpoint, err)
		}
	}
}

func TestDownstreamSelectsExactWebSocketSubprotocol(t *testing.T) {
	for _, protocol := range []string{ControlSubprotocol, TerminalSubprotocol} {
		t.Run(protocol, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
			defer cancel()
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := acceptSocket(w, r, protocol, maxHelloBytes)
				if err == nil {
					conn.CloseNow()
				}
			}))
			defer server.Close()
			upper := strings.ToUpper(protocol)
			ws, _, err := websocket.Dial(ctx, server.URL, &websocket.DialOptions{
				Subprotocols: []string{upper, "unrelated", protocol},
			})
			if err != nil {
				t.Fatal(err)
			}
			ws.CloseNow()
			if got := ws.Subprotocol(); got != protocol {
				t.Fatalf("negotiated %q, want exact Rex protocol %q", got, protocol)
			}
			if ws, _, err := websocket.Dial(ctx, server.URL, &websocket.DialOptions{
				Subprotocols: []string{upper},
			}); err == nil {
				ws.CloseNow()
				t.Fatalf("accepted uppercase-only subprotocol %q", upper)
			}
		})
	}
}

func TestEndpointDoesNotRedirectOrUseProxy(t *testing.T) {
	var visited atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		visited.Add(1)
		w.WriteHeader(http.StatusBadRequest)
	}))
	defer target.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL+ControlPath, http.StatusTemporaryRedirect)
	}))
	defer redirect.Close()
	t.Setenv("HTTP_PROXY", target.URL)
	t.Setenv("NO_PROXY", "")
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if c, err := Dial(ctx, redirect.URL); err == nil {
		c.Close()
		t.Fatal("upstream HTTP redirect was accepted")
	}
	if c, err := Dial(ctx, "http://rexfold-proxy-test.invalid"); err == nil {
		c.Close()
		t.Fatal("reserved test origin accepted a WebSocket connection")
	}
	if visited.Load() != 0 {
		t.Fatal("an unconfigured origin received an upgrade request")
	}
}

func TestDownstreamNegotiation(t *testing.T) {
	for _, tc := range []struct {
		low, high, expected int
		token               string
	}{
		{17, 17, 17, ""}, {18, 18, 18, ""}, {19, 19, 19, ""},
		{17, 20, 19, "AAECAwQFBgcICQoLDA0ODw"}, {0, 16, 0, ""}, {20, 22, 0, "AAECAwQFBgcICQoLDA0ODw"},
	} {
		t.Run(fmt.Sprintf("%d-to-%d", tc.low, tc.high), func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
			defer cancel()
			negotiated := make(chan int, 1)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				c, _, err := AcceptControl(ctx, w, r, "client:fixture", []string{"fixture"})
				if err != nil {
					negotiated <- 0
					return
				}
				defer c.Close()
				negotiated <- c.Revision()
			}))
			defer server.Close()
			e, _ := ParseEndpoint(server.URL)
			ws, err := e.dial(ctx, ControlPath, ControlSubprotocol, MaxControlBytes)
			if err != nil {
				t.Fatal(err)
			}
			defer ws.CloseNow()
			hello := Hello{Type: "hello", APIMinRevision: tc.low, APIRevision: tc.high, ReconnectToken: tc.token}
			if err := writeJSON(ctx, ws, hello, maxHelloBytes); err != nil {
				t.Fatal(err)
			}
			var welcome struct {
				APIRevision int `json:"api_revision"`
				Client      struct {
					ID             string  `json:"id"`
					ReconnectToken *string `json:"reconnect_token"`
					Resumed        *bool   `json:"resumed"`
				} `json:"client"`
			}
			err = readJSON(ctx, ws, &welcome)
			if tc.expected == 0 {
				if err == nil {
					t.Fatal("unsupported revision received a welcome")
				}
				return
			}
			if err != nil || welcome.APIRevision != tc.expected || welcome.Client.ID != "client:fixture" {
				t.Fatalf("valid range received revision %d, client %s: %v", welcome.APIRevision, welcome.Client.ID, err)
			}
			if token := welcome.Client.ReconnectToken; token == nil || *token == tc.token {
				t.Fatal("downstream welcome must issue a fresh reconnect_token")
			} else if _, err := ParseTicket(*token); err != nil {
				t.Fatalf("invalid fresh reconnect token: %v", err)
			}
			if resumed := welcome.Client.Resumed; resumed == nil || *resumed {
				t.Fatal("offered reconnect tokens must not restore old control identities")
			}
			if got := <-negotiated; got != tc.expected {
				t.Fatalf("accepted control uses revision %d, client negotiated %d", got, tc.expected)
			}
		})
	}
}

func TestControlConcurrentRepliesAndCancellation(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	slowSeen := make(chan struct{})
	mutationSeen := make(chan struct{})
	serverDone := make(chan error, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		serverDone <- func() error {
			c, _, err := AcceptControl(ctx, w, r, "client:fixture", nil)
			if err != nil {
				return err
			}
			defer c.Close()
			want := func(method string) (string, error) {
				request, err := c.Read(ctx)
				if err == nil && request.Method != method {
					err = fmt.Errorf("got %s; expected %s", request.Method, method)
				}
				return request.ID, err
			}
			slow, err := want("slow")
			if err != nil {
				return err
			}
			close(slowSeen)
			if err := c.Write(ctx, Message{Type: "event", Seq: 1, Payload: json.RawMessage(`{"type":"session_event"}`)}); err != nil {
				return err
			}
			fast, err := want("fast")
			if err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: fast, Seq: 1, Payload: json.RawMessage(`"fast result"`)}); err != nil {
				return err
			}
			gate, err := want("permit-slow-response")
			if err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: slow, Error: &APIError{Code: "conflict", Status: 409, Message: "already in use"}}); err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: gate}); err != nil {
				return err
			}
			mutation, err := want("mutation")
			if err != nil {
				return err
			}
			close(mutationSeen)
			barrier, err := want("barrier")
			if err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: barrier}); err != nil {
				return err
			}
			after, err := want("after-cancel")
			if err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: mutation, Payload: json.RawMessage(`"late"`)}); err != nil {
				return err
			}
			if err := c.Write(ctx, Message{Type: "response", ID: after, Payload: json.RawMessage(`"current"`)}); err != nil {
				return err
			}
			// Close with this call pending, without returning a response.
			_, err = want("disconnect")
			return err
		}()
	}))
	defer server.Close()
	client, err := Dial(ctx, strings.Replace(server.URL, "http:", "ws:", 1))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	slowResult := make(chan error, 1)
	go func() { slowResult <- client.Call(ctx, "slow", nil, nil) }()
	waitSignal(t, ctx, slowSeen)
	fast, err := client.CallRaw(ctx, "fast", nil)
	if err != nil || string(fast.Payload) != `"fast result"` || fast.Seq != 1 {
		t.Fatalf("later call did not receive its reply first: %+v: %v", fast, err)
	}
	select {
	case event := <-client.Events():
		if event.Seq != 1 || string(event.Payload) != `{"type":"session_event"}` {
			t.Fatalf("event was not preserved: %+v", event)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if err := client.Call(ctx, "permit-slow-response", nil, nil); err != nil {
		t.Fatal(err)
	}
	var api *APIError
	select {
	case err := <-slowResult:
		if !errors.As(err, &api) || api.Code != "conflict" || api.Status != 409 || api.Message != "already in use" {
			t.Fatalf("out-of-order API error did not reach slow caller: %v", err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	mutationCtx, endMutation := context.WithCancel(ctx)
	defer endMutation()
	mutationResult := make(chan error, 1)
	go func() { mutationResult <- client.Call(mutationCtx, "mutation", nil, nil) }()
	waitSignal(t, ctx, mutationSeen)
	// Prove the mutation finished writing before cancelling its reply wait.
	if err := client.Call(ctx, "barrier", nil, nil); err != nil {
		t.Fatal(err)
	}
	endMutation()
	if err := <-mutationResult; !errors.Is(err, context.Canceled) {
		t.Fatalf("mutation did not report cancellation: %v", err)
	}
	var current string
	if err := client.Call(ctx, "after-cancel", nil, &current); err != nil || current != "current" {
		t.Fatalf("late response crossed calls or disconnected the client: %s: %v", current, err)
	}
	if err := client.Call(ctx, "disconnect", nil, nil); err == nil || client.Err() == nil {
		t.Fatalf("disconnect did not fail the pending caller: %v", err)
	}
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
}

func TestControlDisconnectsOnUndrainedEvents(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, _, err := AcceptControl(ctx, w, r, "client:fixture", nil)
		if err != nil {
			return
		}
		defer c.Close()
		for n := 1; n <= maxQueuedEvents+1; n++ {
			if err := c.Write(ctx, Message{Type: "event", Seq: uint64(n), Payload: json.RawMessage(`{"type":"session_event"}`)}); err != nil {
				return
			}
		}
		_, _ = c.Read(ctx)
	}))
	defer server.Close()
	c, err := Dial(ctx, server.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	waitSignal(t, ctx, c.Done())
	if !errors.Is(c.Err(), ErrEventBacklog) {
		t.Fatalf("overflow did not request a fresh control view: %v", c.Err())
	}
}

func TestControlRejectsUnnegotiatedProtocolAndHonorsLimit(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		var hello Hello
		if err := readJSON(ctx, conn, &hello); err != nil {
			return
		}
		_ = writeJSON(ctx, conn, Welcome{Type: "welcome", Protocol: ControlSubprotocol, APIRevision: 18,
			Client: WelcomeClient{ID: "client:no-protocol"}, Limits: Limits{MaxMessageBytes: 128}}, MaxControlBytes)
	}))
	defer server.Close()
	if c, err := Dial(ctx, server.URL); err == nil {
		c.Close()
		t.Fatal("accepted control socket without a protocol")
	}
	limited := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := acceptSocket(w, r, ControlSubprotocol, maxHelloBytes)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		var hello Hello
		if err := readJSON(ctx, conn, &hello); err != nil {
			return
		}
		if err := writeJSON(ctx, conn, Welcome{Type: "welcome", Protocol: ControlSubprotocol, APIRevision: 18,
			Client: WelcomeClient{ID: "client:limited"}, Limits: Limits{MaxMessageBytes: 128}}, MaxControlBytes); err != nil {
			return
		}
		var request Message
		if err := readJSON(ctx, conn, &request); err != nil {
			return
		}
		if request.Method == "fits" {
			_ = writeJSON(ctx, conn, Message{Type: "response", ID: request.ID, Payload: json.RawMessage(`"ok"`)}, 128)
		}
	}))
	defer limited.Close()
	c, err := Dial(ctx, limited.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := c.Call(ctx, "too-large", strings.Repeat("x", 128), nil); err == nil {
		t.Fatal("accepted a request larger than the advertised limit")
	}
	var result string
	if err := c.Call(ctx, "fits", nil, &result); err != nil || result != "ok" {
		t.Fatalf("oversize request was forwarded or damaged the connection: %s: %v", result, err)
	}
}

func waitSignal(t *testing.T, ctx context.Context, ch <-chan struct{}) {
	t.Helper()
	select {
	case <-ch:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
}
