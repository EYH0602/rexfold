package relay

import (
	"context"
	"slices"
	"sync"
	"time"

	"github.com/EYH0602/rexfold/internal/rex"
)

type owner struct {
	ID     string `json:"block_id"`
	Client string `json:"owner,omitempty"`
}

type ownership struct {
	Blocks []owner `json:"blocks"`
}

// A source sees one control client even when several virtual peers attach. A
// claim becomes visible only while that exact upstream generation owns it.
type claim struct {
	peer, project string
}

func (g *generation) virtualOwner(id, actual string) string {
	if g.live() && actual == g.clientID {
		return g.claims[id].peer
	}
	return ""
}

func (v *View) blockOwner(id string) (string, bool) {
	for _, w := range v.Windows {
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				if b.ID == id {
					return b.Owner, true
				}
			}
		}
	}
	return "", false
}

func (g *generation) reconcileClaimsLocked(view *View) {
	for id := range g.claims {
		// A direct client can take the pane while Rex keeps us in its queue.
		// virtualOwner hides this claim until RexFold actually owns it again.
		if _, found := view.blockOwner(id); !found {
			delete(g.claims, id)
		}
	}
	for id := range g.waiting {
		if _, found := view.blockOwner(id); !found {
			g.setWaiting(id, nil)
		}
	}
}

func (p *peer) ownership(method string, a arguments) (any, *rex.APIError) {
	if len(a.BlockIDs) == 0 || len(a.BlockIDs) > 64 || a.Mode != "" && a.Mode != "take" && a.Mode != "request" {
		return nil, bad("explicit pane IDs and an optional request or take mode are required")
	}
	type group struct {
		src   *source
		epoch *generation
		ids   []string
	}
	var groups []group
	index := map[*generation]int{}
	seen := map[string]bool{}
	for _, id := range a.BlockIDs {
		if seen[id] {
			return nil, bad("duplicate pane ID")
		}
		seen[id] = true
		a.BlockID = id
		t, e := p.target(a, "block")
		if e != nil {
			return nil, e
		}
		i, ok := index[t.epoch]
		if !ok {
			i = len(groups)
			index[t.epoch] = i
			groups = append(groups, group{src: t.src, epoch: t.epoch})
		}
		groups[i].ids = append(groups[i].ids, id)
	}
	result := ownership{Blocks: make([]owner, 0, len(a.BlockIDs))}
	ctx, cancel := context.WithTimeout(p.ctx, requestTimeout)
	defer cancel()
	for _, g := range groups {
		blocks, err := p.changeOwner(ctx, method, a.SessionID, g.src, g.epoch, g.ids, a.Mode, false)
		if err != nil {
			return nil, err
		}
		result.Blocks = append(result.Blocks, blocks...)
	}
	return result, nil
}

func (p *peer) changeOwner(ctx context.Context, method, project string, src *source, g *generation, ids []string, mode string, queuedOnly bool) ([]owner, *rex.APIError) {
	g.ownerCalls.Lock()
	defer g.ownerCalls.Unlock()
	s := p.service
	s.mu.Lock()
	if src.epoch != g || !g.live() || ctx.Err() != nil {
		s.mu.Unlock()
		return nil, offline()
	}
	take := method == "session.own_block"
	who := claim{peer: p.id, project: project}
	if queuedOnly {
		next, eligible := s.nextClaimLocked(src, g, ids[0])
		if next != who || eligible != p || g.claims[ids[0]].peer != "" {
			s.mu.Unlock()
			return nil, nil
		}
	}
	ask := make([]string, 0, len(ids))
	var queued []string
	released := false
	for _, id := range ids {
		local := g.claims[id]
		switch {
		case !take:
			g.removeWaiting(id, func(c claim) bool { return c.peer == p.id && c.project == project })
			if local.peer == p.id && local.project == project {
				if s.handoffLocked(src, g, id) {
					released = true
				} else {
					ask = append(ask, id)
				}
			}
		case mode != "request":
			ask = append(ask, id)
		case local.peer == p.id:
			// Our active claim or already-registered upstream request is enough.
		case local.peer != "" || len(g.waiting[id]) != 0 && g.waiting[id][0] != who:
			if !slices.Contains(g.waiting[id], who) {
				queued = append(queued, id)
			}
		default:
			ask = append(ask, id)
		}
	}
	if len(queued)+g.waitingCount > maxWaitingClaims {
		s.mu.Unlock()
		return nil, apiError(429, "ownership_queue_full", "the source ownership queue is full")
	}
	for _, id := range queued {
		g.setWaiting(id, append(g.waiting[id], who))
	}
	if released {
		s.updateProjectsLocked(src)
	}
	s.mu.Unlock()

	var reply ownership
	var fresh *View
	if len(ask) != 0 {
		req := map[string]any{"session_id": src.key.SessionID, "block_ids": ask}
		if take && mode != "" {
			req["mode"] = mode
		}
		// Exact, bounded explicit requests only; never ask Rex for every pane.
		if err := g.client.Call(ctx, method, req, &reply); err != nil {
			return nil, upstreamError(err)
		}
		fresh, _ = readSourceView(ctx, src, g)
		src.scheduleRefresh()
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if src.epoch != g || !g.live() {
		return nil, apiError(503, "source_unavailable", "ownership changed while the source disconnected")
	}
	if fresh != nil && fresh.Revision > src.view.Revision {
		src.view = fresh
		g.reconcileClaimsLocked(fresh)
	}
	acknowledged := make(map[string]bool, len(reply.Blocks))
	for _, b := range reply.Blocks {
		if !slices.Contains(ask, b.ID) {
			continue
		}
		acknowledged[b.ID] = true
		_, visible := src.view.blockOwner(b.ID)
		active := b.Client == g.clientID
		if take && visible && (active || mode == "request") {
			g.claims[b.ID] = who
			g.removeWaiting(b.ID, func(c claim) bool { return c.peer == who.peer })
		} else {
			delete(g.claims, b.ID)
		}
	}
	if len(ask) != 0 {
		s.updateProjectsLocked(src)
	}
	for _, id := range ask {
		if !acknowledged[id] || take && g.claims[id].peer != p.id {
			return nil, apiError(409, "ownership_not_recorded", "Rex did not record the requested pane ownership")
		}
	}
	result := make([]owner, 0, len(ids))
	for _, id := range ids {
		actual, _ := src.view.blockOwner(id)
		result = append(result, owner{ID: id, Client: g.virtualOwner(id, actual)})
	}
	return result, nil
}

// Detaching from one project leaves claims made through another project intact,
// even if both projects share the same upstream connection.
func (s *Service) releasePeer(id, project string) {
	type active struct {
		src   *source
		epoch *generation
	}
	s.mu.Lock()
	var live []active
	for _, src := range s.sources {
		if src.epoch.live() && (project == "" || src.projects[s.projects[project]]) {
			live = append(live, active{src, src.epoch})
		}
	}
	s.mu.Unlock()
	var workers sync.WaitGroup
	for _, a := range live {
		workers.Add(1)
		go func() {
			defer workers.Done()
			s.releaseSourceClaims(a.src, a.epoch, id, project)
		}()
	}
	workers.Wait()
}

func (s *Service) releaseSourceClaims(src *source, g *generation, id, project string) {
	g.ownerCalls.Lock()
	defer g.ownerCalls.Unlock()
	s.mu.Lock()
	if src.epoch != g || !g.live() {
		s.mu.Unlock()
		return
	}
	leaving := func(c claim) bool { return c.peer == id && (project == "" || c.project == project) }
	for b := range g.waiting {
		g.removeWaiting(b, leaving)
	}
	var disown []string
	changed := false
	for b, c := range g.claims {
		if !leaving(c) {
			continue
		}
		changed = true
		if !s.handoffLocked(src, g, b) {
			disown = append(disown, b)
			delete(g.claims, b)
		}
	}
	if changed {
		s.updateProjectsLocked(src)
	}
	s.mu.Unlock()
	if len(disown) == 0 || !g.live() {
		return
	}
	ctx, cancel := context.WithTimeout(g.lifetime, time.Second)
	defer cancel()
	defer src.scheduleRefresh()
	for start := 0; start < len(disown); start += 64 {
		end := min(start+64, len(disown))
		if err := g.client.Call(ctx, "session.disown_block", map[string]any{"session_id": src.key.SessionID, "block_ids": disown[start:end]}, nil); err != nil {
			g.client.Close() // Revokes uncertain upstream ownership without retry.
			return
		}
	}
}

const maxWaitingClaims = 512

func (g *generation) setWaiting(block string, next []claim) {
	g.waitingCount += len(next) - len(g.waiting[block])
	if len(next) == 0 {
		delete(g.waiting, block)
	} else {
		g.waiting[block] = next
	}
}

func (g *generation) removeWaiting(block string, remove func(claim) bool) {
	g.setWaiting(block, slices.DeleteFunc(g.waiting[block], remove))
}

func (s *Service) eligibleClaimLocked(src *source, block string, c claim) *peer {
	p := s.projects[c.project]
	tab, visible := p.blocks[block]
	if !visible || tab.src != src {
		return nil
	}
	for peer := range s.peers {
		if peer.id == c.peer && peer.ctx.Err() == nil {
			return peer
		}
	}
	return nil
}

func (s *Service) nextClaimLocked(src *source, g *generation, block string) (claim, *peer) {
	for len(g.waiting[block]) > 0 {
		queue := g.waiting[block]
		if peer := s.eligibleClaimLocked(src, block, queue[0]); peer != nil {
			return queue[0], peer
		}
		g.setWaiting(block, queue[1:])
	}
	return claim{}, nil
}

func (s *Service) handoffLocked(src *source, g *generation, block string) bool {
	next, peer := s.nextClaimLocked(src, g, block)
	if peer == nil {
		return false
	}
	// The upstream principal is unchanged, so transfer the existing claim
	// without a release/reacquire gap or changing upstream focus.
	g.claims[block] = next
	g.setWaiting(block, g.waiting[block][1:])
	return true
}

// A failed upstream ownership transition can leave a queue without a claim.
// Register the next eligible request rather than strand it.
func (s *Service) claimWaiting(src *source, g *generation) {
	type task struct {
		block, project string
		peer           *peer
	}
	s.mu.Lock()
	var next task
	if src.epoch == g && g.live() {
		for block := range g.waiting {
			if g.claims[block].peer == "" {
				if c, peer := s.nextClaimLocked(src, g, block); peer != nil {
					next = task{block, c.project, peer}
					break
				}
			}
		}
	}
	s.mu.Unlock()
	if next.peer == nil {
		return
	}
	ctx, cancel := next.peer.requestContext(g)
	_, err := next.peer.changeOwner(ctx, "session.own_block", next.project, src, g, []string{next.block}, "request", true)
	cancel()
	if err != nil {
		s.mu.Lock()
		g.removeWaiting(next.block, func(c claim) bool { return c.peer == next.peer.id && c.project == next.project })
		s.mu.Unlock()
	}
	src.scheduleRefresh()
}

func (s *Service) publishOwnerChangesLocked(project string, previous, current View) {
	if len(s.peers) == 0 {
		return
	}
	var old map[string]string
	for _, w := range previous.Windows {
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				if b.Owner != "" {
					if old == nil {
						old = make(map[string]string)
					}
					old[b.ID] = b.Owner
				}
			}
		}
	}
	emit := func(id, before, after string) {
		event := struct {
			ID       string `json:"block_id"`
			Previous string `json:"previous,omitempty"`
			Owner    string `json:"owner,omitempty"`
			Reason   string `json:"reason"`
		}{ID: id, Previous: before, Owner: after, Reason: "take"}
		if after == "" {
			event.Reason = "disown"
		}
		e := sessionNotification(project, "block_owner_changed", encode(event))
		for peer := range s.peers {
			if peer.subscribed || peer.attached[project] {
				peer.notify(e)
			}
		}
	}
	for _, w := range current.Windows {
		for _, l := range w.Layers {
			for _, b := range l.Blocks {
				if before := old[b.ID]; before != b.Owner {
					emit(b.ID, before, b.Owner)
				}
				delete(old, b.ID)
			}
		}
	}
	for id, before := range old {
		emit(id, before, "")
	}
}
