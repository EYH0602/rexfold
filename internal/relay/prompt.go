package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

const promptTimeout = 30 * time.Second

type choice struct {
	ID       string `json:"id"`
	Title    string `json:"title"`
	Subtitle string `json:"subtitle,omitempty"`
	Icon     string `json:"icon,omitempty"`
}

type pendingPrompt struct {
	id       string
	deadline time.Time
	choices  map[string]bool
	answer   chan string
}

func (p *peer) ask(action, title string, choices []choice, lifetime context.Context) (string, *rex.APIError) {
	ctx, cancel := context.WithTimeout(p.ctx, p.service.promptDuration)
	defer cancel()
	if lifetime != nil && lifetime.Err() != nil {
		return "", offline()
	}
	var sourceDone <-chan struct{}
	if lifetime != nil {
		sourceDone = lifetime.Done()
	}
	deadline, _ := ctx.Deadline()
	pending := &pendingPrompt{id: config.NewID("call:"), deadline: deadline, choices: make(map[string]bool, len(choices)), answer: make(chan string, 1)}
	for _, c := range choices {
		pending.choices[c.ID] = true
	}
	p.pendingMu.Lock()
	p.pending = pending
	p.pendingMu.Unlock()
	defer func() {
		p.pendingMu.Lock()
		if p.pending == pending {
			p.pending = nil
		}
		p.pendingMu.Unlock()
	}()
	body := map[string]any{"call_id": pending.id, "action": action, "timeout_ms": p.service.promptDuration.Milliseconds(), "prompt": map[string]any{
		"kind": "pick", "title": title, "items": choices, "multiple": false, "allow_other": false,
	}}
	if err := p.event(sourceEvent{Type: "client_prompt_requested", Payload: encode(body)}); err != nil {
		return "", cancelled()
	}
	var reason string
	select {
	case <-ctx.Done():
		reason = "timeout"
	case <-sourceDone:
		reason = "failed"
	case id := <-pending.answer:
		if !time.Now().Before(pending.deadline) {
			reason = "timeout"
			break
		}
		if id == "" || p.ctx.Err() != nil {
			return "", cancelled()
		}
		if lifetime != nil && lifetime.Err() != nil {
			return "", offline()
		}
		return id, nil
	}
	if p.ctx.Err() == nil {
		_ = p.event(sourceEvent{Type: "client_prompt_ended", Payload: encode(map[string]string{"call_id": pending.id, "reason": reason})})
	}
	if reason == "failed" {
		return "", offline()
	}
	return "", cancelled()
}

func cancelled() *rex.APIError {
	return apiError(409, "cancelled", "the request was not confirmed; nothing was sent upstream")
}

func (p *peer) replyToPrompt(req rex.Message) {
	var r struct {
		ID     string          `json:"call_id"`
		Result json.RawMessage `json:"result"`
		Error  json.RawMessage `json:"error"`
	}
	if len(req.Payload) > 2048 || strictJSON(req.Payload, &r) != nil {
		_ = p.respond(req.ID, nil, bad("invalid prompt reply"))
		return
	}
	isError := len(r.Error) != 0 && !bytes.Equal(r.Error, []byte("null"))
	hasResult := len(r.Result) != 0 && !bytes.Equal(r.Result, []byte("null"))
	var answer struct {
		IDs       []string `json:"ids"`
		Cancelled bool     `json:"cancelled"`
	}
	if isError == hasResult || hasResult && strictJSON(r.Result, &answer) != nil || answer.Cancelled && len(answer.IDs) != 0 || !isError && !answer.Cancelled && len(answer.IDs) != 1 {
		_ = p.respond(req.ID, nil, bad("prompt reply must select exactly one item or cancel"))
		return
	}
	id := ""
	if len(answer.IDs) == 1 {
		id = answer.IDs[0]
	}
	p.pendingMu.Lock()
	pending := p.pending
	if pending == nil || pending.id != r.ID || len(answer.IDs) == 1 && !pending.choices[id] {
		p.pendingMu.Unlock()
		_ = p.respond(req.ID, nil, missing("prompt or choice not found"))
		return
	}
	if !time.Now().Before(pending.deadline) {
		p.pendingMu.Unlock()
		_ = p.respond(req.ID, nil, cancelled())
		return
	}
	p.pending = nil
	p.pendingMu.Unlock()
	if p.respond(req.ID, struct{}{}, nil) == nil {
		pending.answer <- id
	}
}

func strictJSON(raw json.RawMessage, v any) error {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	return decoder.Decode(v)
}
