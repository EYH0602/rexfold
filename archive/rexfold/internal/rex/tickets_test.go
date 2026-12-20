package rex

import (
	"context"
	"errors"
	"testing"
	"time"
)

func TestTicketStoreCapacityAndRevocation(t *testing.T) {
	store := NewTicketStore(1)
	lifetime, revoke := context.WithCancel(t.Context())
	defer revoke()
	original := TerminalRoute{Ticket: Ticket{1}, Lifetime: lifetime}
	other := TerminalRoute{Ticket: Ticket{2}, Lifetime: t.Context()}
	deadline := time.Now().Add(time.Minute)
	old := issueFixtureTicket(t, store, original, deadline)
	if _, err := store.Issue(other, deadline); !errors.Is(err, ErrTicketCapacity) {
		t.Fatalf("live ticket did not count toward capacity: %v", err)
	}
	revoke()
	fresh := issueFixtureTicket(t, store, other, deadline)
	if _, err := store.Consume(t.Context(), old); !errors.Is(err, ErrTicketUnavailable) {
		t.Fatalf("revoked ticket remained valid: %v", err)
	}
	route, err := store.Consume(t.Context(), fresh)
	if err != nil || route.Ticket != other.Ticket || route.Lifetime != other.Lifetime {
		t.Fatalf("fresh ticket did not resolve to its own route: %v", err)
	}
	issueFixtureTicket(t, store, other, deadline)
}

func TestTicketStoreExpiresAndReclaimsCapacity(t *testing.T) {
	store := NewTicketStore(1)
	route := TerminalRoute{Lifetime: t.Context()}
	if _, err := store.Issue(route, time.Now()); !errors.Is(err, ErrTicketUnavailable) {
		t.Fatalf("accepted an expired upstream grant: %v", err)
	}
	deadline := time.Now().Add(150 * time.Millisecond)
	old := issueFixtureTicket(t, store, route, deadline)
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	<-timer.C
	fresh := issueFixtureTicket(t, store, route, time.Now().Add(time.Minute))
	if _, err := store.Consume(t.Context(), old); !errors.Is(err, ErrTicketUnavailable) {
		t.Fatalf("expired ticket remained valid: %v", err)
	}
	if _, err := store.Consume(t.Context(), fresh); err != nil {
		t.Fatalf("expired ticket blocked a new grant: %v", err)
	}
}

func TestTicketStoreConsumesAtomically(t *testing.T) {
	store := NewTicketStore(1)
	route := TerminalRoute{Ticket: Ticket{7}, Lifetime: t.Context()}
	id := issueFixtureTicket(t, store, route, time.Now().Add(time.Minute))
	start := make(chan struct{})
	results := make(chan error, 2)
	for range 2 {
		go func() {
			<-start
			_, err := store.Consume(t.Context(), id)
			results <- err
		}()
	}
	close(start)
	var successes, unavailable int
	for range 2 {
		switch err := <-results; {
		case err == nil:
			successes++
		case errors.Is(err, ErrTicketUnavailable):
			unavailable++
		default:
			t.Fatal(err)
		}
	}
	if successes != 1 || unavailable != 1 {
		t.Fatalf("ticket was not single-use across concurrent streams: %d successes", successes)
	}
}

func issueFixtureTicket(t *testing.T, store *TicketStore, route TerminalRoute, deadline time.Time) Ticket {
	t.Helper()
	grant, err := store.Issue(route, deadline)
	if err != nil {
		t.Fatal(err)
	}
	ticket, err := ParseTicket(grant.Ticket)
	if err != nil {
		t.Fatal(err)
	}
	if grant.ExpiresInMS == 0 {
		t.Fatal("fresh ticket advertised immediate expiry")
	}
	return ticket
}
