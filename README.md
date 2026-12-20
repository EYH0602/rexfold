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
- **Gate 0 reports:** [spikes/ghosttykit/REPORT.md](spikes/ghosttykit/REPORT.md) · [spikes/herdr-attach/REPORT.md](spikes/herdr-attach/REPORT.md) · [spikes/rex-snapshot/REPORT.md](spikes/rex-snapshot/REPORT.md)
- **Archived attempt:** [archive/rexfold/](archive/rexfold/) — earlier Go local-relay prototype archived on 2026-12-20; see [archive/rexfold/RETROSPECTIVE.md](archive/rexfold/RETROSPECTIVE.md).
