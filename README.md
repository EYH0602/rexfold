# ReGroup

ReGroup is a native macOS terminal workspace (`Swift / AppKit + GhosttyKit`) that combines **Rex-level rendering and calm visual craft** with **Orca's four-level project hierarchy**:

```
Group -> Project -> Work Root (local or remote machines) -> Tabs
```

## Current Status

Gate 0 and Gate 1 are complete; Phase 2 vertical slice (`Swift/AppKit + GhosttyKit + Herdr 0.9.5 NDJSON bridge`) is underway:

| Gate | Verdict / Status | Summary |
| --- | --- | --- |
| **Gate 0A — `GhosttyKit`** ([spikes/ghosttykit/REPORT.md](spikes/ghosttykit/REPORT.md)) | **Conditional-Go** | Standalone Swift 6 split-pane Metal rendering verified (11 MB, ~99.5 MB RSS, 0.0% idle CPU); no custom I/O hook, requires helper bridge + AppKit glue. |
| **Gate 0B — Herdr `0.9.5`** ([spikes/herdr-attach/REPORT.md](spikes/herdr-attach/REPORT.md)) | **Conditional-Go (Backend #1)** | Same-PID detach/reattach, alt-screen restore, live resize, 102-method socket API, and `terminal session control` NDJSON stream verified in isolated `/tmp/` sandboxes. |
| **Gate 0C — Rex `1.0.1`** ([spikes/rex-snapshot/REPORT.md](spikes/rex-snapshot/REPORT.md)) | **No-Go for #1** (Conditional-Go #2) | `GHOSTSNP` matches `libghostty-vt` v1 format, but `rex block stream` is unimplemented, no `rex attach`, API jumped rev 19 → 31, and full `GhosttyKit` lacks snapshot import. |
| **Gate 1 — Design & Contracts** | **Complete** | **Option A** (aggregated Project tab bar + Work Root filtering + `⌘T` target picker), calm dark-mode tokens, domain/safety contracts, and **Apache-2.0** outbound recommendation. |

## Repository Map

- **Active plan:** [plans/motivation-plan.md](plans/motivation-plan.md)
- **Design & contracts:** [docs/ui-spec.md](docs/ui-spec.md) · [docs/sidebar-mockup.html](docs/sidebar-mockup.html) · [docs/contracts.md](docs/contracts.md) · [docs/licensing-inventory.md](docs/licensing-inventory.md)
- **Gate 0 reports:** [spikes/ghosttykit/REPORT.md](spikes/ghosttykit/REPORT.md) · [spikes/herdr-attach/REPORT.md](spikes/herdr-attach/REPORT.md) · [spikes/rex-snapshot/REPORT.md](spikes/rex-snapshot/REPORT.md) · [spikes/herdr-remote/REPORT.md](spikes/herdr-remote/REPORT.md)
- **Archived attempt:** [archive/rexfold/](archive/rexfold/) — earlier Go local-relay prototype archived on 2026-12-20; see [archive/rexfold/RETROSPECTIVE.md](archive/rexfold/RETROSPECTIVE.md).

## Build & Test (macOS, Xcode command-line tools)

```bash
./app/build.sh              # fetches pinned GhosttyKit (app/GhosttyKit.lock, SHA-256 verified) into app/.build/vendor, then builds ReGroup.app
./app/bridge/build.sh       # builds regroup-herdr-bridge
./app/test.sh               # Unit tests (no GhosttyKit, no visible window)
./app/scripts/run-sandbox.sh  # launches ReGroup against a disposable /tmp Herdr sandbox
python3 -I app/scripts/run-remote-sandbox.py --host HOST --remote-herdr /abs/path/herdr  # same, on a real SSH host
```

Set `GHOSTTY_XCFRAMEWORK=/path/to/GhosttyKit.xcframework` to build against a different copy (for example a source build of Ghostty).

Remote endpoints (`sshTarget` in `workspace.json`) connect through one `ssh -L` forward per host, using your `~/.ssh/config` with `BatchMode=yes`. ReGroup finds the remote socket with `herdr session list --json`; set `sessionName` to pick a named session, or `remoteSocketPath` to skip discovery.

If `workspace.json` cannot be read, is not valid, or repeats an endpoint, project or work root ID, ReGroup shows what is wrong and where, connects to nothing, and leaves the file as it is; fix it and press ⌘R. The same happens if the file named with `--config` does not exist; only without `--config` does a missing file mean a first launch.

You can edit `workspace.json` while ReGroup runs. Press ⌘R to load the edit: terminals on endpoints and tabs that you did not touch keep running, and endpoints with changed settings reconnect. ReGroup never saves over an edit it has not loaded. If it has something to save first, a strip above the terminals says so; the edited file then wins over the unsaved tab selection and tab order. If the edit is not valid, the session keeps running and the strip names the problem. Fields that ReGroup does not know are kept.
