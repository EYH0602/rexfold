package rex

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"runtime"
	"slices"
	"strconv"
	"sync"

	"github.com/coder/websocket"
)

const (
	maxPendingCalls = 256
	maxQueuedEvents = 32
)

var (
	ErrClosed       = errors.New("Rex control client closed")
	ErrEventBacklog = errors.New("Rex event consumer fell behind; reconnect for a fresh view")
)

// Client is a single upstream control connection. Calls are safe to run
// concurrently. Disconnects fail active calls; the client never retries.
type Client struct {
	conn     *websocket.Conn
	welcome  Welcome
	limit    int
	writer   chan struct{}
	events   chan Message
	done     chan struct{}
	stopOnce sync.Once
	err      error // published by closing done

	mu      sync.Mutex
	lastID  uint64
	pending map[string]chan Message
}

// Dial connects to a configured Rex endpoint. ctx controls the handshake only.
func Dial(ctx context.Context, endpoint string) (*Client, error) {
	e, err := ParseEndpoint(endpoint)
	if err != nil {
		return nil, err
	}
	return e.Dial(ctx)
}

func (e Endpoint) Dial(ctx context.Context) (*Client, error) {
	ctx, cancel := context.WithTimeout(ctx, handshakeTimeout)
	defer cancel()
	conn, err := e.dial(ctx, ControlPath, ControlSubprotocol, MaxControlBytes)
	if err != nil {
		return nil, fmt.Errorf("dial Rex control: %w", err)
	}
	platform := runtime.GOOS
	if platform == "darwin" {
		platform = "macos"
	}
	hello := Hello{
		Type: "hello", APIRevision: MaxRevision, APIMinRevision: MinRevision,
		Client: ClientInfo{Kind: "other", Name: "RexFold", Platform: platform},
	}
	var welcome Welcome
	if err = writeJSON(ctx, conn, hello, maxHelloBytes); err == nil {
		err = readJSON(ctx, conn, &welcome)
	}
	if err == nil && (welcome.Type != "welcome" || welcome.Protocol != ControlSubprotocol ||
		welcome.APIRevision < MinRevision || welcome.APIRevision > MaxRevision ||
		welcome.Client.ID == "" || welcome.Limits.MaxMessageBytes <= 0) {
		err = errors.New("invalid or incompatible Rex control welcome")
	}
	if err != nil {
		conn.CloseNow()
		return nil, fmt.Errorf("Rex control handshake: %w", err)
	}
	limit := min(welcome.Limits.MaxMessageBytes, MaxControlBytes)
	conn.SetReadLimit(int64(limit))
	client := &Client{
		conn: conn, welcome: welcome, limit: limit, writer: make(chan struct{}, 1),
		events: make(chan Message, maxQueuedEvents), done: make(chan struct{}),
		pending: make(map[string]chan Message),
	}
	go client.readLoop()
	return client, nil
}

func (c *Client) Welcome() Welcome {
	welcome := c.welcome
	welcome.Features = slices.Clone(welcome.Features)
	return welcome
}

// Events returns events in wire order. If the consumer falls behind, the client
// disconnects instead of dropping events or blocking replies.
func (c *Client) Events() <-chan Message { return c.events }

// Done closes on disconnect; Err then reports the cause.
func (c *Client) Done() <-chan struct{} { return c.done }

func (c *Client) Err() error {
	select {
	case <-c.done:
		return c.err
	default:
		return nil
	}
}

func (c *Client) Close() { c.stop(ErrClosed) }

// Call marshals args and decodes the reply into out, or ignores the result if
// out is nil. After a transport or context error, the server may already have
// executed the request. Do not retry mutations automatically.
func (c *Client) Call(ctx context.Context, method string, args, out any) error {
	reply, err := c.CallRaw(ctx, method, args)
	if err != nil || out == nil {
		return err
	}
	payload := reply.Payload
	if len(payload) == 0 || bytes.Equal(payload, []byte("null")) {
		payload = []byte("{}")
	}
	if err := json.Unmarshal(payload, out); err != nil {
		return fmt.Errorf("decode %s response: %w", method, err)
	}
	return nil
}

// CallRaw returns the reply envelope, including its sequence, even for a Rex
// API error. Reads are never blocked by callbacks or a particular request.
func (c *Client) CallRaw(ctx context.Context, method string, args any) (Message, error) {
	if method == "" {
		return Message{}, errors.New("Rex method is empty")
	}
	if err := ctx.Err(); err != nil {
		return Message{}, err
	}
	if err := c.Err(); err != nil {
		return Message{}, err
	}
	replies := make(chan Message, 1)
	c.mu.Lock()
	if len(c.pending) >= maxPendingCalls {
		c.mu.Unlock()
		return Message{}, errors.New("too many pending Rex calls")
	}
	c.lastID++
	id := strconv.FormatUint(c.lastID, 10)
	c.pending[id] = replies
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}()
	data, err := json.Marshal(struct {
		Type    string `json:"type"`
		ID      string `json:"id"`
		Method  string `json:"method"`
		Payload any    `json:"payload,omitempty"`
	}{Type: "request", ID: id, Method: method, Payload: args})
	if err != nil {
		return Message{}, fmt.Errorf("encode %s request: %w", method, err)
	}
	if len(data) > c.limit {
		return Message{}, fmt.Errorf("Rex request exceeds %d bytes", c.limit)
	}
	if err := c.send(ctx, data); err != nil {
		return Message{}, fmt.Errorf("write %s request: %w", method, err)
	}
	select {
	case reply := <-replies:
		return reply, responseError(method, reply)
	case <-c.done:
		// Prefer an already received reply to a subsequent disconnect.
		select {
		case reply := <-replies:
			return reply, responseError(method, reply)
		default:
			return Message{}, c.err
		}
	case <-ctx.Done():
		return Message{}, ctx.Err()
	}
}

func responseError(method string, reply Message) error {
	if reply.Error != nil {
		return fmt.Errorf("%s: %w", method, reply.Error)
	}
	return nil
}

func (c *Client) send(ctx context.Context, data []byte) error {
	select {
	case c.writer <- struct{}{}:
		defer func() { <-c.writer }()
	case <-c.done:
		return c.err
	case <-ctx.Done():
		return ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := c.Err(); err != nil {
		return err
	}
	if err := writeFrame(ctx, c.conn, websocket.MessageText, data, c.limit); err != nil {
		c.stop(err)
		return err
	}
	return nil
}

func (c *Client) stop(err error) {
	c.stopOnce.Do(func() {
		c.err = err
		close(c.done)
		c.conn.CloseNow()
	})
}

func (c *Client) readLoop() {
	defer close(c.events)
	ctx := context.Background()
	for {
		var msg Message
		if err := readJSON(ctx, c.conn, &msg); err != nil {
			c.stop(fmt.Errorf("read Rex control: %w", err))
			return
		}
		switch msg.Type {
		case "response", "error":
			if msg.ID == "" || (msg.Type == "error" && msg.Error == nil) {
				c.stop(errors.New("invalid Rex response envelope"))
				return
			}
			c.mu.Lock()
			reply := c.pending[msg.ID]
			if reply != nil {
				reply <- msg
				delete(c.pending, msg.ID)
			}
			c.mu.Unlock()
		case "event":
			select {
			case c.events <- msg:
			default:
				c.stop(ErrEventBacklog)
				return
			}
		default:
			c.stop(errors.New("unexpected Rex control message type"))
			return
		}
	}
}
