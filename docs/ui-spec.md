# ReGroup UI Specification — Calm 4-Level Workspace

**Status:** Gate 1 Design Proposal (pending owner sign-off)  
**Scope:** Native macOS client (`AppKit` + `SwiftUI` chrome, `GhosttyKit` terminal surfaces)  
**Related:** [plans/motivation-plan.md](../plans/motivation-plan.md) · [contracts.md](contracts.md) · [sidebar-mockup.html](sidebar-mockup.html)

---

## 1. Design Goal: Restraint Without Losing Hierarchy

ReGroup resolves one core tension:

- **Information architecture (from Orca):** `Group -> Project -> Work Root -> Tabs` — organize by *project*, never forcing users to hunt for the same repo across three host sections.
- **Visual craft (from Rex):** calm dark surfaces, hairline borders, muted typography, crisp GPU-rendered terminal text, and near-zero chrome noise when idle.

**Design rule (the "Restraint Budget"):**
> Every row at rest gets **at most 1 leading indent/chevron, 1 primary text label, and 1 quiet trailing signal** (either a 6px activity dot *or* a subtle tabular count — never stacked pills, timers, branch tags, and icons all at once).

---

## 2. Project Click Behavior: Option A vs. Option B

### Option Comparison

| Dimension | Option A: Aggregated Project Tab Bar + Work Root Filtering **(Recommended)** | Option B: Strict Work Root Drill-Down |
| --- | --- | --- |
| **Clicking a Project** | Shows tabs from **all** Work Roots belonging to that Project in one flat tab bar. | Selects last-used Work Root (or shows a Project summary screen); tabs stay scoped to one root. |
| **Clicking a Work Root** | Filters the Project's tab bar to that Work Root (subtle filter chip; `Esc` clears). | Switches the entire view to that Work Root's tabs. |
| **Cross-machine workflow** | Direct 1-click / `⌘1..9` tab switching across local & remote machines. | Requires navigating the sidebar tree every time you switch machines. |
| **"Where am I typing?" clarity** | Requires a persistent subtle host marker on each tab **and** in the pane header/status when ambiguous. | Unambiguous by construction (one root per screen). |
| **New tab (`⌘T`) behavior** | When unfiltered on a Project, opens a fast keyboard-first **Target Picker** (lists Work Roots + host alias + path). Never guesses silently. | Opens directly in the currently selected Work Root. |
| **Tab bar density** | Higher when a Project spans 3+ machines with many tabs; mitigated by Work Root filtering and compact host tokens. | Lower; always bounded to one Work Root. |
| **Offline isolation** | Offline tabs stay visible in place (muted + read-only marker) while sibling tabs stay fully live. | Offline state is contained to the root view; cross-machine status relies on sidebar dots. |
| **Core value vs. Rex / Orca** | **Delivers the primary reason ReGroup exists:** one project, one tab bar across machines. | Feels closer to Rex's single-host sessions with deeper folder nesting. |

### Recommendation: **Option A**

Adopt **Option A (Aggregated Project Tab Bar + Work Root Filtering + Explicit Target Picker)**, with two non-negotiable safety rails to eliminate its ambiguity downside:

1. **Persistent subtle host marker:** Every tab in an unfiltered Project view carries a quiet monospace host token (e.g., `mac`, `gpu-01`, `mini`) in `--text-quaternary` / `--text-tertiary` — never a saturated pill. When a Work Root filter is active, the filter chip names the root and tab host tokens drop to redundant/hidden or ultra-dim so the bar breathes.
2. **Explicit target picker on `⌘T`:** Pressing `⌘T` while viewing an unfiltered multi-root Project opens a compact anchored popover listing every Work Root for that Project (last-used pre-highlighted, arrow keys + `Enter` to confirm, `Esc` to cancel). ReGroup never silently spawns a shell on the wrong machine. When a single Work Root is filtered (or the Project has exactly one Work Root), `⌘T` creates directly in that root.

---

## 3. Signal Budget: At-Rest vs. Hover vs. Selected

Orca surfaces many cues simultaneously. ReGroup moves secondary metadata to progressive disclosure while keeping essential spatial/status signals calm and scannable.

| Cue | At Rest | On Hover (`120ms` delay) | On Selected / Active |
| --- | --- | --- | --- |
| **Group header** (`misc`, `ARA`, `Pae`) | Uppercase muted label; trailing quiet count only when collapsed & non-zero. | Shows `+` (new Project) icon button. | Not selectable; acts as disclosure toggle. |
| **Project row** (`ReGroup`) | Leading disclosure chevron (subtle, 45% opacity) + primary name + **1** trailing signal (highest-priority dot OR collapsed count). | Reveals `+` (new tab / picker) and `…` menu. | Subtle elevated background (`--bg-selected`), primary text weight `500`. |
| **Work Root row** (`mac · ReGroup`) | Indented short label (host alias or root alias) + quiet trailing activity dot (or hollow offline ring). | Shows git branch, abbreviated path (`~/repos/ReGroup`), and quick `+` button. | Highlighted row; activates Work Root filter chip above tab bar. |
| **Git branch** | **Hidden** (reduces visual jitter across wide sidebars). | Inline tooltip / row secondary line (`main`, `feat/ui`). | Shown in subtle pane/filter context when root is filtered. |
| **`primary` pill** | **Removed.** Use predictable user order (drag to reorder; default local first). | N/A | N/A |
| **Connection icon** | **Hidden when online.** Hollow dashed ring only when `reconnecting` / `offline` / `authFailed`. | Text tooltip (`Connected via SSH · 18ms` or `Offline — last seen 4m ago`). | Persistent quiet read-only banner inside affected terminal area only. |
| **Agent activity dot** | 6px low-chroma dot (only for `working`, `waiting`, `blocked`, `completed`; `stale` is 5px dim; `unknown` hidden). | Tooltip shows state + source (`Waiting · agent hook`). | Mirrored calmly in the active tab; no flashing chrome. |
| **Elapsed timer** | **Hidden.** | Shown in row/tab tooltip (`working · 3m 12s`). | Optional inside pane header when focused and running > 1 min. |
| **Collapsed count** | Tabular muted integer (`3`) on collapsed Group/Project rows; hidden if `0`. | Tooltip breaks down active states (`1 waiting, 2 working`). | N/A |
| **Tab host marker** | Quiet 1-word alias (`mac`, `gpu-01`) inline before or after tab title at `--text-tertiary`. | Full root path + host in tooltip. | Slightly brighter (`--text-secondary`) on active tab. |
| **Row/Tab close button** | **Hidden** at rest. | Revealed quietly at trailing edge of hovered tab/pane. | Visible on hover or via `⌘W` (pinned confirmation). |

---

## 4. Interaction Rules

### 4.1 Hierarchy & Selection
- **Group:** Expand/collapse only. Reordering groups persists locally.
- **Project:** Clicking selects the Project, clears any Work Root filter, and opens its aggregated tab bar (Option A). Clicking the chevron toggles expansion without changing selection.
- **Work Root:** Clicking selects the parent Project *and* filters the tab bar to that Work Root. Clicking an already-filtered Work Root (or pressing `Esc` in the sidebar, or clicking the chip's `×`) clears the filter back to the full Project view.
- **Tabs:** Tab order is owned **per Project** locally (`Project.tabOrder`). Dragging tabs reorders them inside the Project without mutating backend tab order. `⌘1..⌘9` addresses visible tabs in the current view (filtered or unfiltered).
- **Split panes:** Splits live inside a single Tab on a single Work Root. Dragging a divider resizes live via the backend without restarting the PTY. Cross-host pane dragging inside one tab is a non-goal.

### 4.2 Activity Dot Rollup & Precedence
When a Project or Group is collapsed, it displays **only one** dot representing the highest-priority descendant state:

```
blocked  >  waiting  >  working  >  completed (unseen)  >  stale  >  unknown
```

- Connectivity (`offline` / `reconnecting` / `authFailed`) is **orthogonal** to activity (see [contracts.md](contracts.md#6-activity--connectivity-contracts)): a Work Root that is offline renders a hollow dashed ring regardless of its last-known activity, and last-known activity is shown only in tooltip/inspector as `Last known: waiting (before disconnect)`.
- Viewing/focusing a `completed` tab transitions its unseen acknowledgement to seen (dot fades out at rest) without erasing the underlying shell/agent record.

### 4.3 Collapsed Counts
- Collapsed Group: displays count of **contained Projects** only when `> 0` and no urgent dot takes precedence, OR `dot + count` (`• 3`) with generous `6px` gap.
- Collapsed Project: displays count of **open Tabs** across all Work Roots when `> 0`.
- Expanded rows hide numeric counts at rest to eliminate duplicate information.

### 4.4 Empty States
| Situation | Behavior |
| --- | --- |
| **Empty Group** | Single muted italic line inside expanded group: `No projects` + subtle `+` on group hover. |
| **Project with 0 Work Roots** | Centered calm terminal placeholder: `No work roots configured` with one quiet button (`Add Work Root…`). |
| **Work Root with 0 Tabs** | Centered placeholder: `No open tabs on <host>` with primary quiet action (`New Terminal`). |
| **Filtered view with 0 Tabs** | Placeholder names active filter: `No open tabs in <root>` with actions (`New Terminal here` / `Show all project tabs`). |

### 4.5 Offline, Reconnecting & Auth-Failed States
- **Independent fault isolation:** One offline Work Root never blocks or dims sibling Work Roots in the same Project.
- **Visual treatment:**
  - Sidebar Work Root row: text dims to `--text-tertiary`, trailing indicator becomes three dots (connecting), a hollow dashed ring `#585e6a` (offline), or an amber `!` (sign-in failed).
  - Hosts with Work Roots in the current view but no tabs to show: one status item per host after the last tab (`gpu-01 connecting…`, `gpu-01 offline, retrying`, `gpu-01 sign-in failed`). Items are not tabs: no selection, dragging, cycling, or `tabOrder`. "Retrying" appears only when a retry is really scheduled.
  - A connection attempt shows nothing new for its first 0.8 s, so fast connections and quick retries do not flicker.
  - Pane area without a tab: names the host, the next step, and a short failure reason. `New Terminal` is offered only if an online host could accept it.
  - Tabs belonging to that root: remain in place in their Project tab bar (preserving order and scroll context) with muted title (`opacity: 0.55`), the state symbol, and the state after the host alias (`gpu-01 · offline`).
  - Viewing an offline tab shows a slim, non-modal `28px` status strip above the pane: `gpu-01 is offline · Retrying automatically · Read-only` with a quiet `Retry Now` button (same as `⌘R`; hidden while connecting).
  - Terminal input is blocked locally; no keystrokes are queued for blind replay (see [contracts.md](contracts.md#4-offline-write-restrictions)).
- **Reconciliation:** Tabs are never deleted on disconnect. They are removed only after reconnect fetches an authoritative backend snapshot confirming the tab no longer exists.

### 4.6 Unsaved Changes
While ReGroup cannot save to `workspace.json`, a strip between the tab bar and the terminals says why and what to do, until a save or reload succeeds. It has its own row (terminals shrink, nothing is covered), wraps instead of widening the window, and never takes focus.
- File edited by another program: `Reload` (same as `⌘R`) loads it and drops the unsaved changes.
- Edit cannot be loaded: the strip names the problem and the session keeps running; `Show in Finder` and `Reload`.
- Any other failure, such as a full disk: `Try Again`.

### 4.7 Close-Target Confirmation Pinning
Closing a tab or pane terminates remote or local processes and must never hit the wrong target:

1. Before opening the confirmation popover/sheet, capture an immutable `PinnedCloseTarget` (`backendID`, `sessionID`, `tabID`, `paneID`, `displayTitle`, `hostAlias`, `workRootLabel`).
2. The sheet displays the pinned identity explicitly (e.g., `Close pane in gpu-01 · /srv/regroup · "pytest -k auth"?`) and states whether closing terminates the process (`Terminate process`) vs. merely detaching a window (`Detach`).
3. If focus changes, tabs reorder, or another host disconnects while the sheet is open, confirming **still targets only the pinned IDs**.
4. If the pinned target disappears, disconnects, or mismatches before confirmation completes, abort cleanly with a non-destructive toast (`Target changed or offline — nothing closed`).
5. Cancel, sheet dismissal, timeout, or transport error never dispatches a close call and never auto-retries.

### 4.8 Focus & Keyboard Ergonomics
- `⌘⇧[` / `⌘⇧]`: cycle tabs inside current view.
- `⌘⌥↑` / `⌘⌥↓`: move across Projects/Work Roots in sidebar.
- `⌘T`: new tab (opens Target Picker when on unfiltered multi-root Project; spawns directly when filtered or single-root).
- `⌘D` / `⌘⇧D`: split pane right / down within the active Tab's Work Root.
- `⌘W`: pinned close confirmation for active pane (or tab when single pane).
- `⌘K`: quick switcher (Projects, Work Roots, Tabs across all Groups).
- `Esc` (outside terminal PTY): clear Work Root filter or dismiss popovers. Inside a focused terminal surface, `Esc` always passes straight to the PTY.

---

## 5. Calm Dark-Mode Design Tokens

Values target macOS sRGB / Display P3 dark mode with low contrast chrome so the GPU-rendered terminal text stays the visual hero.

### 5.1 Surfaces
```css
--bg-canvas:        #0f1013;  /* deepest backdrop / inactive pane */
--bg-pane-active:   #121317;  /* focused GhosttyKit terminal surface */
--bg-sidebar:       #141519;  /* left 4-level navigation rail */
--bg-tabbar:        #141519;  /* matches sidebar for seamless L-frame */
--bg-elevated:      #1b1d23;  /* popovers, target picker, close sheet */
--bg-hover:         rgba(255, 255, 255, 0.042);
--bg-selected:      rgba(255, 255, 255, 0.072);
--bg-chip:          rgba(255, 255, 255, 0.06);
--bg-banner-muted:  rgba(255, 255, 255, 0.035);
```

### 5.2 Hairline Borders & Dividers
```css
--border-hairline:  rgba(255, 255, 255, 0.065); /* sidebar edge, tab bar bottom, pane splits */
--border-strong:    rgba(255, 255, 255, 0.12);  /* popovers, sheets, active button outline */
--border-focus:     rgba(122, 162, 216, 0.48);  /* keyboard focus ring (subtle steel-blue) */
```

### 5.3 Text Hierarchy
```css
--text-primary:     #e4e7ec;  /* active tab, selected row, sheet titles */
--text-secondary:   #a0a6b2;  /* resting project names, inactive tab titles */
--text-tertiary:    #6f7684;  /* resting work roots, quiet host markers, counts */
--text-quaternary:  #4f5561;  /* group section headers, chevrons, disabled/offline */
```

### 5.4 Activity & Connectivity Indicators (Low-Chroma)
```css
--state-working:    #7aa2d8;  /* steel-blue dot, gentle 2.2s opacity pulse (reduced-motion safe) */
--state-waiting:    #c9a462;  /* warm muted amber, solid 6px dot */
--state-blocked:    #c97b7b;  /* muted rose/terracotta, solid 6px dot */
--state-completed:  #75a98f;  /* muted sage, 6px hollow ring or quiet dot until seen */
--state-stale:      #636976;  /* muted slate, 5px dot */
--state-unknown:    #4b515c;  /* hidden at rest; hairline ring when inspecting */
--state-offline:    #585e6a;  /* dashed hollow ring (connectivity overlay) */
```

### 5.5 Typography Scale
| Role | Family | Size / Line-Height | Weight | Tracking |
| --- | --- | --- | --- | --- |
| **Group header** | SF Pro Text | `10.5px` / `16px` | `600` | `+0.07em` (uppercase) |
| **Project row** | SF Pro Text | `13px` / `18px` | `450` (active `550`) | `-0.01em` |
| **Work Root row** | SF Pro Text | `12px` / `17px` | `400` (active `500`) | `0` |
| **Tab title** | SF Pro Text | `12px` / `16px` | `450` (active `550`) | `-0.005em` |
| **Host marker / path** | SF Mono | `10.5px` / `14px` | `400` | `0` |
| **Counts / durations** | SF Pro Text (`tabular-nums`) | `11px` / `14px` | `450` | `0` |
| **Terminal body** | SF Mono | `12.5px` / `1.55` | `400` | `0` |

### 5.6 Spacing & Layout Metrics
| Metric | Value | Notes |
| --- | --- | --- |
| **Sidebar width** | `248px` default (`208px`–`360px`) | Resizable with hairline handle |
| **Titlebar / Tab bar height** | `36px` | Integrates cleanly with macOS traffic lights |
| **Group header height** | `24px` (+`14px` top spacing) | First group has `8px` top padding |
| **Project row height** | `28px` | Left pad `12px`, right pad `12px`, radius `6px` |
| **Work Root row height** | `24px` | Indented `26px`, radius `5px` |
| **Tab pill height** | `26px` | Max width `220px`, min width `96px`, radius `6px` |
| **Split divider** | `1px` hairline (`7px` invisible hit target) | Cursor switches cleanly to `col-resize` / `row-resize` |
| **Pane header (optional)** | `22px` | Shown subtly only when tab has `>1` pane or on hover |
| **Activity dot size** | `6px` (`5px` for `stale`) | Aligned on a fixed trailing column (`14px` wide) |
| **Motion** | `120ms ease-out` hover/reveal; `160ms` popover | Respects `NSWorkspace.accessibilityDisplayShouldReduceMotion` |

---

## 6. Interactive Prototype

Open [sidebar-mockup.html](sidebar-mockup.html) in any browser to inspect:
- Side-by-side 4-level sidebar + split terminal workspace
- Live toggle between **Option A (Aggregated)** and **Option B (Strict Drill-Down)**
- Live activity simulator: `working`, `waiting`, `blocked`, `completed`, `stale`, `unknown`, `offline`
- **At Rest** vs. **Hover / Inspect** disclosure toggle
- Interactive **New Tab Target Picker (`⌘T`)** and **Pinned Close-Target Confirmation** modal (including a button to simulate background tab reorder/focus change while open)
