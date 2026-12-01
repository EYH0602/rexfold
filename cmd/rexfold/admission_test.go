package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func TestProjectWebSocketAdmission(t *testing.T) {
	requireCrossUID := os.Getenv("REXFOLD_TEST_CROSS_UID") == "1"
	if runtime.GOOS != "darwin" {
		if requireCrossUID {
			t.Fatal("REXFOLD_TEST_CROSS_UID=1 requires macOS")
		}
		t.Skip("product peer admission requires macOS")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	store, err := config.Open(filepath.Join(t.TempDir(), "config"), true)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := store.Init("", 0)
	if err != nil {
		t.Fatal(err)
	}
	live, stop := context.WithCancel(ctx)
	done := make(chan error, 1)
	go func() { done <- relay.Run(live, store) }()
	defer func() {
		stop()
		if err := <-done; err != nil {
			t.Error(err)
		}
	}()
	endpoint := "http://" + cfg.Address()
	var client *rex.Client
	until(t, ctx, func() bool { client, _ = rex.Dial(ctx, endpoint); return client != nil }, "exact same-UID control connection without Origin")
	defer client.Close()
	var status relay.Status
	mustCall(t, ctx, client, "server.status", nil, &status)
	if status.HostID != cfg.HostID || len(status.Listeners) != 1 || status.Listeners[0]["endpoint"] != cfg.Address() {
		t.Fatalf("unexpected local service listener: %+v", status)
	}
	bindHost, port, err := net.SplitHostPort(cfg.Address())
	if err != nil || bindHost != "127.0.0.1" {
		t.Fatalf("wanted an IPv4 loopback service, got %q (%v)", cfg.Address(), err)
	}
	t.Run("IPv4 listener is loopback-only", func(t *testing.T) {
		testProjectLoopbackBind(t, ctx, port)
	})
	badHost := net.JoinHostPort("rebind.invalid", port)
	routes := []struct{ path, protocol string }{
		{rex.ControlPath, rex.ControlSubprotocol},
		{rex.DataPath, rex.TerminalSubprotocol},
	}
	for _, route := range routes {
		t.Run(route.path, func(t *testing.T) {
			ws, resp, err := dialProjectWS(ctx, endpoint, route.path, route.protocol, "", nil)
			if err != nil {
				t.Fatalf("same-UID native WebSocket: %v", err)
			}
			if resp.StatusCode != http.StatusSwitchingProtocols || ws.Subprotocol() != route.protocol {
				ws.CloseNow()
				t.Fatalf("expected native WebSocket upgrade with %s: %d", route.protocol, resp.StatusCode)
			}
			ws.CloseNow()
			for _, test := range []struct {
				name, host string
				headers    http.Header
			}{
				{name: "same-origin browser", headers: http.Header{"Origin": {endpoint}}},
				{name: "foreign browser origin", headers: http.Header{"Origin": {"https://browser.invalid"}}},
				{name: "present empty origin", headers: http.Header{"Origin": {""}}},
				{name: "wrong host alone", host: badHost},
				{name: "rebinding domain host and origin", host: badHost, headers: http.Header{"Origin": {"http://" + badHost}}},
			} {
				t.Run(test.name, func(t *testing.T) {
					ws, resp, err := dialProjectWS(ctx, endpoint, route.path, route.protocol, test.host, test.headers)
					if ws != nil {
						ws.CloseNow()
					}
					if err == nil || resp == nil || resp.StatusCode != http.StatusForbidden {
						t.Fatalf("expected HTTP 403 for denied WebSocket: %v", err)
					}
				})
			}
		})
	}
	t.Run("different real UID", func(t *testing.T) {
		if !requireCrossUID {
			t.Skip("set REXFOLD_TEST_CROSS_UID=1 on macOS with noninteractive sudo to nobody")
		}
		out, err := exec.CommandContext(ctx, "/usr/bin/sudo", "-n", "-u", "nobody", "/usr/bin/id", "-u").CombinedOutput()
		if err != nil {
			t.Fatalf("REXFOLD_TEST_CROSS_UID=1 requires noninteractive sudo to nobody: %s (%v)", strings.TrimSpace(string(out)), err)
		}
		uid, err := strconv.ParseUint(strings.TrimSpace(string(out)), 10, 32)
		if err != nil || uid == uint64(os.Getuid()) {
			t.Fatalf("sudo did not select a different real UID: %q (%v)", out, err)
		}
		for _, route := range routes {
			out, err := exec.CommandContext(ctx, "/usr/bin/sudo", "-n", "-u", "nobody", "/usr/bin/curl",
				"--disable", "--noproxy", "*", "--http1.1", "--silent", "--show-error", "--max-time", "2", "--output", "/dev/null", "--write-out", "%{http_code}",
				"-H", "Connection: Upgrade", "-H", "Upgrade: websocket", "-H", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
				"-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Protocol: "+route.protocol, endpoint+route.path).CombinedOutput()
			if err != nil || string(out) != "403" {
				t.Errorf("different UID %d upgrade %s: want HTTP 403, got %q (%v)", uid, route.path, out, err)
			}
		}
	})
}

func testProjectLoopbackBind(t *testing.T, ctx context.Context, port string) {
	alternate := alternateLocalIPv4(t)
	dial := net.Dialer{Timeout: time.Second}
	address := net.JoinHostPort(alternate, port)
	conn, err := dial.DialContext(ctx, "tcp4", address)
	if err == nil {
		conn.Close()
		t.Fatalf("RexFold accepted a TCP connection at noncanonical address %s", address)
	}
	if !errors.Is(err, syscall.ECONNREFUSED) {
		t.Fatalf("expected TCP connection refused at %s, got %v", address, err)
	}
}

func alternateLocalIPv4(t *testing.T) string {
	t.Helper()
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	// Some systems can bind another 127/8 address without an alias, but
	// macOS does not guarantee that. Test it, then try assigned addresses.
	candidates := []string{"127.0.0.2"}
	for _, addr := range addrs {
		ip, _, err := net.ParseCIDR(addr.String())
		if err == nil && ip.To4() != nil && !ip.IsUnspecified() && !ip.Equal(net.IPv4(127, 0, 0, 1)) {
			candidates = append(candidates, ip.String())
		}
	}
	for _, ip := range candidates {
		l, err := net.Listen("tcp4", net.JoinHostPort(ip, "0"))
		if err != nil {
			continue
		}
		probe, err := net.DialTimeout("tcp4", l.Addr().String(), 300*time.Millisecond)
		l.Close()
		if err == nil {
			probe.Close()
			return ip
		}
	}
	t.Skip("no alternate IPv4 address on this machine can accept a local TCP connection")
	return ""
}

func dialProjectWS(ctx context.Context, endpoint, path, protocol, host string, headers http.Header) (*websocket.Conn, *http.Response, error) {
	return websocket.Dial(ctx, "ws"+strings.TrimPrefix(endpoint, "http")+path, &websocket.DialOptions{
		Host: host, HTTPHeader: headers, Subprotocols: []string{protocol},
	})
}
