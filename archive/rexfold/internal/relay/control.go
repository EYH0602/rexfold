package relay

import (
	"context"
	"encoding/json"
	"net/http"
	"runtime"
	"sync"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

type peer struct {
	service   *Service
	conn      *rex.Control
	id        string
	ctx       context.Context
	cancel    context.CancelFunc
	writes    sync.Mutex
	requests  chan rex.Message
	events    chan sourceEvent
	changed   chan struct{}
	pendingMu sync.Mutex
	pending   *pendingPrompt
	livesMu   sync.Mutex
	lives     map[*generation]context.Context
	// Service.mu protects subscription state.
	subscribed, allEvents bool
	attached              map[string]bool
	seen                  map[string]uint64
}

func (s *Service) control(w http.ResponseWriter, r *http.Request) {
	id := config.NewID("client:")
	conn, _, err := rex.AcceptControl(r.Context(), w, r, id, []string{"client_prompt"})
	if err != nil {
		return
	}
	defer conn.Close()
	ctx, cancel := context.WithCancel(r.Context())
	p := &peer{service: s, conn: conn, id: id, ctx: ctx, cancel: cancel, requests: make(chan rex.Message, 32), events: make(chan sourceEvent, 64),
		changed: make(chan struct{}, 1), lives: map[*generation]context.Context{}, attached: map[string]bool{}, seen: map[string]uint64{}}
	s.mu.Lock()
	if len(s.peers) >= 64 {
		s.mu.Unlock()
		cancel()
		return
	}
	s.peers[p] = true
	s.mu.Unlock()
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); p.runRequests() }()
	go func() { defer wg.Done(); p.runEvents() }()
	for {
		req, err := conn.Read(ctx)
		if err != nil || req.Type != "request" || req.ID == "" || len(req.ID) > 128 || len(req.Method) > 128 {
			break
		}
		if req.Method == "client.reply" {
			p.replyToPrompt(req)
			continue
		}
		select {
		case p.requests <- req:
		default:
			cancel()
		}
		if ctx.Err() != nil {
			break
		}
	}
	cancel()
	s.mu.Lock()
	delete(s.peers, p)
	s.mu.Unlock()
	wg.Wait()
	s.releasePeer(p.id, "")
}

func (p *peer) send(msg rex.Message) error {
	p.writes.Lock()
	defer p.writes.Unlock()
	if msg.Type == "event" {
		msg.Seq = p.service.seq.Add(1)
	}
	if err := p.conn.Write(p.ctx, msg); err != nil {
		p.cancel()
		return err
	}
	return nil
}

func (p *peer) respond(id string, v any, err *rex.APIError) error {
	return p.respondAt(id, p.service.seq.Load(), v, err)
}

func (p *peer) respondAt(id string, seq uint64, v any, err *rex.APIError) error {
	out := rex.Message{Type: "response", ID: id, Seq: seq, Error: err}
	if err == nil {
		if v == nil {
			v = struct{}{}
		}
		out.Payload = encode(v)
		if len(out.Payload) > rex.MaxControlBytes-1024 {
			return p.respondAt(id, seq, nil, apiError(413, "response_too_large", "RexFold reply exceeds its control limit"))
		}
	}
	return p.send(out)
}

func (p *peer) event(e sourceEvent) error {
	return p.send(rex.Message{Type: "event", Payload: encode(e)})
}
func (p *peer) wake() {
	select {
	case p.changed <- struct{}{}:
	default:
	}
}
func (p *peer) notify(e sourceEvent) {
	select {
	case p.events <- e:
	default:
		p.cancel()
	}
}

func (p *peer) runRequests() {
	for p.ctx.Err() == nil {
		select {
		case <-p.ctx.Done():
			return
		case req := <-p.requests:
			if p.ctx.Err() != nil {
				return
			}
			seq := p.service.seq.Load()
			v, err := p.dispatch(req)
			if p.respondAt(req.ID, seq, v, err) != nil {
				return
			}
		}
	}
}

func (p *peer) runEvents() {
	for {
		select {
		case <-p.ctx.Done():
			return
		case e := <-p.events:
			if p.event(e) != nil {
				return
			}
		case <-p.changed:
			for _, e := range p.viewEvents() {
				if p.event(e) != nil {
					return
				}
			}
		}
	}
}

func (p *peer) viewEvents() []sourceEvent {
	s := p.service
	s.mu.Lock()
	defer s.mu.Unlock()
	var events []sourceEvent
	for _, c := range s.cfg.Projects {
		view := s.projects[c.ID].view
		if (p.subscribed || p.attached[c.ID]) && p.seen[c.ID] < view.Revision {
			p.seen[c.ID] = view.Revision
			events = append(events, sessionNotification(c.ID, "session_view_changed", encode(map[string]uint64{"revision": view.Revision})))
		}
	}
	return events
}

func (p *peer) lifeFor(g *generation) context.Context {
	p.livesMu.Lock()
	defer p.livesMu.Unlock()
	if existing := p.lives[g]; existing != nil {
		return existing
	}
	life, cancel := context.WithCancel(p.ctx)
	stop := context.AfterFunc(g.lifetime, func() {
		cancel()
		p.livesMu.Lock()
		delete(p.lives, g)
		p.livesMu.Unlock()
	})
	context.AfterFunc(life, func() { stop() })
	p.lives[g] = life
	return life
}

type arguments struct {
	SessionID      string            `json:"session_id"`
	WindowID       string            `json:"window_id"`
	BlockID        string            `json:"block_id"`
	BeforeWindowID string            `json:"before_window_id"`
	AnchorID       string            `json:"anchor_id"`
	AnchorBlockID  string            `json:"anchor_block_id"`
	OtherBlockID   string            `json:"other_block_id"`
	BeforeBlockID  string            `json:"before_block_id"`
	AfterBlockID   string            `json:"after_block_id"`
	Direction      string            `json:"direction"`
	Side           string            `json:"side"`
	Ratio          *float64          `json:"ratio"`
	Label          *string           `json:"label"`
	WindowLabel    *string           `json:"window_label"`
	Layout         json.RawMessage   `json:"layout"`
	Mode           string            `json:"mode"`
	Focus          *bool             `json:"focus"`
	KeepLast       bool              `json:"keep_last"`
	Undoable       bool              `json:"undoable"`
	Method         string            `json:"method"`
	Args           json.RawMessage   `json:"args"`
	Event          json.RawMessage   `json:"event"`
	Key            json.RawMessage   `json:"key"`
	Prefix         []json.RawMessage `json:"prefix"`
	BlockIDs       []string          `json:"block_ids"`
	Subprotocol    string            `json:"subprotocol"`
	DataRefID      string            `json:"data_ref_id"`
	EventScope     string            `json:"event_scope"`
	Preferred      string            `json:"preferred_session_id"`
	Attached       *[]string         `json:"attach_session_ids"`
	DataTickets    []ticketRequest   `json:"data_tickets"`
}

func (p *peer) dispatch(req rex.Message) (any, *rex.APIError) {
	var a arguments
	if len(req.Payload) > 0 && json.Unmarshal(req.Payload, &a) != nil {
		return nil, bad("expected Rex request arguments")
	}
	s := p.service
	switch req.Method {
	case "server.status":
		return s.status(), nil
	case "rexfold.migration_routes":
		var check MigrationRoutes
		if json.Unmarshal(req.Payload, &check) != nil {
			return nil, bad("expected migration route arguments")
		}
		return p.migrationRoutes(check)
	case "server.version":
		return map[string]any{"rex_version": "0.1.0-dev", "api_revision": rex.MaxRevision, "api_min_revision": rex.MinRevision, "platform": runtime.GOOS + "/" + runtime.GOARCH, "dirty": false}, nil
	case "hosts.list":
		return map[string]any{"hosts": []any{}, "hash": ""}, nil
	case "client.keymap":
		return s.defaultKeymap(), nil
	case "block_creator.list":
		s.mu.Lock()
		c := s.creatorLocked()
		s.mu.Unlock()
		return map[string]any{"creators": []Creator{c}}, nil
	case "session.list":
		return s.sessions(), nil
	case "session.attach_all":
		if !scope(a.EventScope) {
			return nil, bad("event_scope must be session or all")
		}
		s.mu.Lock()
		p.subscribeLocked(a.EventScope)
		s.mu.Unlock()
		return s.sessions(), nil
	case "session.bootstrap":
		return p.bootstrap(a)
	case "session.attach", "session.view", "session.detach":
		return p.session(req.Method, a)
	case "session.focus_window", "session.focus_block", "session.move_window":
		return s.local(req.Method, a)
	case "session.new_window":
		return p.newWindow(a)
	case "session.close_window", "block.close":
		return p.closeTarget(req.Method, a)
	case "session.set_window_label", "session.new_split", "session.move_block", "session.swap_blocks", "session.resize_pane":
		return p.editLayout(req.Method, a)
	case "block.method":
		return p.blockMethod(a.Method, a)
	case "com.superlogical.terminal.clear", "com.superlogical.terminal.format", "com.superlogical.terminal.input_mode",
		"com.superlogical.terminal.modes", "com.superlogical.terminal.process", "com.superlogical.terminal.program_status",
		"com.superlogical.terminal.pwd", "com.superlogical.terminal.reset", "com.superlogical.terminal.resize",
		"com.superlogical.terminal.set_theme", "com.superlogical.terminal.size", "com.superlogical.terminal.title", "com.superlogical.terminal.write":
		return p.blockMethod(req.Method, a)
	case "session.describe_block":
		return p.describe(a)
	case "session.own_block", "session.disown_block":
		return p.ownership(req.Method, a)
	case "block.event", "client.key":
		return p.input(req.Method, a)
	case "data.connect":
		return p.ticket(a)
	}
	return nil, apiError(404, "method_not_found", "method is not exposed by RexFold")
}

func scope(v string) bool { return v == "all" || v == "session" }

func (p *peer) subscribeLocked(scope string) {
	if !p.subscribed {
		for id, project := range p.service.projects {
			if !p.attached[id] {
				p.seen[id] = project.view.Revision
			}
		}
	}
	p.subscribed, p.allEvents = true, scope == "all"
}

func (p *peer) session(method string, args arguments) (any, *rex.APIError) {
	s := p.service
	if method == "session.detach" {
		s.mu.Lock()
		proj := s.projects[args.SessionID]
		if proj != nil {
			delete(p.attached, proj.cfg.ID)
		}
		s.mu.Unlock()
		if proj == nil {
			return nil, missing("project not found")
		}
		s.releasePeer(p.id, proj.cfg.ID)
		return struct{}{}, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	proj := s.projects[args.SessionID]
	if proj == nil {
		return nil, missing("project not found")
	}
	switch method {
	case "session.attach":
		p.attached[proj.cfg.ID] = true
		p.seen[proj.cfg.ID] = proj.view.Revision
		return map[string]any{"client_id": p.id, "view": proj.view}, nil
	default:
		return proj.view, nil
	}
}

type attachedSession struct {
	Session Session `json:"session"`
	View    View    `json:"view"`
}

type ticketRequest struct {
	Creator   string `json:"creator_name"`
	DataRefID string `json:"data_ref_id"`
	Protocol  string `json:"subprotocol"`
}

func (p *peer) bootstrap(a arguments) (any, *rex.APIError) {
	if !scope(a.EventScope) {
		return nil, bad("event_scope must be session or all")
	}
	if len(a.DataTickets) > 1 {
		return nil, bad("only terminal data tickets are supported")
	}
	for _, r := range a.DataTickets {
		if r.Creator != terminalCreator || r.DataRefID != "terminal" || r.Protocol != "" && r.Protocol != rex.TerminalSubprotocol {
			return nil, bad("only terminal data tickets are supported")
		}
	}
	s := p.service
	reply := map[string]any{"client_id": p.id, "server_status": s.status(), "attach_all": s.sessions()}
	var views []attachedSession
	selectedIDs := map[string]bool{}
	s.mu.Lock()
	p.subscribeLocked(a.EventScope)
	attach := func(id string) {
		project := s.projects[id]
		if project == nil || selectedIDs[id] {
			return
		}
		selectedIDs[id] = true
		p.attached[id] = true
		p.seen[id] = project.view.Revision
		views = append(views, attachedSession{Session: project.view.Session, View: project.view})
	}
	if a.Attached != nil {
		for _, id := range *a.Attached {
			attach(id)
		}
		if views == nil {
			views = []attachedSession{}
		}
		reply["attached_sessions"] = views
	} else {
		selected := a.Preferred
		if s.projects[selected] == nil && len(s.cfg.Projects) > 0 {
			selected = s.cfg.Projects[0].ID
		}
		attach(selected)
		if len(views) > 0 {
			reply["selected_session"] = views[0]
		} else {
			reply["selected_session"] = nil
		}
	}
	s.mu.Unlock()
	if len(a.DataTickets) > 0 {
		reply["data_tickets"] = p.bootstrapTickets(views)
	}
	return reply, nil
}

const requestTimeout = 3 * time.Second
