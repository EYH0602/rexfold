package rex

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/coder/websocket"
)

const (
	ControlPath         = "/api/control"
	DataPath            = "/api/data"
	ControlSubprotocol  = "rex.control.v1"
	TerminalSubprotocol = "rex.data.terminal.v1"

	handshakeTimeout = 5 * time.Second
	writeTimeout     = 5 * time.Second
)

// Endpoint is a validated Rex origin or Unix socket. Use ParseEndpoint to construct it.
type Endpoint struct {
	origin url.URL
	socket string
}

// ParseEndpoint accepts an origin (no URL prefix, credentials, query, or fragment)
// or unix:///absolute/socket. HTTP(S) and WS(S) spellings are equivalent.
func ParseEndpoint(raw string) (Endpoint, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Opaque != "" || u.User != nil || u.ForceQuery || u.RawQuery != "" || strings.Contains(raw, "#") {
		return Endpoint{}, errors.New("invalid Rex endpoint: expected an origin or unix:///absolute/socket without credentials, query, or fragment")
	}
	switch u.Scheme {
	case "unix":
		if !strings.HasPrefix(raw, "unix:///") || u.Host != "" || u.Path == "/" || strings.HasSuffix(u.Path, "/") || strings.ContainsFunc(u.Path, unicode.IsControl) {
			return Endpoint{}, errors.New("invalid Rex Unix endpoint: expected unix:///absolute/socket")
		}
		return Endpoint{origin: url.URL{Scheme: "ws", Host: "localhost"}, socket: u.Path}, nil
	case "http", "ws":
		u.Scheme = "ws"
	case "https", "wss":
		u.Scheme = "wss"
	default:
		return Endpoint{}, errors.New("invalid Rex endpoint scheme: use unix, http, https, ws, or wss")
	}
	host := u.Hostname()
	if host == "" || (u.EscapedPath() != "" && u.EscapedPath() != "/") ||
		strings.HasSuffix(u.Host, ":") || strings.ContainsFunc(u.Host, unicode.IsSpace) {
		return Endpoint{}, errors.New("invalid Rex network endpoint: expected host with optional port and no path")
	}
	if strings.ContainsAny(host, "[]") {
		return Endpoint{}, errors.New("invalid Rex network endpoint: unexpected brackets")
	}
	if strings.HasPrefix(u.Host, "[") {
		addr, err := netip.ParseAddr(host)
		if err != nil || !addr.Is6() {
			return Endpoint{}, errors.New("invalid Rex network endpoint: brackets require an IPv6 literal")
		}
	} else if strings.Contains(host, ":") {
		return Endpoint{}, errors.New("invalid Rex network endpoint: IPv6 literals require brackets")
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return Endpoint{}, errors.New("invalid Rex network endpoint port")
		}
	}
	return Endpoint{origin: url.URL{Scheme: u.Scheme, Host: u.Host}}, nil
}

func directTransport(socket string) *http.Transport {
	d := &net.Dialer{Timeout: handshakeTimeout, KeepAlive: 15 * time.Second}
	transport := &http.Transport{DialContext: d.DialContext, TLSHandshakeTimeout: handshakeTimeout}
	if socket != "" {
		transport.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			return d.DialContext(ctx, "unix", socket)
		}
	}
	return transport
}

func directClient(transport *http.Transport) *http.Client {
	return &http.Client{
		Transport: transport,
		// Do not even follow same-origin redirects: Rex has fixed WebSocket paths.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

var networkClient = directClient(directTransport(""))

func (e Endpoint) dial(ctx context.Context, path, protocol string, limit int) (*websocket.Conn, error) {
	if e.origin.Host == "" {
		return nil, errors.New("uninitialized Rex endpoint")
	}
	u := e.origin
	u.Path = path
	httpClient := networkClient
	if e.socket != "" {
		transport := directTransport(e.socket)
		defer transport.CloseIdleConnections()
		httpClient = directClient(transport)
	}
	conn, _, err := websocket.Dial(ctx, u.String(), &websocket.DialOptions{
		HTTPClient:   httpClient,
		Subprotocols: []string{protocol},
	})
	if err != nil {
		return nil, err
	}
	if conn.Subprotocol() != protocol {
		conn.CloseNow()
		return nil, fmt.Errorf("Rex did not negotiate WebSocket subprotocol %s", protocol)
	}
	conn.SetReadLimit(int64(limit))
	return conn, nil
}

func acceptSocket(w http.ResponseWriter, r *http.Request, protocol string, limit int) (*websocket.Conn, error) {
	const protocolHeader = "Sec-WebSocket-Protocol"
	offered := r.Header.Values(protocolHeader)
	if len(offered) == 1 && offered[0] == protocol {
		return upgradeSocket(w, r, protocol, limit)
	}
	for _, value := range offered {
		for p := range strings.SplitSeq(value, ",") {
			if strings.TrimSpace(p) == protocol {
				// coder/websocket matches case-insensitively. Pass only the
				// exact offered token without changing the caller's request.
				upgrade := *r
				upgrade.Header = r.Header.Clone()
				upgrade.Header.Set(protocolHeader, protocol)
				return upgradeSocket(w, &upgrade, protocol, limit)
			}
		}
	}
	http.Error(w, "required Rex WebSocket subprotocol not offered", http.StatusBadRequest)
	return nil, fmt.Errorf("client did not offer WebSocket subprotocol %s", protocol)
}

func upgradeSocket(w http.ResponseWriter, r *http.Request, protocol string, limit int) (*websocket.Conn, error) {
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{protocol}})
	if err == nil {
		conn.SetReadLimit(int64(limit))
	}
	return conn, err
}

func writeFrame(ctx context.Context, conn *websocket.Conn, kind websocket.MessageType, data []byte, limit int) error {
	if len(data) > limit {
		return fmt.Errorf("Rex message exceeds %d bytes", limit)
	}
	ctx, cancel := context.WithTimeout(ctx, writeTimeout)
	defer cancel()
	return conn.Write(ctx, kind, data)
}
