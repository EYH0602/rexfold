package rex

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"

	"github.com/coder/websocket"
)

const (
	MinRevision     = 17
	MaxRevision     = 19
	MaxControlBytes = 1 << 20
	maxHelloBytes   = 511
)

// Message is the shared Rex request, response, and event envelope. Event names
// are inside Payload; Seq must be preserved when interpreting snapshot replies.
type Message struct {
	Type    string          `json:"type"`
	ID      string          `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Seq     uint64          `json:"seq,omitempty"`
	Payload json.RawMessage `json:"payload,omitempty"`
	Error   *APIError       `json:"error,omitempty"`
}

// APIError is a failure returned by Rex, distinct from a transport error.
type APIError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	Status  int    `json:"status"`
}

func (e *APIError) Error() string {
	if e.Message == "" {
		return e.Code
	}
	return e.Code + ": " + e.Message
}

type ClientInfo struct {
	Kind     string `json:"kind,omitempty"`
	Name     string `json:"name,omitempty"`
	Platform string `json:"platform,omitempty"`
	Version  string `json:"version,omitempty"`
	Label    string `json:"label,omitempty"`
}

type Hello struct {
	Type           string     `json:"type"`
	APIRevision    int        `json:"api_revision"`
	APIMinRevision int        `json:"api_min_revision"`
	Client         ClientInfo `json:"client"`
	ReconnectToken string     `json:"reconnect_token,omitempty"`
}

type WelcomeClient struct {
	ID string `json:"id"`
	// Control peers get an opaque token for wire compatibility. RexFold never
	// uses it to resume a connection or authenticate a client.
	ReconnectToken string `json:"reconnect_token"`
	Resumed        bool   `json:"resumed"`
}

type Limits struct {
	MaxMessageBytes int `json:"max_message_bytes"`
}

type Welcome struct {
	Type              string        `json:"type"`
	Protocol          string        `json:"protocol"`
	APIRevision       int           `json:"api_revision"`
	APIServerRevision int           `json:"api_server_revision"`
	APIMinRevision    int           `json:"api_min_revision"`
	Client            WelcomeClient `json:"client"`
	Features          []string      `json:"features,omitempty"`
	Limits            Limits        `json:"limits"`
}

// NegotiateRevision picks the newest revision both peers understand.
func NegotiateRevision(peerMin, peerMax int) (int, error) {
	rev := min(peerMax, MaxRevision)
	if peerMin < 0 || rev < max(peerMin, MinRevision) {
		return 0, errors.New("no shared Rex API revision")
	}
	return rev, nil
}

// Control is an accepted downstream control socket. One goroutine may read
// while other goroutines write. It does not run handlers or authorize callers.
type Control struct {
	conn     *websocket.Conn
	revision int
}

// AcceptControl upgrades and handshakes an already authorized request. The
// caller assigns a fresh client ID; reconnect tokens never restore identity.
func AcceptControl(ctx context.Context, w http.ResponseWriter, r *http.Request, clientID string, features []string) (*Control, Hello, error) {
	if clientID == "" {
		http.Error(w, "missing Rex client identity", http.StatusInternalServerError)
		return nil, Hello{}, errors.New("missing Rex client identity")
	}
	conn, err := acceptSocket(w, r, ControlSubprotocol, maxHelloBytes)
	if err != nil {
		return nil, Hello{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, handshakeTimeout)
	defer cancel()
	var hello Hello
	err = readJSON(ctx, conn, &hello)
	if err == nil && hello.Type != "hello" {
		err = errors.New("expected Rex control hello")
	}
	rev := 0
	if err == nil {
		rev, err = NegotiateRevision(hello.APIMinRevision, hello.APIRevision)
	}
	// A saved token can belong to a previous RexFold or legacy relay on the
	// same endpoint. Always attach as a fresh client, never to the old identity.
	if err == nil {
		var token [16]byte
		rand.Read(token[:])
		welcome := Welcome{
			Type: "welcome", Protocol: ControlSubprotocol,
			APIRevision: rev, APIServerRevision: MaxRevision, APIMinRevision: MinRevision,
			Client: WelcomeClient{ID: clientID, ReconnectToken: base64.RawURLEncoding.EncodeToString(token[:])}, Features: features,
			Limits: Limits{MaxMessageBytes: MaxControlBytes},
		}
		err = writeJSON(ctx, conn, welcome, MaxControlBytes)
	}
	if err != nil {
		conn.CloseNow()
		return nil, Hello{}, err
	}
	conn.SetReadLimit(MaxControlBytes)
	return &Control{conn: conn, revision: rev}, hello, nil
}

// Revision is the API revision negotiated with the downstream client.
func (c *Control) Revision() int { return c.revision }

func (c *Control) Read(ctx context.Context) (Message, error) {
	var msg Message
	err := readJSON(ctx, c.conn, &msg)
	return msg, err
}

func (c *Control) Write(ctx context.Context, msg Message) error {
	return writeJSON(ctx, c.conn, msg, MaxControlBytes)
}

func (c *Control) Close() error { return c.conn.CloseNow() }

func readJSON(ctx context.Context, conn *websocket.Conn, v any) error {
	kind, data, err := conn.Read(ctx)
	if err != nil {
		return err
	}
	if kind != websocket.MessageText {
		return errors.New("Rex control requires JSON text frames")
	}
	if err := json.Unmarshal(data, v); err != nil {
		return fmt.Errorf("invalid Rex control message: %w", err)
	}
	return nil
}

func writeJSON(ctx context.Context, conn *websocket.Conn, v any, limit int) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return writeFrame(ctx, conn, websocket.MessageText, data, limit)
}
