package admission

import (
	"context"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// Local serves next only for a native TCP peer whose client-side socket is
// owned by this real UID. The server-side socket never establishes identity.
func Local(addr netip.AddrPort, next http.Handler) http.Handler {
	host, uid := addr.String(), strconv.Itoa(os.Getuid())
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host || hasOrigin(r.Header) || !provePeer(r.Context(), r.RemoteAddr, addr, uid) {
			http.Error(w, "RexFold requires a same-user local Rex client", http.StatusForbidden)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func hasOrigin(headers http.Header) bool {
	for key := range headers {
		if strings.EqualFold(key, "Origin") {
			return true
		}
	}
	return false
}

func provePeer(ctx context.Context, remote string, server netip.AddrPort, uid string) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	client, err := netip.ParseAddrPort(remote)
	if err != nil || client.Addr() != server.Addr() || client.Port() == 0 || client == server {
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, time.Second)
	defer cancel()
	data, err := exec.CommandContext(ctx, "/usr/sbin/lsof", "-nP", "-a", "-iTCP@"+server.String(), "-sTCP:ESTABLISHED", "-Fpun").Output()
	return err == nil && ownsSocket(string(data), client.String()+"->"+server.String(), uid)
}

func ownsSocket(result, tuple, uid string) bool {
	var owner string
	var process, descriptor, found bool
	for line := range strings.SplitSeq(result, "\n") {
		if len(line) < 2 {
			continue
		}
		switch line[0] {
		case 'p':
			owner, process, descriptor = "", true, false
		case 'u':
			if process && !descriptor {
				owner = line[1:]
			}
		case 'f':
			descriptor = process
		case 'n':
			if descriptor && line[1:] == tuple {
				if owner != uid {
					return false
				}
				found = true
			}
		}
	}
	return found
}
