package relay

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestOwnershipCleanupIsIndependentPerSource(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	const claimant = "client:departing"
	var fixture = func(reply <-chan struct{}) (*source, <-chan rex.Message) {
		t.Helper()
		seen := make(chan rex.Message, 1)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			control, _, err := rex.AcceptControl(r.Context(), w, r, "client:source", nil)
			if err != nil {
				return
			}
			defer control.Close()
			request, err := control.Read(ctx)
			if err != nil {
				return
			}
			seen <- request
			select {
			case <-ctx.Done():
				return
			case <-reply:
				_ = control.Write(ctx, rex.Message{Type: "response", ID: request.ID, Payload: encode(struct{}{})})
			}
			_, _ = control.Read(ctx)
		}))
		t.Cleanup(server.Close)
		c, err := rex.Dial(ctx, server.URL)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(c.Close)
		g := &generation{client: c, lifetime: ctx, claims: map[string]claim{"block:fixture": {peer: claimant}}}
		return &source{key: config.SourceKey{Address: server.URL, SessionID: config.NewID("session:")}, epoch: g}, seen
	}
	acknowledge := make(chan struct{})
	fast, fastRequest := fixture(acknowledge)
	slow, slowRequest := fixture(nil)
	s := &Service{ctx: ctx, sources: map[config.SourceKey]*source{fast.key: fast, slow.key: slow}}
	finished := make(chan struct{})
	go func() { s.releasePeer(claimant, ""); close(finished) }()
	// Neither fixture responds before both requests reach the wire. A serial
	// cleanup times one of them out before it can send to the other source.
	parallel, stop := context.WithTimeout(ctx, 750*time.Millisecond)
	defer stop()
	for _, requests := range []<-chan rex.Message{fastRequest, slowRequest} {
		select {
		case request := <-requests:
			if request.Method != "session.disown_block" {
				t.Fatalf("unexpected cleanup request: %+v", request)
			}
		case <-parallel.Done():
			t.Fatal("one upstream blocked cleanup RPCs to the other")
		}
	}
	close(acknowledge)
	select {
	case <-finished:
	case <-ctx.Done():
		t.Fatal("the non-responding upstream did not time out")
	}
	if !fast.epoch.live() || slow.epoch.live() {
		t.Fatal("timing out disown should revoke only the unresponsive source connection")
	}
}
