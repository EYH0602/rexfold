package rex

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestTerminalRelayPreservesFramesAndRevokesRoute(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	lifetime, revoke := context.WithCancel(ctx)
	defer revoke()
	upTicket, localTicket := Ticket{9}, Ticket{1}
	upHello := upTicket.Hello()
	var rawWelcome [32]byte
	copy(rawWelcome[:20], []byte{0x81, 4, 5, 6, 7, 8, 0, 1, 2, 3, 4, 5, 9, 7, 2, 3, 5, 8, 9, 2})
	binary.LittleEndian.PutUint32(rawWelcome[20:24], 12_000)
	binary.LittleEndian.PutUint64(rawWelcome[24:32], 42)
	// Keep terminal control sequences and raw traffic in separate WebSocket
	// messages, including an APC prefix cut at an arbitrary message boundary.
	frames := [][]byte{{0, 1, 0xff}, []byte("\x1b_rex"), []byte("1;42;{\"type\":\"resize\"}\x1b\\")}
	upstreamDone := make(chan error, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamDone <- func() error {
			if r.URL.Path != DataPath {
				return fmt.Errorf("wrong upstream path: %s", r.URL.Path)
			}
			ws, err := acceptSocket(w, r, TerminalSubprotocol, maxTerminalBytes)
			if err != nil {
				return err
			}
			defer ws.CloseNow()
			kind, hello, err := ws.Read(ctx)
			if err != nil {
				return err
			}
			if kind != websocket.MessageBinary || !bytes.Equal(hello, upHello[:]) {
				return errors.New("relay did not use the routed upstream ticket")
			}
			if err := ws.Write(ctx, websocket.MessageBinary, rawWelcome[:]); err != nil {
				return err
			}
			for _, want := range frames {
				kind, got, err := ws.Read(ctx)
				if err != nil {
					return err
				}
				if kind != websocket.MessageBinary || !bytes.Equal(want, got) {
					return errors.New("relay changed or reordered a downstream frame")
				}
				if err := ws.Write(ctx, kind, got); err != nil {
					return err
				}
			}
			_, _, err = ws.Read(ctx)
			if err == nil || ctx.Err() != nil {
				return errors.New("upstream did not close promptly on route revocation")
			}
			return nil
		}()
	}))
	defer upstream.Close()
	upEndpoint, _ := ParseEndpoint(upstream.URL)
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = RelayTerminal(ctx, w, r, func(_ context.Context, ticket Ticket) (TerminalRoute, error) {
			if n := calls.Add(1); n != 1 || ticket != localTicket {
				return TerminalRoute{}, errors.New("unknown or consumed ticket")
			}
			return TerminalRoute{Endpoint: upEndpoint, Ticket: upTicket, Lifetime: lifetime}, nil
		})
	}))
	defer server.Close()
	endpoint, _ := ParseEndpoint(server.URL)
	connect := func(hello []byte) (*websocket.Conn, []byte) {
		t.Helper()
		ws, err := endpoint.dial(ctx, DataPath, TerminalSubprotocol, maxTerminalBytes)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ws.CloseNow() })
		if err := ws.Write(ctx, websocket.MessageBinary, hello); err != nil {
			t.Fatal(err)
		}
		kind, reply, err := ws.Read(ctx)
		if err != nil || kind != websocket.MessageBinary {
			t.Fatalf("terminal handshake: %v", err)
		}
		return ws, reply
	}
	invalidResume := make([]byte, 25)
	invalidResume[0] = 0x02
	_, reply := connect(invalidResume)
	if _, err := ParseTerminalWelcome(reply); !isDataReject(err, 0x01) {
		t.Fatalf("resume did not get unknown-token rejection: %x, %v", reply, err)
	}
	_, reply = connect([]byte{0x01, 0x02})
	if _, err := ParseTerminalWelcome(reply); !isDataReject(err, 0x05) {
		t.Fatalf("invalid HELLO was not rejected: %x, %v", reply, err)
	}
	localHello := localTicket.Hello()
	ws, reply := connect(localHello[:])
	if !bytes.Equal(reply, rawWelcome[:]) {
		t.Fatalf("relay changed terminal WELCOME: got %x", reply)
	}
	_, reply = connect(localHello[:])
	if _, err := ParseTerminalWelcome(reply); !isDataReject(err, 0x01) {
		t.Fatalf("a single-use route was accepted again: %x, %v", reply, err)
	}
	for _, want := range frames {
		if err := ws.Write(ctx, websocket.MessageBinary, want); err != nil {
			t.Fatal(err)
		}
		kind, got, err := ws.Read(ctx)
		if err != nil || kind != websocket.MessageBinary || !bytes.Equal(got, want) {
			t.Fatalf("relay changed or reordered raw terminal frame: expected %x, got %x: %v", want, got, err)
		}
	}
	revoke()
	select {
	case err := <-upstreamDone:
		if err != nil {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if _, _, err := ws.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatal("revoked route remained open downstream")
	}
}

func TestTerminalRelayPreservesUpstreamClose(t *testing.T) {
	for _, stage := range []string{"during-handshake", "after-output"} {
		t.Run(stage, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			const closeCode websocket.StatusCode = 4000
			const closeReason = "terminal pane closed"
			const lastOutput = "last terminal output"
			closed := make(chan error, 1)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				closed <- func() error {
					ws, err := acceptSocket(w, r, TerminalSubprotocol, maxTerminalBytes)
					if err != nil {
						return err
					}
					defer ws.CloseNow()
					if _, _, err := ws.Read(ctx); err != nil {
						return err
					}
					if stage == "after-output" {
						var welcome [32]byte
						welcome[0], welcome[24] = 0x81, 42
						if err := ws.Write(ctx, websocket.MessageBinary, welcome[:]); err != nil {
							return err
						}
						if err := ws.Write(ctx, websocket.MessageBinary, []byte(lastOutput)); err != nil {
							return err
						}
					}
					return ws.Close(closeCode, closeReason)
				}()
			}))
			defer upstream.Close()
			upEndpoint, _ := ParseEndpoint(upstream.URL)
			store := NewTicketStore(1)
			ticket := issueFixtureTicket(t, store, TerminalRoute{
				Endpoint: upEndpoint, Ticket: Ticket{1}, Lifetime: ctx,
			}, time.Now().Add(time.Minute))
			relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_ = RelayTerminal(ctx, w, r, store.Consume)
			}))
			defer relay.Close()
			endpoint, _ := ParseEndpoint(relay.URL)
			ws, err := endpoint.dial(ctx, DataPath, TerminalSubprotocol, maxTerminalBytes)
			if err != nil {
				t.Fatal(err)
			}
			defer ws.CloseNow()
			hello := ticket.Hello()
			if err := ws.Write(ctx, websocket.MessageBinary, hello[:]); err != nil {
				t.Fatal(err)
			}
			if stage == "after-output" {
				_, welcome, err := ws.Read(ctx)
				if err != nil {
					t.Fatal(err)
				}
				if _, err := ParseTerminalWelcome(welcome); err != nil {
					t.Fatal(err)
				}
				kind, frame, err := ws.Read(ctx)
				if err != nil || kind != websocket.MessageBinary || string(frame) != lastOutput {
					t.Fatalf("missing ordered terminal output before close: %q: %v", frame, err)
				}
			}
			_, _, err = ws.Read(ctx)
			var status websocket.CloseError
			if !errors.As(err, &status) || status.Code != closeCode || status.Reason != closeReason {
				t.Fatalf("downstream did not receive upstream terminal close status and reason: %v", err)
			}
			select {
			case err := <-closed:
				if err != nil {
					t.Fatal(err)
				}
			case <-ctx.Done():
				t.Fatal(ctx.Err())
			}
		})
	}
}

func TestTerminalRelayRevokesUnacknowledgedClose(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	lifetime, revoke := context.WithCancel(t.Context())
	defer revoke()
	const reason = "terminal pane closed before welcome"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := acceptSocket(w, r, TerminalSubprotocol, maxTerminalBytes)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		if _, _, err := ws.Read(ctx); err == nil {
			_ = ws.Close(4000, reason)
		}
	}))
	defer upstream.Close()
	upEndpoint, _ := ParseEndpoint(upstream.URL)
	store := NewTicketStore(1)
	ticket := issueFixtureTicket(t, store, TerminalRoute{
		Endpoint: upEndpoint, Ticket: Ticket{1}, Lifetime: lifetime,
	}, time.Now().Add(time.Minute))
	relayDone := make(chan struct{})
	relay := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer close(relayDone)
		// Keep the handler alive independently of the test client's read
		// deadline: only revoking the route should end this close wait.
		_ = RelayTerminal(r.Context(), w, r, store.Consume)
	}))
	defer relay.Close()

	// Use a raw WebSocket peer here: coder/websocket would auto-ack CLOSE.
	addr := relay.Listener.Addr().String()
	config := relay.Client().Transport.(*http.Transport).TLSClientConfig
	raw, err := (&tls.Dialer{Config: config}).DialContext(ctx, "tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	deadline, _ := ctx.Deadline()
	if err := raw.SetDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	if _, err := fmt.Fprintf(raw, "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Protocol: %s\r\n\r\n", DataPath, addr, TerminalSubprotocol); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(raw)
	res, err := http.ReadResponse(reader, nil)
	if err != nil {
		t.Fatal(err)
	}
	if res.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("expected WebSocket upgrade, got %s", res.Status)
	}
	// A binary HELLO with a four-byte all-zero mask.
	hello := ticket.Hello()
	input := append([]byte{0x82, 0x80 | byte(len(hello)), 0, 0, 0, 0}, hello[:]...)
	if _, err := raw.Write(input); err != nil {
		t.Fatal(err)
	}
	closeFrame := make([]byte, 4+len(reason))
	if _, err := io.ReadFull(reader, closeFrame); err != nil {
		t.Fatal(err)
	}
	if closeFrame[0] != 0x88 || int(closeFrame[1]) != 2+len(reason) ||
		binary.BigEndian.Uint16(closeFrame[2:4]) != 4000 || string(closeFrame[4:]) != reason {
		t.Fatalf("relay did not send the upstream close: %x", closeFrame)
	}
	revoke()
	waitSignal(t, ctx, relayDone)
	if _, err := reader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("downstream was not closed after route revocation: %v", err)
	}
}

func TestTerminalRelayClosesAfterUpstreamWriteHalfClose(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := acceptSocket(w, r, TerminalSubprotocol, maxTerminalBytes)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		if _, _, err := ws.Read(ctx); err != nil {
			return
		}
		var welcome [32]byte
		welcome[0], welcome[24] = 0x81, 42
		if err := ws.Write(ctx, websocket.MessageBinary, welcome[:]); err != nil {
			return
		}
		// Leave the source's write side open and idle even after receiving EOF.
		<-ctx.Done()
	}))
	defer func() {
		cancel()
		upstream.Close()
	}()
	upEndpoint, _ := ParseEndpoint(upstream.URL)
	raw := make(chan *net.TCPConn, 1)
	transport := directTransport("")
	dial := transport.DialContext
	transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := dial(ctx, network, address)
		if err == nil && address == upstream.Listener.Addr().String() {
			raw <- conn.(*net.TCPConn)
		}
		return conn, err
	}
	original := networkClient
	networkClient = directClient(transport)
	defer func() { networkClient = original }()

	store := NewTicketStore(1)
	ticket := issueFixtureTicket(t, store, TerminalRoute{
		Endpoint: upEndpoint, Ticket: Ticket{1}, Lifetime: ctx,
	}, time.Now().Add(time.Minute))
	relayDone := make(chan struct{})
	relay := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer close(relayDone)
		_ = RelayTerminal(ctx, w, r, store.Consume)
	}))
	defer relay.Close()
	deadline, stop := context.WithTimeout(t.Context(), 2*time.Second)
	defer stop()
	endpoint, _ := ParseEndpoint(relay.URL)
	ws, err := endpoint.dial(deadline, DataPath, TerminalSubprotocol, maxTerminalBytes)
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	hello := ticket.Hello()
	if err := ws.Write(deadline, websocket.MessageBinary, hello[:]); err != nil {
		t.Fatal(err)
	}
	if _, frame, err := ws.Read(deadline); err != nil {
		t.Fatal(err)
	} else if _, err := ParseTerminalWelcome(frame); err != nil {
		t.Fatal(err)
	}

	// Half-close the relay's actual TCP socket so its next write fails while
	// its upstream read remains blocked. The other TCP direction is still live.
	if err := (<-raw).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if err := ws.Write(deadline, websocket.MessageBinary, []byte("terminal input")); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ws.Read(deadline); err == nil || deadline.Err() != nil {
		t.Fatalf("relay left the downstream socket open while upstream was stalled: %v", err)
	}
	waitSignal(t, deadline, relayDone)
}

func isDataReject(err error, reason byte) bool {
	var reject *DataReject
	return errors.As(err, &reject) && reject.Reason == reason
}
