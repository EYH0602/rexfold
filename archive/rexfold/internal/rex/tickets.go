package rex

import (
	"context"
	"crypto/rand"
	"errors"
	"sync"
	"time"
)

const maxTicketLifetime = time.Minute

var (
	ErrTicketCapacity    = errors.New("too many pending Rex terminal tickets")
	ErrTicketUnavailable = errors.New("unknown, expired, or revoked Rex terminal ticket")
)

// TicketStore holds at most capacity outstanding grants. Each grant is usable
// once, expires no later than its upstream ticket, and is revoked with its route.
type TicketStore struct {
	mu       sync.Mutex
	capacity int
	pending  map[Ticket]*pendingTicket
}

type pendingTicket struct {
	route   TerminalRoute
	expires time.Time
	stop    func() bool
	cancel  context.CancelFunc
}

func NewTicketStore(capacity int) *TicketStore {
	return &TicketStore{capacity: capacity, pending: make(map[Ticket]*pendingTicket)}
}

// Issue creates a downstream grant for the given route. upstreamExpiry is the
// deadline for using the upstream ticket, not for the resulting data stream.
// Anchor it to the start of the upstream data.connect call plus expires_in_ms.
func (s *TicketStore) Issue(route TerminalRoute, upstreamExpiry time.Time) (DataTicket, error) {
	var id Ticket
	rand.Read(id[:])

	s.mu.Lock()
	defer s.mu.Unlock()
	if route.Lifetime == nil || route.Lifetime.Err() != nil {
		return DataTicket{}, ErrTicketUnavailable
	}
	now := time.Now()
	if end, ok := route.Lifetime.Deadline(); ok && end.Before(upstreamExpiry) {
		upstreamExpiry = end
	}
	ttl := min(upstreamExpiry.Sub(now), maxTicketLifetime).Truncate(time.Millisecond)
	if ttl <= 0 {
		return DataTicket{}, ErrTicketUnavailable
	}
	if len(s.pending) == s.capacity {
		// Expiry callbacks run asynchronously. Reclaim stale slots even when
		// their callbacks have not acquired the lock yet.
		for id, grant := range s.pending {
			if !grant.available(now) {
				s.removeLocked(id, grant)
			}
		}
	}
	if len(s.pending) >= s.capacity {
		return DataTicket{}, ErrTicketCapacity
	}
	if _, exists := s.pending[id]; exists {
		return DataTicket{}, errors.New("Rex terminal ticket collision")
	}
	grant := &pendingTicket{route: route, expires: now.Add(ttl)}
	expiry, cancel := context.WithDeadline(route.Lifetime, grant.expires)
	grant.cancel = cancel
	grant.stop = context.AfterFunc(expiry, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.pending[id] == grant {
			delete(s.pending, id)
		}
	})
	s.pending[id] = grant
	return DataTicket{Ticket: id.String(), ExpiresInMS: uint32(ttl.Milliseconds())}, nil
}

// Consume atomically uses a grant and can be passed to RelayTerminal as the
// ticket resolver. The returned route retains its own independent lifetime.
func (s *TicketStore) Consume(ctx context.Context, id Ticket) (TerminalRoute, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return TerminalRoute{}, err
	}
	grant := s.pending[id]
	if grant == nil {
		return TerminalRoute{}, ErrTicketUnavailable
	}
	s.removeLocked(id, grant)
	if !grant.available(time.Now()) {
		return TerminalRoute{}, ErrTicketUnavailable
	}
	return grant.route, nil
}

func (g *pendingTicket) available(now time.Time) bool {
	return now.Before(g.expires) && g.route.Lifetime.Err() == nil
}

func (s *TicketStore) removeLocked(id Ticket, grant *pendingTicket) {
	delete(s.pending, id)
	grant.stop()
	grant.cancel()
}
