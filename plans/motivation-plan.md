# ReGroup: Motivation & Plan

**Date:** 2026-12-20
**Status:** Draft revised after Codex (`gpt-6.3-astra`) review on 2026-12-20; decisions pending owner sign-off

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

## 5. Open Design & Technical Questions (To Resolve Before Full Build)

1. **Restraint vs. density in the 4-level sidebar:**
   Orca's sidebar shows many cues at once (group, project, branch, `primary` pill, host badge, connection icon, agent status, timer, collapsed count). Which signals are strictly essential at rest vs. progressive on hover/selection so the UI stays calm and Rex-like?
2. **Project click behavior — Aggregated tab bar vs. strict Work Root drill-down:**
   - *Option A (Aggregated):* Selecting a **Project** shows tabs from all its machines/work roots in one tab bar (distinguished by subtle machine dots/labels); Work Root rows act as filters/anchors.
   - *Option B (Strict drill-down):* Each view shows only the selected **Work Root**'s tabs; cross-machine management happens via the sidebar and shortcuts.
3. **`GhosttyKit` I/O boundary for remote persistent sessions:**
   `GhosttyKit` defaults to launching a local command/PTY per surface. We must verify the cleanest integration:
   - *(a)* Run a thin internal PTY attach command per surface (note: `rex` CLI documents `block stream`, not an interactive `rex attach`; installed `herdr 0.9.5` exposes `terminal attach`) — simplest path to test lifecycle/activity separately from presentation, though SSH attachment, escape-key interception, and exclusive ownership must be validated;
   - *(b)* Embed custom I/O streams directly into `libghostty` (check whether public/stable APIs expose this without forking Ghostty deeply).
   - **Important caveat:** Ghostty's `include/ghostty.h` explicitly treats the full `libghostty` / `GhosttyKit` C API as an **internal** API and discourages external use; Ghostty's own `SurfaceView_AppKit.swift` carries substantial focus, keyboard, and IME glue. Plan for version pinning and maintenance rather than "out of the box" stability.
4. **First backend choice:**
   Should MVP target **Rex Server** first (leverages protocol findings in `archive/rexfold/internal/rex/`, closed-source server binary pinned to fast-moving preview APIs), **Herdr** first (if local/remote workflow is easier), or something else?
5. **Scope & licensing:**
   - Avoid premature multi-backend plugin systems in MVP.
   - Select an outbound license for new code (and note `archive/rexfold/PROVENANCE.md` left original RexFold Go files unlicensed).

## 6. Validation Plan (No Rush, De-Risk First)

Before committing to a full app build, run three small gates:

1. **Gate 0 — `GhosttyKit` embedding & I/O spike (1–2 days):**
   Confirm `GhosttyKit` builds cleanly in a standalone Swift/AppKit macOS app, renders two split panes with crisp fonts/colors, and cleanly attaches to **one** local + **one** remote persistent session (with resize, reconnect, and zero separate local relay daemon). Measure whether internal attach CLI vs. custom I/O has unacceptable latency or UX leaks (e.g., scrollback, clipboard, IME, close confirmation).
2. **Gate 1 — Static & interactive design prototype:**
   Resolve Question 1 & 2 (Option A vs. Option B) with concrete sidebar/tab mockups or a clickable SwiftUI shell. Verify visual restraint: compare side-by-side with Rex and Orca to ensure it actually feels calmer than Orca while preserving 4-level clarity.
3. **Gate 2 — Minimal usable MVP:**
   Single backend, local persistence of `Group -> Project -> Work Root` metadata (no relay server), create/close/rename/split tabs, activity indicators (working/waiting/done), graceful offline/reconnect state for one disconnected host while other hosts stay interactive.

### Explicit Non-Goals for MVP
- Cross-machine process migration or dragging panes between tabs/hosts.
- Windows, Linux, or iOS clients.
- Full plugin/extension marketplace or Lua compatibility layer.
- Bundling or redistributing closed-source Rex binaries.
- Rewriting a server-side terminal multiplexer daemon from scratch.

## 7. Codex (`gpt-6.3-astra`) Review Summary (2026-12-20)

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
