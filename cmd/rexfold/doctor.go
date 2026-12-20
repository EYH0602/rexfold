package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/relay"
	"github.com/EYH0602/rexfold/internal/rex"
)

func doctor(ctx context.Context, cfg config.Config, out io.Writer) error {
	fmt.Fprintf(out, "Projects Host: http://%s (%s)\n", cfg.Address(), cfg.HostID)
	failed := 0
	for _, p := range cfg.Projects {
		for _, s := range p.Sources {
			fmt.Fprintf(out, "%s / %s — %s\n", p.Name, s.Alias, s.Address)
			if !checkSource(ctx, s, out) {
				failed++
			}
		}
	}
	if len(cfg.Projects) == 0 {
		fmt.Fprintln(out, "No projects configured. Run rexfold project add.")
	}
	if failed > 0 {
		return fmt.Errorf("%d source(s) did not pass doctor", failed)
	}
	return nil
}

func checkSource(ctx context.Context, source config.Source, out io.Writer) bool {
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	if err := reachable(ctx, source.Address); err != nil {
		fmt.Fprintln(out, "  Reachability: failed")
		if permission(err) {
			fmt.Fprintln(out, "  Permission: denied by the endpoint")
		} else {
			fmt.Fprintln(out, "  Permission: not checked")
		}
		fmt.Fprintln(out, "  Session ID: not checked\n  API revision and capabilities: not checked")
		return false
	}
	fmt.Fprintln(out, "  Reachability: reachable")
	conn, err := rex.Dial(ctx, source.Address)
	if err != nil {
		if permission(err) {
			fmt.Fprintln(out, "  Permission: denied by Rex")
		} else {
			fmt.Fprintln(out, "  Permission: not established")
		}
		fmt.Fprintln(out, "  Session ID: not checked\n  API revision and capabilities: Rex negotiation failed")
		return false
	}
	defer conn.Close()
	welcome := conn.Welcome()
	fmt.Fprintf(out, "  API revision: negotiated %d (server supports %d–%d)\n", welcome.APIRevision, welcome.APIMinRevision, welcome.APIServerRevision)
	list, err := relay.ListSessions(ctx, conn)
	exact := err == nil && hasSession(list, source.SessionID)
	attached := false
	switch {
	case permission(err):
		fmt.Fprintln(out, "  Permission: refused to list sessions")
	case err != nil:
		fmt.Fprintln(out, "  Permission: session listing failed")
	case !exact:
		fmt.Fprintln(out, "  Permission: session listing allowed; no matching session to attach")
	default:
		err = inspectSession(ctx, conn, source.SessionID)
		attached = err == nil
		switch {
		case attached:
			fmt.Fprintln(out, "  Permission: exact session attachment allowed")
		case permission(err):
			fmt.Fprintln(out, "  Permission: Rex refused attachment")
		default:
			fmt.Fprintln(out, "  Permission: attachment failed")
		}
	}
	switch {
	case exact:
		fmt.Fprintf(out, "  Session ID: exact match %s\n", source.SessionID)
	case list == nil && err != nil:
		fmt.Fprintf(out, "  Session ID: could not verify %s\n", source.SessionID)
	default:
		fmt.Fprintf(out, "  Session ID: %s not found\n", source.SessionID)
	}
	caps := relay.CheckCapabilities(ctx, conn)
	if caps != nil {
		fmt.Fprintf(out, "  Capabilities: failed (%s)\n", config.CleanLabel(caps.Error()))
	} else {
		fmt.Fprintln(out, "  Capabilities: required terminal, layout, and data methods present")
	}
	return exact && attached && caps == nil
}

func reachable(ctx context.Context, address string) error {
	u, err := url.Parse(address)
	if err != nil {
		return err
	}
	network, endpoint := "tcp", u.Host
	if u.Scheme == "unix" {
		network, endpoint = "unix", u.Path
	} else if u.Port() == "" {
		port := "80"
		if u.Scheme == "https" {
			port = "443"
		}
		endpoint = net.JoinHostPort(u.Hostname(), port)
	}
	d := net.Dialer{Timeout: 1200 * time.Millisecond}
	conn, err := d.DialContext(ctx, network, endpoint)
	if err != nil {
		return err
	}
	return conn.Close()
}

func permission(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, os.ErrPermission) {
		return true
	}
	var api *rex.APIError
	if errors.As(err, &api) {
		return api.Status == 401 || api.Status == 403
	}
	msg := err.Error()
	return strings.Contains(msg, "got 401") || strings.Contains(msg, "got 403")
}

func hasSession(list []relay.Session, id string) bool {
	for _, s := range list {
		if s.ID == id {
			return true
		}
	}
	return false
}

func inspectSession(ctx context.Context, conn *rex.Client, id string) error {
	var result struct {
		Client string `json:"client_id"`
		View   struct {
			ID string `json:"session_id"`
		} `json:"view"`
	}
	if err := conn.Call(ctx, "session.attach", map[string]string{"session_id": id}, &result); err != nil {
		return err
	}
	if result.Client == "" || result.View.ID != id {
		return errors.New("Rex did not attach to the requested session ID")
	}
	// The revision and actual projected layout are checked by the live service.
	return nil
}
