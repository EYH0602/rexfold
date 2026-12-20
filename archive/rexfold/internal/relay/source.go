package relay

import (
	"context"
	"encoding/json"
	"errors"
	"reflect"
	"sync"
	"time"

	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

const sourceTimeout = 3 * time.Second

type source struct {
	key      config.SourceKey
	id       string
	endpoint rex.Endpoint
	projects map[*project]bool
	refresh  chan struct{}
	// Protected by Service.mu. Snapshots and published title strings are immutable.
	epoch   *generation
	creator *Creator
	view    *View
	titles  map[string]titleParts
}

type generation struct {
	client       *rex.Client
	clientID     string
	lifetime     context.Context
	ownerCalls   sync.Mutex
	claims       map[string]claim // protected by Service.mu
	waiting      map[string][]claim
	waitingCount int
}

func (g *generation) live() bool {
	if g == nil || g.lifetime.Err() != nil {
		return false
	}
	select {
	case <-g.client.Done():
		return false
	default:
		return true
	}
}

func (src *source) scheduleRefresh() {
	select {
	case src.refresh <- struct{}{}:
	default:
	}
}

func (s *Service) supervise(src *source) {
	delay := 150 * time.Millisecond
	for s.ctx.Err() == nil {
		lived := s.connect(src)
		if lived {
			delay = 150 * time.Millisecond
		}
		t := time.NewTimer(delay)
		select {
		case <-s.ctx.Done():
			t.Stop()
			return
		case <-t.C:
			delay = min(delay*2, 4*time.Second)
		}
	}
}

func (s *Service) connect(src *source) (online bool) {
	ctx, cancel := context.WithTimeout(s.ctx, sourceTimeout)
	client, err := src.endpoint.Dial(ctx)
	if err != nil {
		cancel()
		return false
	}
	defer client.Close()
	lifetime, stop := context.WithCancel(s.ctx)
	go func() {
		select {
		case <-client.Done():
			stop()
		case <-lifetime.Done():
		}
	}()
	g := &generation{client: client, clientID: client.Welcome().Client.ID, lifetime: lifetime, claims: map[string]claim{}, waiting: map[string][]claim{}}
	defer func() {
		stop()
		if online {
			s.mu.Lock()
			src.epoch = nil
			s.updateProjectsLocked(src)
			s.mu.Unlock()
		}
	}()
	var listed Sessions
	err = client.Call(ctx, "session.attach_all", map[string]string{"event_scope": "all"}, &listed)
	exact := false
	for _, entry := range listed.Sessions {
		if entry.ID == src.key.SessionID {
			exact = true
			break
		}
	}
	if !exact && err == nil {
		s.clearMissingSource(ctx, src, g)
	}
	if err != nil || !exact {
		cancel()
		return false
	}
	var attached struct {
		View json.RawMessage `json:"view"`
	}
	if err := client.Call(ctx, "session.attach", sessionArgs(src), &attached); err != nil {
		cancel()
		return false
	}
	v, err := projectedView(attached.View, src.key.SessionID)
	if err != nil {
		cancel()
		return false
	}
	creator, err := readCreator(ctx, client)
	cancel()
	if err != nil || !g.live() {
		return false
	}
	// The attach reply is the first authoritative layout for this generation.
	// Read the view again after loading metadata to reconcile racing changes.
	if newest, err := readSourceView(lifetime, src, g); err == nil {
		v = newest
	} else {
		return false
	}
	titles := make(map[string]titleParts)
	s.mu.Lock()
	catalogChanged := !reflect.DeepEqual(src.creator, &creator)
	src.epoch, src.view, src.creator, src.titles = g, v, &creator, titles
	s.updateProjectsLocked(src)
	if catalogChanged {
		for p := range src.projects {
			for peer := range s.peers {
				if peer.subscribed || peer.attached[p.cfg.ID] {
					peer.notify(sessionNotification(p.cfg.ID, "creator_changed", encode(struct{}{})))
				}
			}
		}
	}
	s.mu.Unlock()
	online = true
	s.warmTitles(src, g, v)
	poll := time.NewTicker(5 * time.Second)
	defer poll.Stop()
	for {
		refresh := false
		select {
		case <-lifetime.Done():
			return true
		case <-client.Done():
			return true
		case event := <-client.Events():
			refresh = s.sourceEvent(src, g, event)
		case <-src.refresh:
			refresh = true
		case <-poll.C:
			refresh = true
		}
		if !refresh {
			continue
		}
		newest, err := readSourceView(lifetime, src, g)
		if err != nil {
			var api *rex.APIError
			if errors.As(err, &api) && (api.Code == "session_not_found" || api.Code == "not_found") {
				s.clearMissingSource(lifetime, src, g)
			}
			return true
		}
		s.mu.Lock()
		s.publishSourceViewLocked(src, g, newest)
		current := src.view
		s.mu.Unlock()
		s.claimWaiting(src, g)
		s.warmTitles(src, g, current)
	}
}

func (s *Service) clearMissingSource(ctx context.Context, src *source, g *generation) {
	ctx, cancel := context.WithTimeout(ctx, sourceTimeout)
	defer cancel()
	sessions, err := ListSessions(ctx, g.client)
	if err != nil {
		return // No authoritative evidence of deletion.
	}
	for _, session := range sessions {
		if session.ID == src.key.SessionID {
			return
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	src.epoch = nil
	src.view = &View{Session: Session{ID: src.key.SessionID}}
	src.titles = nil
	s.updateProjectsLocked(src)
}

func (s *Service) publishSourceViewLocked(src *source, g *generation, newest *View) {
	if newest == nil || src.epoch != g || !g.live() || newest.Revision <= src.view.Revision {
		return
	}
	src.view = newest
	g.reconcileClaimsLocked(newest)
	s.updateProjectsLocked(src)
}

func sessionArgs(src *source) map[string]string {
	return map[string]string{"session_id": src.key.SessionID}
}

func readSourceView(ctx context.Context, src *source, g *generation) (*View, error) {
	if !g.live() {
		return nil, errors.New("source disconnected")
	}
	ctx, cancel := context.WithTimeout(ctx, sourceTimeout)
	defer cancel()
	view, err := g.client.CallRaw(ctx, "session.view", sessionArgs(src))
	if err != nil {
		return nil, err
	}
	return projectedView(view.Payload, src.key.SessionID)
}

func (s *Service) updateProjectsLocked(src *source) {
	for p := range src.projects {
		s.reconcileLocked(p)
	}
}

func (s *Service) warmTitles(src *source, g *generation, v *View) {
	// On refresh, only fetch new terminals. Title changes for existing ones
	// come from their block events, not from periodic per-tab RPCs.
	live := make(map[string]bool)
	for _, w := range v.Windows {
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				live[b.ID] = true
			}
		}
	}
	s.mu.Lock()
	for id := range src.titles {
		if !live[id] {
			delete(src.titles, id)
		}
	}
	var queue []string
	for id := range live {
		if _, exists := src.titles[id]; !exists {
			queue = append(queue, id)
		}
	}
	s.mu.Unlock()
	if len(queue) == 0 {
		return
	}
	// Share a deadline so a large layout or a slow terminal cannot starve
	// the source event loop on every refresh.
	ctx, cancel := context.WithTimeout(g.lifetime, sourceTimeout)
	defer cancel()
	filled := make(map[string]titleParts, len(queue))
	for _, id := range queue {
		if ctx.Err() != nil || !g.live() {
			break
		}
		var info struct {
			Foreground processPart `json:"foreground"`
		}
		if callBlock(ctx, src, g, id, "process", nil, &info) != nil {
			continue
		}
		title := titleParts{Process: info.Foreground}
		if title.Process.Name == "" || title.Process.Cwd == "" {
			var pwd struct {
				Pwd string `json:"pwd"`
			}
			var name struct {
				Title string `json:"title"`
			}
			_ = callBlock(ctx, src, g, id, "pwd", nil, &pwd)
			_ = callBlock(ctx, src, g, id, "title", nil, &name)
			title.Pwd, title.Title = config.CleanLabel(pwd.Pwd), config.CleanLabel(name.Title)
		}
		title.Process.clean()
		filled[id] = title
	}
	if len(filled) == 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if src.epoch != g || !g.live() {
		return
	}
	for id, title := range filled {
		src.titles[id] = title
	}
	s.updateProjectsLocked(src)
}

func callBlock(ctx context.Context, src *source, g *generation, id, method string, arg, out any) error {
	request := map[string]any{"session_id": src.key.SessionID, "block_id": id, "method": method}
	if arg != nil {
		request["args"] = arg
	}
	return g.client.Call(ctx, "block.method", request, out)
}

type processPart struct {
	Name string `json:"name"`
	Cwd  string `json:"cwd"`
}

func (p *processPart) clean() { p.Name = config.CleanLabel(p.Name); p.Cwd = config.CleanLabel(p.Cwd) }

type titleParts struct {
	Process    processPart
	Pwd, Title string
}

func (t titleParts) String() string {
	name, cwd := t.Process.Name, t.Process.Cwd
	if name == "" {
		name = t.Title
	}
	if cwd == "" {
		cwd = t.Pwd
	}
	return titleFromProcess(name, cwd)
}

type sourceEvent struct {
	Type    string          `json:"type"`
	Payload json.RawMessage `json:"payload"`
}

type sessionEvent struct {
	SessionID string      `json:"session_id"`
	Event     sourceEvent `json:"event"`
}

type blockEvent struct {
	BlockID string          `json:"block_id"`
	Creator string          `json:"creator_name"`
	Name    string          `json:"name"`
	Payload json.RawMessage `json:"payload"`
}

func sessionNotification(id, kind string, payload json.RawMessage) sourceEvent {
	return sourceEvent{Type: "session_event", Payload: encode(sessionEvent{SessionID: id, Event: sourceEvent{Type: kind, Payload: payload}})}
}

type terminalEvent struct {
	Type    string          `json:"type"`
	Payload json.RawMessage `json:"payload"`
}

func (s *Service) sourceEvent(src *source, g *generation, msg rex.Message) bool {
	var e sourceEvent
	if json.Unmarshal(msg.Payload, &e) != nil {
		return false
	}
	if e.Type == "session_destroyed" {
		var removed struct {
			ID string `json:"session_id"`
		}
		return json.Unmarshal(e.Payload, &removed) == nil && removed.ID == src.key.SessionID
	}
	if e.Type != "session_event" {
		return false
	}
	var session sessionEvent
	if json.Unmarshal(e.Payload, &session) != nil || session.SessionID != src.key.SessionID {
		return false
	}
	switch session.Event.Type {
	case "session_view_changed", "session_destroyed", "session_moved":
		return true
	case "block_event":
		var b blockEvent
		if json.Unmarshal(session.Event.Payload, &b) != nil || b.Creator != terminalCreator || !terminalEvents[b.Name] {
			return false
		}
		s.publishBlockEvent(src, g, b)
	}
	return false
}

func (s *Service) publishBlockEvent(src *source, g *generation, b blockEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if src.epoch != g || !g.live() {
		return
	}
	var visible bool
	for _, w := range src.view.Windows {
		if w.block(b.BlockID) {
			visible = true
			break
		}
	}
	if !visible {
		return
	}
	var fields struct {
		Foreground processPart `json:"foreground"`
		Title      string      `json:"title"`
		Pwd        string      `json:"pwd"`
	}
	_ = json.Unmarshal(b.Payload, &fields)
	title := src.titles[b.BlockID]
	switch b.Name {
	case "process_changed":
		fields.Foreground.clean()
		title.Process = fields.Foreground
	case "title_changed":
		title.Title = config.CleanLabel(fields.Title)
	case "pwd_changed":
		title.Pwd = config.CleanLabel(fields.Pwd)
	}
	if title != src.titles[b.BlockID] {
		src.titles[b.BlockID] = title
		s.updateProjectsLocked(src)
	}
	b.Payload = safeEvent(b.Name, b.Payload, fields.Foreground)
	for p := range src.projects {
		if tab, ok := p.blocks[b.BlockID]; !ok || tab.src != src {
			continue
		}
		for peer := range s.peers {
			if peer.allEvents || peer.attached[p.cfg.ID] {
				peer.notify(sessionNotification(p.cfg.ID, "block_event", encode(b)))
			}
		}
	}
}

func safeEvent(kind string, raw json.RawMessage, process processPart) json.RawMessage {
	// Do not forward upstream client IDs, process invocation details, or
	// terminal-derived error strings.
	var in map[string]json.RawMessage
	_ = json.Unmarshal(raw, &in)
	out := map[string]any{}
	if kind == "process_changed" {
		var safe struct {
			Generation uint64 `json:"generation"`
			Foreground *struct {
				PID int `json:"pid"`
				UID int `json:"user_id"`
			} `json:"foreground"`
		}
		_ = json.Unmarshal(raw, &safe)
		out["generation"], out["foreground"] = safe.Generation, nil
		if safe.Foreground != nil {
			out["foreground"] = map[string]any{
				"pid": safe.Foreground.PID, "user_id": safe.Foreground.UID, "name": process.Name, "cwd": process.Cwd,
			}
		}
	}
	if kind == "size_changed" {
		out["owner"] = nil
	}
	fields := map[string][]string{
		"title_changed": {"title"}, "pwd_changed": {"pwd"}, "child_exited": {"exit_code"},
		"size_changed": {"columns", "rows", "cell_height_px", "cell_width_px"}, "progress_report": {"progress", "state"},
	}
	for _, k := range fields[kind] {
		if v := in[k]; len(v) > 0 {
			var str string
			if json.Unmarshal(v, &str) == nil {
				out[k] = config.CleanLabel(str)
			} else if len(v) <= 512 {
				out[k] = v
			}
		}
	}
	return encode(out)
}

func encode(v any) json.RawMessage { out, _ := json.Marshal(v); return out }
