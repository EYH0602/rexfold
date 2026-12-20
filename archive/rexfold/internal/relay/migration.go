package relay

import (
	"context"
	"sync"
	"time"

	"github.com/EYH0602/rexfold/internal/rex"
)

// MigrationRoutes is the exact set of window/source and pane/window pairs
// expected in one project revision.
type MigrationRoutes struct {
	SessionID string            `json:"session_id"`
	Revision  uint64            `json:"revision"`
	Windows   map[string]string `json:"windows"` // window ID -> configured source ID
	Blocks    map[string]string `json:"blocks"`  // block ID -> window ID
}

func (p *peer) migrationRoutes(check MigrationRoutes) (any, *rex.APIError) {
	s := p.service
	s.mu.Lock()
	sources, err := p.migrationSnapshotLocked(check)
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithTimeout(p.ctx, 2*time.Second)
	defer cancel()
	var probes sync.WaitGroup
	results := make(chan *rex.APIError, len(sources))
	for _, source := range sources {
		probes.Add(1)
		go func() {
			defer probes.Done()
			view, err := readSourceView(ctx, source.src, source.generation)
			if err != nil {
				results <- apiError(503, "source_offline", "migration source did not reply through the replacement relay")
			} else if view.Revision != source.revision {
				results <- apiError(409, "migration_routes_changed", "an upstream layout changed during verification")
			}
		}()
	}
	probes.Wait()
	select {
	case err := <-results:
		return nil, err
	default:
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.projects[check.SessionID].view.Revision != check.Revision {
		return nil, apiError(409, "migration_routes_changed", "the replacement layout changed during verification")
	}
	for _, source := range sources {
		if source.src.epoch != source.generation || !source.generation.live() {
			return nil, apiError(503, "source_offline", "migration source connection changed during verification")
		}
		if source.src.view.Revision != source.revision {
			return nil, apiError(409, "migration_routes_changed", "an upstream layout changed during verification")
		}
	}
	return struct{}{}, nil
}

type migrationSource struct {
	src        *source
	generation *generation
	revision   uint64
}

func (p *peer) migrationSnapshotLocked(check MigrationRoutes) ([]migrationSource, *rex.APIError) {
	s := p.service
	proj := s.projects[check.SessionID]
	if proj == nil || !p.attached[check.SessionID] {
		return nil, missing("attached project not found")
	}
	sources := make([]migrationSource, 0, len(proj.cfg.Sources))
	for _, cfg := range proj.cfg.Sources {
		source := s.sources[cfg.Key()]
		if !source.epoch.live() {
			return nil, apiError(503, "source_offline", "migration source is not online through the replacement relay")
		}
		sources = append(sources, migrationSource{source, source.epoch, source.view.Revision})
	}
	if check.Revision != proj.view.Revision || len(check.Windows) != len(proj.windows) || len(check.Blocks) != len(proj.blocks) {
		return nil, apiError(409, "migration_routes_changed", "live project revision or route count does not match the migration")
	}
	for id, source := range check.Windows {
		if t, ok := proj.windows[id]; !ok || t.ref.Source != source {
			return nil, apiError(409, "migration_routes_changed", "a migrated tab does not route to its saved source")
		}
	}
	for id, window := range check.Blocks {
		if t, ok := proj.blocks[id]; !ok || t.ref.Window != window || t.ref.Source != check.Windows[window] {
			return nil, apiError(409, "migration_routes_changed", "a migrated pane does not route to its saved tab and source")
		}
	}
	return sources, nil
}
