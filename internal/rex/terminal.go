package rex

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/http"
	"time"

	"github.com/coder/websocket"
)

const (
	terminalHello        = 0x01
	terminalResume       = 0x02
	terminalWelcome      = 0x81
	terminalReject       = 0x82
	rejectUnknown        = 0x01
	rejectMalformed      = 0x05
	terminalWelcomeBytes = 32
	maxTerminalBytes     = 8 << 20
	upstreamCloseGrace   = 250 * time.Millisecond
)

// Ticket is a single-use credential. Do not log it.
type Ticket [16]byte

func ParseTicket(encoded string) (Ticket, error) {
	var ticket Ticket
	encoding := base64.RawURLEncoding.Strict()
	if len(encoded) != encoding.EncodedLen(len(ticket)) {
		return Ticket{}, errors.New("invalid Rex data ticket")
	}
	n, err := encoding.Decode(ticket[:], []byte(encoded))
	if err != nil || n != len(ticket) {
		return Ticket{}, errors.New("invalid Rex data ticket")
	}
	return ticket, nil
}

func (t Ticket) String() string { return base64.RawURLEncoding.EncodeToString(t[:]) }

func (t Ticket) Hello() [17]byte {
	var hello [17]byte
	hello[0] = terminalHello
	copy(hello[1:], t[:])
	return hello
}

type DataTicket struct {
	Ticket      string `json:"ticket"`
	ExpiresInMS uint32 `json:"expires_in_ms"`
}

// TerminalTicket asks Rex for a fresh data ticket. This control client must
// already be attached to sessionID. A ticket is never tried twice.
func (c *Client) TerminalTicket(ctx context.Context, sessionID, blockID string) (DataTicket, error) {
	var reply DataTicket
	err := c.Call(ctx, "data.connect", map[string]string{
		"session_id": sessionID, "block_id": blockID,
		"data_ref_id": "terminal", "subprotocol": TerminalSubprotocol,
	}, &reply)
	return reply, err
}

type TerminalWelcome struct {
	// ResumeToken is a credential. RexFold does not support resuming it.
	ResumeToken [16]byte
	RetentionMS uint32
	Nonce       uint64
}

type DataReject struct{ Reason byte }

func (e *DataReject) Error() string {
	return fmt.Sprintf("Rex data handshake rejected (reason 0x%02x)", e.Reason)
}

func ParseTerminalWelcome(frame []byte) (TerminalWelcome, error) {
	if len(frame) == 2 && frame[0] == terminalReject {
		return TerminalWelcome{}, &DataReject{Reason: frame[1]}
	}
	if len(frame) != terminalWelcomeBytes || frame[0] != terminalWelcome {
		return TerminalWelcome{}, errors.New("invalid Rex data welcome")
	}
	var welcome TerminalWelcome
	copy(welcome.ResumeToken[:], frame[1:17])
	welcome.RetentionMS = binary.LittleEndian.Uint32(frame[20:24])
	welcome.Nonce = binary.LittleEndian.Uint64(frame[24:32])
	if welcome.Nonce == 0 {
		return TerminalWelcome{}, errors.New("invalid Rex data channel nonce")
	}
	return welcome, nil
}

// TerminalRoute binds one authorized downstream ticket to one upstream stream.
// Lifetime belongs to the route, not the short-lived resolver context. Cancel
// it to close any data sockets for a disconnected or replaced control client.
type TerminalRoute struct {
	Endpoint Endpoint
	Ticket   Ticket
	Lifetime context.Context
}

// TicketResolver authorizes and atomically consumes the downstream ticket.
// Return an error for unknown, expired, or unauthorized tickets. The relay
// does not choose an endpoint, store ticket mappings, or restore old routes.
type TicketResolver func(ctx context.Context, ticket Ticket) (TerminalRoute, error)

// RelayTerminal upgrades an already authorized request and proxies a fresh
// terminal stream. It forwards the upstream welcome unchanged so the client's
// terminal metadata uses the upstream nonce; terminal frames stay opaque.
// A resume always gets the same rejection as an unknown resume credential.
func RelayTerminal(ctx context.Context, w http.ResponseWriter, r *http.Request, resolve TicketResolver) error {
	writer := &terminalResponseWriter{ResponseWriter: w}
	downstream, err := acceptSocket(writer, r, TerminalSubprotocol, 25)
	if err != nil {
		return err
	}
	defer downstream.CloseNow()
	helloCtx, endHello := context.WithTimeout(ctx, handshakeTimeout)
	defer endHello()
	kind, frame, err := downstream.Read(helloCtx)
	if err != nil {
		return err
	}
	if kind == websocket.MessageBinary && len(frame) == 25 && frame[0] == terminalResume {
		return rejectData(helloCtx, downstream, rejectUnknown)
	}
	if kind != websocket.MessageBinary || len(frame) != 17 || frame[0] != terminalHello {
		return rejectData(helloCtx, downstream, rejectMalformed)
	}
	route, err := resolve(helloCtx, Ticket(frame[1:]))
	if err != nil || route.Lifetime == nil || route.Lifetime.Err() != nil {
		return rejectData(helloCtx, downstream, rejectUnknown)
	}
	relayCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(route.Lifetime, cancel)
	defer stop()
	handshakeCtx, endHandshake := context.WithTimeout(relayCtx, handshakeTimeout)
	defer endHandshake()
	upstream, err := route.Endpoint.dial(handshakeCtx, DataPath, TerminalSubprotocol, terminalWelcomeBytes)
	if err != nil {
		return fmt.Errorf("dial Rex terminal: %w", err)
	}
	defer upstream.CloseNow()
	hello := route.Ticket.Hello()
	if err := writeFrame(handshakeCtx, upstream, websocket.MessageBinary, hello[:], len(hello)); err != nil {
		return err
	}
	kind, frame, err = upstream.Read(handshakeCtx)
	if err != nil {
		propagateTerminalClose(handshakeCtx, writer.conn, downstream, err)
		return err
	}
	if kind != websocket.MessageBinary {
		return errors.New("Rex data handshake requires binary frames")
	}
	_, err = ParseTerminalWelcome(frame)
	var reject *DataReject
	if err != nil && !errors.As(err, &reject) {
		return err
	}
	if writeErr := writeFrame(handshakeCtx, downstream, websocket.MessageBinary, frame, terminalWelcomeBytes); writeErr != nil {
		return writeErr
	}
	if err != nil {
		return err
	}
	endHello()
	endHandshake()
	upstream.SetReadLimit(maxTerminalBytes)
	downstream.SetReadLimit(maxTerminalBytes)

	clientDone := make(chan error, 1)
	go func() {
		readErr, writeErr := copyTerminal(relayCtx, upstream, downstream)
		if readErr != nil {
			cancel()
			clientDone <- readErr
			return
		}
		// A write failure can leave upstream's read side open. Give any
		// pending close frame time to arrive before interrupting that read.
		grace := time.AfterFunc(upstreamCloseGrace, func() { upstream.CloseNow() })
		clientDone <- writeErr
		<-relayCtx.Done()
		grace.Stop()
	}()
	upstreamErr, downstreamWriteErr := copyTerminal(relayCtx, downstream, upstream)
	propagateTerminalClose(relayCtx, writer.conn, downstream, upstreamErr)
	cancel()
	clientErr := <-clientDone
	if isRoutineClose(upstreamErr) || isRoutineClose(clientErr) {
		return nil
	}
	if downstreamWriteErr != nil {
		return downstreamWriteErr
	}
	if errors.Is(upstreamErr, context.Canceled) {
		return clientErr
	}
	return upstreamErr
}

func isRoutineClose(err error) bool {
	code := websocket.CloseStatus(err)
	return code == websocket.StatusNormalClosure || code == websocket.StatusGoingAway
}

// Capture the underlying socket so route revocation can interrupt a close
// handshake. websocket.CloseNow waits if websocket.Close has already started.
type terminalResponseWriter struct {
	http.ResponseWriter
	conn net.Conn
}

func (w *terminalResponseWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, buffers, err := http.NewResponseController(w.ResponseWriter).Hijack()
	w.conn = conn
	return conn, buffers, err
}

func propagateTerminalClose(ctx context.Context, conn net.Conn, dst *websocket.Conn, err error) {
	var closeErr websocket.CloseError
	if errors.As(err, &closeErr) {
		if encrypted, ok := conn.(*tls.Conn); ok {
			// On revocation, skip TLS close_notify: sending it could block
			// on the same peer whose WebSocket close is being interrupted.
			conn = encrypted.NetConn()
		}
		stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
		defer stop()
		_ = dst.Close(closeErr.Code, closeErr.Reason)
	}
}

func rejectData(ctx context.Context, c *websocket.Conn, reason byte) error {
	if err := writeFrame(ctx, c, websocket.MessageBinary, []byte{terminalReject, reason}, 2); err != nil {
		return err
	}
	return &DataReject{Reason: reason}
}

func copyTerminal(ctx context.Context, dst, src *websocket.Conn) (readErr, writeErr error) {
	for {
		kind, frame, err := src.Read(ctx)
		if err != nil {
			return err, nil
		}
		if kind != websocket.MessageBinary {
			return errors.New("Rex terminal requires binary data frames"), nil
		}
		if err := writeFrame(ctx, dst, kind, frame, maxTerminalBytes); err != nil {
			return nil, err
		}
	}
}
