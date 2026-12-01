package relay

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/EYH0602/rexfold/internal/admission"
	"github.com/EYH0602/rexfold/internal/config"
	"github.com/EYH0602/rexfold/internal/rex"
)

type Service struct {
	cfg            config.Config
	store          config.Store
	configHash     string
	instance       string
	started        time.Time
	ctx            context.Context
	mu             sync.Mutex
	sources        map[config.SourceKey]*source
	projects       map[string]*project
	peers          map[*peer]bool
	seq            atomic.Uint64
	tickets        *rex.TicketStore
	promptDuration time.Duration
}

func Run(ctx context.Context, store config.Store) error {
	return serve(ctx, store, promptTimeout)
}

func serve(ctx context.Context, store config.Store, promptDuration time.Duration) error {
	cfg, err := store.Load()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	s := &Service{cfg: cfg, store: store, configHash: store.Fingerprint(cfg), instance: config.NewID(""), started: time.Now().UTC(), ctx: ctx,
		sources: map[config.SourceKey]*source{}, projects: map[string]*project{}, peers: map[*peer]bool{}, tickets: rex.NewTicketStore(512), promptDuration: promptDuration}
	for _, p := range cfg.Projects {
		state, err := store.LoadState(p.ID)
		if err != nil {
			return fmt.Errorf("project %q: %w", p.Name, err)
		}
		p := &project{cfg: p, state: state, view: View{Session: Session{p.ID, p.Name}, Revision: 1, Windows: []Window{}}}
		s.projects[p.cfg.ID] = p
		for _, c := range p.cfg.Sources {
			key := c.Key()
			if s.sources[key] == nil {
				endpoint, err := rex.ParseEndpoint(key.Address)
				if err != nil {
					return err
				}
				s.sources[key] = &source{key: key, id: key.ID(), endpoint: endpoint, projects: map[*project]bool{}, refresh: make(chan struct{}, 1)}
			}
			s.sources[key].projects[p] = true
		}
	}
	l, err := net.Listen("tcp4", cfg.Address())
	if err != nil {
		return fmt.Errorf("fixed RexFold address %s is unavailable: %w", cfg.Address(), err)
	}
	defer l.Close()
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+rex.ControlPath, s.control)
	mux.HandleFunc("GET "+rex.DataPath, s.data)
	httpServer := &http.Server{Handler: admission.Local(netip.MustParseAddrPort(cfg.Address()), mux),
		ReadHeaderTimeout: 3 * time.Second, IdleTimeout: 5 * time.Second, MaxHeaderBytes: 16 << 10,
		BaseContext: func(net.Listener) context.Context { return ctx }}
	stop := context.AfterFunc(ctx, func() { _ = httpServer.Close() })
	defer stop()
	var workers sync.WaitGroup
	for _, source := range s.sources {
		workers.Add(1)
		go func() { defer workers.Done(); s.supervise(source) }()
	}
	err = httpServer.Serve(l)
	cancel()
	workers.Wait()
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func (s *Service) data(w http.ResponseWriter, r *http.Request) {
	_ = rex.RelayTerminal(s.ctx, w, r, s.tickets.Consume)
}

func (s *Service) sessions() Sessions {
	out := Sessions{Sessions: make([]Session, 0, len(s.cfg.Projects))}
	for _, p := range s.cfg.Projects {
		out.Sessions = append(out.Sessions, Session{p.ID, p.Name})
	}
	return out
}

// Status is read by start over the same authenticated control path as the app.
type Status struct {
	HostID      string           `json:"host_id"`
	InstanceID  string           `json:"instance_id"`
	PID         int              `json:"pid"`
	Started     time.Time        `json:"started_at"`
	Count       int              `json:"session_count"`
	ExitEmpty   bool             `json:"exit_empty"`
	Revision    int              `json:"api_revision"`
	MinRevision int              `json:"api_min_revision"`
	Config      map[string]any   `json:"config"`
	Tailscale   map[string]any   `json:"tailscale"`
	Listeners   []map[string]any `json:"listeners"`
}

func (s *Service) status() Status {
	return Status{HostID: s.cfg.HostID, InstanceID: s.instance, PID: os.Getpid(), Started: s.started, Count: len(s.cfg.Projects),
		Revision: rex.MaxRevision, MinRevision: rex.MinRevision, Config: map[string]any{"generation": 1, "hash": s.configHash},
		Tailscale: map[string]any{"state": "disabled", "allow_tailnet_members": false},
		Listeners: []map[string]any{{"endpoint": s.cfg.Address(), "addresses": []string{s.cfg.Address()}, "admission": "peer_credentials", "primary": true, "transport": "tcp"}}}
}

func (s *Service) creatorLocked() Creator {
	for _, p := range s.cfg.Projects {
		for _, c := range p.Sources {
			if creator := s.sources[c.Key()].creator; creator != nil {
				out := *creator
				out.HostID = s.cfg.HostID
				return out
			}
		}
	}
	return starterCreator(s.cfg.HostID)
}

func (s *Service) reportPersistence(p *project, err error) {
	log.Printf("project %s: unable to persist tab state: %v", p.cfg.ID, err)
}

func apiError(status int, code, message string) *rex.APIError {
	return &rex.APIError{Status: status, Code: code, Message: message}
}

func bad(message string) *rex.APIError         { return apiError(400, "bad_request", message) }
func missing(message string) *rex.APIError     { return apiError(404, "not_found", message) }
func unsupported(message string) *rex.APIError { return apiError(400, "not_supported", message) }
func offline() *rex.APIError {
	return apiError(503, "source_offline", "the selected source is offline or has changed; no request was sent")
}

func upstreamError(err error) *rex.APIError {
	var api *rex.APIError
	if errors.As(err, &api) {
		return apiError(api.Status, api.Code, config.CleanLabel(api.Message))
	}
	return apiError(503, "source_unavailable", "upstream reply unavailable; operation may have executed and was not retried")
}

func (s *Service) defaultKeymap() map[string]any {
	return map[string]any{"actions": []any{}, "bindings": []any{}, "diagnostics": []any{}, "modes": []any{},
		"config": map[string]any{"path": "", "exists": false, "generation": 1, "instance_id": s.instance, "hash": ""}}
}
