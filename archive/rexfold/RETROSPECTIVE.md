# RexFold Retrospective (Archived 2026-12-20)

RexFold was the first attempt in `ReGroup` to manage one project across multiple machines inside native `Rex.app`. It was merged from `feat/rexfold` into `main` and archived here intact (including its `.github/workflows/macos.yml`, Go code, tests, docs, and release scripts). The untracked compiled binary `rexfold` was removed and can be rebuilt from this directory with `go build -o ./rexfold ./cmd/rexfold`.

## What It Tried

Run a local macOS Go relay (`127.0.0.1`, same-UID peer admission + no-`Origin` check) that exposed a virtual **Projects** Host to `Rex.app`. Each Project appeared as one Session whose flat tab bar aggregated terminal tabs from multiple upstream Rex Servers (tested against Rex Server `0.1.0-preview.23`, API revision 19).

## Why It Was Archived

1. **Structural ceiling (2 levels instead of 4):** `Rex.app` is closed-source and fixes its sidebar to `Host -> Session`. It could not express `Group -> Project -> Work Root (per machine/branch) -> Tabs`.
2. **Proxy complexity and bugs:** Inserting a relay between `Rex.app` and upstream Rex Servers duplicated control state, tab order, focus, close-target locking, ownership, and reconnection handling (`internal/relay/`), producing a large, brittle bug surface.
3. **Poor user experience:** Requiring every user to install, configure, start, and maintain a separate local LaunchAgent server and manually add a loopback Host made onboarding fragile and unpleasant.
4. **Protocol fragility:** Wire behavior was pinned to preview-era Rex Server API revision 19, while native `Rex.app` acceptance checks remained incomplete.

## What Remains Reusable

- **`internal/rex/`**: Original Go implementation and regression tests for Rex Server control envelopes, tickets, and terminal WebSocket frames (see `PROVENANCE.md` for protocol references and licensing notes).
- **Clear negative constraints**: Any future attempt should avoid hijacking `Rex.app` via Lua/Block plugins or inserting a standalone local relay daemon.
- **License reminder**: `PROVENANCE.md` records that no outbound license has been selected yet for the original RexFold files.
