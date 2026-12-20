# ReGroup: Motivation & Plan

**Date:** 2026-12-20
**Status:** Draft for technical & design review (Codex review pending)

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
   - *(a)* Run a thin internal attach command per surface (bundled helper or backend CLI such as `rex` attach) — simplest, zero custom renderer work, need to verify resize/activity/reconnection/auth/latency ergonomics;
   - *(b)* Embed custom I/O streams directly into `libghostty` (check whether public/stable APIs expose this without forking Ghostty deeply).
   - Also check whether keeping Ghostty's `libghostty` fork surface area small is sustainable across Ghostty upgrades.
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
