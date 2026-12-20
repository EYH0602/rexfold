package relay

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

func (p *peer) blockMethod(method string, a arguments) (any, *rex.APIError) {
	name := strings.TrimPrefix(method, terminalCreator+".")
	if !terminalMethods[name] {
		return nil, unsupported("terminal method is not exposed")
	}
	if len(a.Args) > 128<<10 {
		return nil, bad("terminal arguments exceed the request limit")
	}
	t, e := p.target(a, "block")
	if e != nil {
		return nil, e
	}
	request := map[string]any{"session_id": t.src.key.SessionID, "block_id": a.BlockID, "method": name}
	if len(a.Args) > 0 {
		request["args"] = a.Args
	}
	out, e := p.forward(t.src, t.epoch, t.project, "block.method", request, false)
	if e != nil {
		return nil, e
	}
	return out, nil
}

func (p *peer) describe(a arguments) (any, *rex.APIError) {
	t, e := p.target(a, "block")
	if e != nil {
		return nil, e
	}
	request := map[string]any{"session_id": t.src.key.SessionID, "block_id": a.BlockID}
	raw, e := p.forward(t.src, t.epoch, t.project, "session.describe_block", request, false)
	if e != nil {
		return nil, e
	}
	var result struct {
		Block struct {
			Block
			Placement string `json:"placement"`
			WindowID  string `json:"window_id"`
		} `json:"block"`
		API TerminalAPI `json:"api"`
	}
	if json.Unmarshal(raw, &result) != nil || result.Block.ID != a.BlockID || result.Block.Creator != terminalCreator || result.Block.Flavor != shellFlavor {
		return nil, apiError(502, "invalid_source_view", "upstream no longer describes the selected terminal")
	}
	result.Block.HostID = p.service.cfg.HostID
	result.Block.Label = config.CleanLabel(result.Block.Label)
	result.Block.WindowID = t.window.ID
	s := p.service
	s.mu.Lock()
	result.Block.Owner = ""
	if t.src.epoch == t.epoch {
		actual, _ := t.src.view.blockOwner(a.BlockID)
		result.Block.Owner = t.epoch.virtualOwner(a.BlockID, actual)
	}
	s.mu.Unlock()
	result.API = result.API.filtered()
	return result, nil
}

func (p *peer) input(method string, a arguments) (any, *rex.APIError) {
	var event terminalEvent
	if method == "client.key" {
		if len(a.Prefix) != 0 {
			return nil, unsupported("source keymap actions are not exposed")
		}
		event = terminalEvent{Type: "key", Payload: a.Key}
	} else if len(a.Event) > 128<<10 || strictJSON(a.Event, &event) != nil {
		return nil, bad("invalid terminal input event")
	}
	if len(event.Payload) > 128<<10 {
		return nil, bad("terminal input exceeds the request limit")
	}
	switch event.Type {
	case "key", "paste", "mouse", "wheel", "focus":
	default:
		return nil, unsupported("only terminal input events are exposed")
	}
	if len(event.Payload) != 0 {
		var obj map[string]json.RawMessage
		if json.Unmarshal(event.Payload, &obj) != nil || obj == nil {
			return nil, bad("expected terminal event fields")
		}
	}
	if event.Type == "key" {
		var key struct {
			Key       string  `json:"key"`
			Action    string  `json:"action"`
			Mods      string  `json:"mods"`
			Consumed  string  `json:"consumed_mods"`
			Text      string  `json:"text"`
			Composing bool    `json:"composing"`
			Unshifted *uint32 `json:"unshifted_codepoint"`
		}
		if strictJSON(event.Payload, &key) != nil || len(key.Key) > 64 || len(key.Text) > 1024 || len(key.Mods) > 80 || len(key.Consumed) > 80 ||
			key.Key == "" && key.Text == "" || key.Action != "press" && key.Action != "release" && key.Action != "repeat" && key.Action != "" {
			return nil, bad("invalid terminal key")
		}
	}
	t, e := p.target(a, "block")
	if e != nil {
		return nil, e
	}
	out, e := p.forward(t.src, t.epoch, t.project, "block.event", map[string]any{"session_id": t.src.key.SessionID, "block_id": a.BlockID, "event": event}, false)
	if e != nil {
		return nil, e
	}
	if method == "client.key" {
		return map[string]bool{"handled": true}, nil
	}
	return out, nil
}

func (p *peer) ticket(a arguments) (any, *rex.APIError) {
	ctx, cancel := context.WithTimeout(p.ctx, requestTimeout)
	defer cancel()
	return p.issueTicket(ctx, a)
}

func (p *peer) issueTicket(parent context.Context, a arguments) (rex.DataTicket, *rex.APIError) {
	var empty rex.DataTicket
	if a.DataRefID != "terminal" || a.Subprotocol != "" && a.Subprotocol != rex.TerminalSubprotocol {
		return empty, unsupported("only terminal data streams are exposed")
	}
	s := p.service
	s.mu.Lock()
	attached := p.attached[a.SessionID]
	s.mu.Unlock()
	if !attached {
		return empty, bad("attach to the project before requesting terminal data")
	}
	t, e := p.target(a, "block")
	if e != nil {
		return empty, e
	}
	life := p.lifeFor(t.epoch)
	ctx, cancel := context.WithCancel(parent)
	stop := context.AfterFunc(life, cancel)
	defer stop()
	defer cancel()
	if !t.epoch.live() || life.Err() != nil || ctx.Err() != nil {
		return empty, offline()
	}
	started := time.Now()
	grant, err := t.epoch.client.TerminalTicket(ctx, t.src.key.SessionID, a.BlockID)
	if err != nil {
		return empty, upstreamError(err)
	}
	upstream, err := rex.ParseTicket(grant.Ticket)
	if err != nil || !t.epoch.live() {
		return empty, offline()
	}
	local, err := s.tickets.Issue(rex.TerminalRoute{Endpoint: t.src.endpoint, Ticket: upstream, Lifetime: life}, started.Add(time.Duration(grant.ExpiresInMS)*time.Millisecond))
	if err != nil {
		return empty, apiError(503, "data_unavailable", "the terminal could not issue a fresh ticket")
	}
	return local, nil
}

func (p *peer) bootstrapTickets(sessions []attachedSession) []any {
	result := make([]any, 0)
	ctx, cancel := context.WithTimeout(p.ctx, requestTimeout)
	defer cancel()
	for _, project := range sessions {
		for _, w := range project.View.Windows {
			for _, l := range w.Layers {
				for _, b := range l.Blocks {
					if len(result) >= 32 || ctx.Err() != nil {
						return result
					}
					if ticket, err := p.issueTicket(ctx, arguments{SessionID: project.Session.ID, BlockID: b.ID, DataRefID: "terminal", Subprotocol: rex.TerminalSubprotocol}); err == nil {
						result = append(result, map[string]any{"session_id": project.Session.ID, "block_id": b.ID, "data_ref_id": "terminal", "subprotocol": rex.TerminalSubprotocol, "ticket": ticket.Ticket, "expires_in_ms": ticket.ExpiresInMS})
					}
				}
			}
		}
	}
	return result
}
