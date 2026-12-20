# ReGroup: Motivation & Plan

**Date:** 2026-12-20
**Status:** Gate 0 & Gate 1 complete — Phase 2 vertical slice greenlit (`Swift/AppKit + GhosttyKit + Herdr 0.9.5 NDJSON bridge`)

## 1. Motivation

I like **Rex's UI/UX craft**, especially its rendering quality, color palette, split-pane ergonomics, and restrained typography. At the same time, Rex's session model (`Host -> Session`) does not match how I work across projects and machines.

What I actually want is **Orca's four-level sidebar hierarchy**:

```
Group (e.g., misc, ARA, Pae)
  └── Project (e.g., DissClaimer, Lara-dev, ReGroup)
        └── Work Root / directory (across local & remote machines, e.g., Local Mac, remote server)
              └── Tabs (multiple tabs per view / project)
```

Key workflow requirements:
- Organize by **project**, not by **machine**. The same project living on three machines should be managed together rather than scattered across three host sections.
- Support **persistent sessions** and **agent activity states** (working, waiting, done). However, persistence and activity are now table stakes (Rex Server, Herdr, and Orca all provide them).
- The **real differentiator** is visual and interaction craft: crisp GPU rendering, calm palette, restrained density, and responsive split panes.

There is no immediate urgency to ship — Orca covers daily work today — which gives us room to pick the right architecture instead of patching around the wrong host app.

## 2. Lessons from the Archived Attempt (RexFold)

The first attempt (`archive/rexfold/`, merged from `feat/rexfold` into `main` on 2026-12-20) built a Go local relay that exposed a virtual **Projects** Host to native `Rex.app`. It worked against Rex Server `0.1.0-preview.23` (API revision 19) in wire tests, but failed as a product:

1. **Capped at 2 levels:** `Rex.app` is closed-source and enforces `Host -> Session`. It cannot represent `Group -> Project -> Work Root -> Tabs`.
2. **High bug surface from proxying:** Mirroring layouts, focus, tab order, close-target locking, ownership, and reconnection through a middleman relay (`archive/rexfold/internal/relay/`) created persistent bugs and edge cases.
3. **Poor UX:** Users had to run and maintain a separate local server (LaunchAgent) and manually register a loopback Host.
4. **Incomplete native validation:** Native `Rex.app` acceptance testing was never completed before the architectural ceiling became clear.

What remains valuable: `archive/rexfold/internal/rex/` contains verified protocol knowledge and tests for Rex Server's control and terminal WebSocket transport. See [archive/rexfold/RETROSPECTIVE.md](../archive/rexfold/RETROSPECTIVE.md).

## 3. Approaches Considered & Ruled Out

| Approach | Why Ruled Out |
| --- | --- |
| **Rex plugin (Lua / Block)** | Public Lua (`init.lua`, `rex do`) and Block plugins cannot replace or extend `Rex.app`'s native sidebar tree. At best they offer a quick-jump picker. |
| **Continuing RexFold relay** | Permanently limited to 2 levels, keeps the fragile relay layer, and forces users to manage an extra local daemon. |
| **Forking cross-platform third-party Rex clients** (e.g., `rex-rune`, `rexorz`) | Faster to connect to Rex Server, but non-native UI stacks are unlikely to deliver the exact macOS rendering, color, and typography craft that motivates this project. |
| **Bare `libghostty-vt` + custom renderer** | `libghostty-vt` provides VT parsing, screen state, scrollback, and reflow, not Metal rendering, glyph atlas, ligatures, IME, selection, or split feel. Rebuilding those from scratch recreates the hardest part we want to inherit. |

## 4. Proposed Direction

Build a **native macOS client (Swift / AppKit + SwiftUI)** that separates craft from persistence:

1. **Terminal surface & rendering — Full `libghostty` / `GhosttyKit` (MIT):**
   Rex itself shares Ghostty's rendering foundation. Embedding `GhosttyKit` gives us Metal GPU rendering, CoreText font shaping, theme/color engine, and native macOS surface behavior out of the box (similar to existing community macOS apps such as `lmux`, `Calyx`, and `Sidegeist`).
2. **Application chrome — Native AppKit/SwiftUI:**
   Focus design effort where it differentiates: the four-level sidebar, restrained typography, subtle dividers, spacing/density discipline, calm color tokens, and smooth split-pane interactions.
3. **Persistence & activity backend — Direct client connection, zero external local relay:**
   Keep existing persistent backends rather than inventing a new server daemon. The app should connect directly from inside the client (no separate LaunchAgent relay for users to start). Start with a single concrete backend while avoiding premature multi-backend over-abstraction, keeping an adapter boundary clean enough to add another backend (e.g., Herdr) later.

### Architecture Sketch

```
┌───────────────────────────────────────────────────────────┐
│  Native macOS App (Swift / AppKit + SwiftUI)              │
│  ┌─────────────────────┬───────────────────────────────┐  │
│  │ 4-level Sidebar     │ Split Panes + Tabs            │  │
│  │ Group               │ ┌─────────────┬─────────────┐ │  │
│  │  └─ Project         │ │ GhosttyKit  │ GhosttyKit  │ │  │
│  │      └─ Work Root   │ │  surface    │  surface    │ │  │
│  └─────────────────────┴─┴─────────────┴─────────────┴─┘  │
│                        │                                  │
│         Thin internal session adapter (no daemon)         │
└────────────────────────┼──────────────────────────────────┘
                         │ direct local/remote connections
        ┌────────────────┼────────────────┐
        ▼                ▼                ▼
   Local backend    Remote host A    Remote host B
  (Rex Server /    (Rex Server /    (Rex Server /
     Herdr)           Herdr)           Herdr)
```

## 5. Decisions Resolved (Gate 0 & Gate 1)

| Question | Decision | Grounding |
| --- | --- | --- |
| **Q1. Restraint vs. density in 4-level sidebar** | Enforce a strict **Restraint Budget** (at rest: max 1 chevron + 1 label + 1 quiet trailing dot or count; secondary metadata like branch, path, timers, and actions reveal on hover/selection). | [docs/ui-spec.md](../docs/ui-spec.md) · [docs/sidebar-mockup.html](../docs/sidebar-mockup.html) |
| **Q2. Project click behavior (Option A vs. B)** | **Option A — Aggregated Project tab bar + Work Root filtering**, persistent subtle host markers, and an explicit `⌘T` target picker when unfiltered. | [docs/ui-spec.md](../docs/ui-spec.md#2-project-click-behavior-option-a-vs-option-b) |
| **Q3. `GhosttyKit` I/O boundary** | **Conditional-Go on `GhosttyKit` + thin helper bridge per surface.** `src/termio/backend.zig` has only `Kind = enum { exec }`, so no custom I/O hook exists without forking. Launch a PTY bridge command (`regroup-herdr-bridge`) per surface. | [spikes/ghosttykit/REPORT.md](../spikes/ghosttykit/REPORT.md) |
| **Q4. First backend choice** | **Herdr `0.9.5` (Conditional-Go) via `terminal session control` NDJSON** (avoids PTY `ctrl+b q` conflict and `SIGHUP` lock leak). **Rex `1.0.1` is No-Go for Backend #1** (Conditional-Go as future Backend #2). | [spikes/herdr-attach/REPORT.md](../spikes/herdr-attach/REPORT.md) · [spikes/rex-snapshot/REPORT.md](../spikes/rex-snapshot/REPORT.md) |
| **Q5. Scope & licensing** | Keep MVP single-backend (no premature plugin layer). Recommend **Apache-2.0** for new ReGroup Swift code (matches `herdrdev/herdr`, compatible with MIT `GhosttyKit`); resolve unlicensed `archive/rexfold/` before public release; never bundle closed-source Rex binaries. | [docs/licensing-inventory.md](../docs/licensing-inventory.md) |

## 6. Gate 0 & Gate 1 Results

| Gate / Experiment | Verdict | Verified Key Findings |
| --- | --- | --- |
| **Gate 0A — `GhosttyKit` Embedding** ([report](../spikes/ghosttykit/REPORT.md)) | **Conditional-Go** | Standalone Swift 6 / AppKit app compiled cleanly via `xcrun swiftc -swift-version 6` (**11 MB**, **~99.5 MB RSS**, **0.0% idle CPU**, 2 Metal split panes). Source build (`v1.4.0`, Zig `0.17.1`) hit 249/257 steps in 1m 32s; blocked only on optional Xcode `MetalToolchain`. Must handle Swift 6 `nonisolated` free-function callbacks, no premature `wantsLayer = true`, `opts.command` wrapping, terminfo bundling, and substantial AppKit glue (9,455 lines in Ghostty `v1.4.0`). |
| **Gate 0B — Herdr `0.9.5` Attach & Activity** ([report](../spikes/herdr-attach/REPORT.md)) | **Conditional-Go (Backend #1)** | Isolated `/tmp/hs-*` tests verified alt-screen TUI restoration, live `SIGWINCH` resizes, non-reused `terminal_id`/`pane_id`, and identical PID across 5 rapid detach/reattach cycles. Discovered `terminal session control` / `observe` NDJSON streams + 102-method socket API & live `events.subscribe` activity. Avoided PTY `terminal attach` pitfalls (`SIGHUP` holds exclusive lock >2s, `--takeover` flag-order bug, `ctrl+b q` conflict). Remote SSH verified on 2026-12-20 against `oncology` ([report](../spikes/herdr-remote/REPORT.md)): one `ssh -L` forward of `herdr.sock` + `herdr-client.sock` carries snapshot/RPC (~120 ms) and terminal streams (first byte 0.3 s, same PID across reattach, conflict exit 10); per-attach SSH exec costs 10–17 s there, so avoid it. |
| **Gate 0C — Rex `1.0.1` `GHOSTSNP` & SSH** ([report](../spikes/rex-snapshot/REPORT.md)) | **No-Go for #1** (Conditional-Go #2) | Tested disposable Rex `1.0.1` (API jumped rev `19 → 31`). `GHOSTSNP` matches Ghostty v1.4.0's `libghostty-vt` v1 snapshot format (CRC32C verified) with trailing `\x1b_rex1;<nonce>;` APCs, and CLI `ssh://` now exists. However, `rex block stream` is **unimplemented**, there is no `rex attach`, `/api/data` ignores raw client→server input (writes go over `/api/control` RPC), resume `0x02` returned reject `0x82 0x03`, and full `GhosttyKit` lacks snapshot import or custom I/O hooks. |
| **Gate 1 — Design, Contracts & Licensing** | **Complete** | [docs/ui-spec.md](../docs/ui-spec.md), [docs/sidebar-mockup.html](../docs/sidebar-mockup.html), [docs/contracts.md](../docs/contracts.md), and [docs/licensing-inventory.md](../docs/licensing-inventory.md) lock calm dark-mode tokens, Option A interaction rules, close-target ID pinning, offline write blocking, SSH trust rules, orthogonal connectivity/activity enums, and licensing posture. |

## 7. Phase 2 Direction — First Vertical Slice (In Progress)

Build the first live end-to-end native macOS slice under `app/` against strictly isolated `/tmp/` Herdr sandboxes:
1. **`app/bridge/` (`regroup-herdr-bridge`)**: Swift 6 helper wrapping `herdr terminal session control` / `observe` NDJSON with strict non-zero exit codes (`10` conflict, `11` closed, `12` transport, `13` protocol/args), clean `terminal.release` on `SIGTERM`/`SIGINT`/EOF, and OpenSSH `BatchMode=yes` + `StrictHostKeyChecking=yes` support.
2. **`app/ReGroup/`**: Native Swift 6 / AppKit shell with calm 4-level sidebar, Option A aggregated tab bar + Work Root filtering, live `GhosttyKit` split panes, `⌘T` target picker, `⌘W` pinned close-target confirmation, `⌘D` splits, `⌘K` switcher, offline/conflict overlays, and atomic local metadata persistence.

### Explicit Non-Goals for MVP
- Cross-machine process migration or dragging panes between tabs/hosts.
- Windows, Linux, or iOS clients.
- Full plugin/extension marketplace or Lua compatibility layer.
- Bundling or redistributing closed-source Rex binaries.
- Rewriting a server-side terminal multiplexer daemon from scratch.

## 8. Codex (`gpt-6.3-astra`) Review Summary (2026-12-20)

Codex reviewed this plan read-only against `archive/rexfold/` and external docs (Rex, Ghostty, Herdr). Overall verdict: **product direction is sound, architecture is prematurely confident — revise before Gate 0.**

### Key Discrepancies & Blind Spots Caught
1. **`GhosttyKit` is an internal API, not a stable SDK:** Ghostty's `include/ghostty.h` discourages external use, and `SurfaceView_AppKit.swift` implements substantial focus/keyboard/IME glue. Budget for version pinning and ongoing maintenance.
2. **RexFold proved transport, not terminal restoration:** `archive/rexfold/internal/rex/integration_test.go:61-169` verifies control RPC (`session.attach` -> `session.own_block` -> `data.connect`) and a separate binary WebSocket starting with a `GHOSTSNP\x01\x00` snapshot plus nonce-tagged resize APCs (`\x1b_rex1;<nonce>;`). `terminal.go:115-119` forwards frames opaquely. ReGroup must solve **restoring that snapshot**; Rex CLI documents `block stream`, not an interactive `rex attach`.
3. **Activity states are not automatically portable:** Rex depends on program-reported status; Herdr also uses detection and seen-state semantics. Define `unknown`, `stale`, `blocked`, and `completed` explicitly before designing indicators.
4. **Remote access / SSH is unsolved:** `archive/rexfold/internal/rex/endpoint.go:35-54` supports only `unix`, `http(s)`, and `ws(s)` (no SSH), and Rex recommends SSH because its network trust model lacks independent caller authentication.

### Codex Recommendations on Open Decisions
- **Q2 (Option A vs. B):** **Option A (aggregated Project tab bar) with Work Root filtering**, persistent host labels, and an explicit target picker when creating new tabs — preserving cross-machine aggregation as the core workflow.
- **Q3 (I/O boundary):** **PTY attach first** (decoupling lifecycle/activity control from terminal presentation). Avoid custom Ghostty I/O unless a proven limitation justifies maintaining a fork.
- **Q4 (First backend):** **Herdr first** (`herdr 0.9.5` is installed locally and documents direct `terminal attach`). Validate SSH attachment, escape-key interception, and exclusive ownership. Keep Rex as a candidate if `GHOSTSNP` snapshot restoration proves tractable.

### Five Changes to Make Before Starting Gate 0
1. Split Gate 0 into three independent experiments: (a) `GhosttyKit` embedding, (b) local session attachment, and (c) remote recovery. Drop the combined 1–2-day estimate.
2. Require faithful restoration of an existing running TUI, scrollback, resize, IME, clipboard, and reconnect **without process restart**.
3. Specify stable backend IDs, detach vs. terminate semantics, ownership conflicts, and offline write restrictions (retaining RexFold's close-target ID pinning safeguards from `archive/rexfold/plans/rexfold.md:18-22`).
4. Define SSH authentication and activity-state contracts before designing sidebar indicators.
5. Add a dependency and licensing inventory (addressing archived-code reuse from unlicensed `archive/rexfold/` per `archive/rexfold/PROVENANCE.md:7-21`, plus bundled dependency notices).
