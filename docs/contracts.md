# ReGroup Domain & State Contracts

**Status:** Gate 1 Contract Draft (backend-agnostic)  
**Scope:** Data model, lifecycle semantics, safety invariants, SSH trust, activity & connectivity enums  
**Related:** [plans/motivation-plan.md](../plans/motivation-plan.md) · [ui-spec.md](ui-spec.md) · [licensing-inventory.md](licensing-inventory.md)

---

## 1. Guiding Principle: Decouple Local Organization from Backend Identity

ReGroup stores **only** organizational metadata locally (groups, project memberships, work root bindings, custom aliases, per-project tab order, pane UI preferences). It **never** stores:
- Terminal scrollback, screen contents, or keystroke logs
- Plaintext passwords, private keys, or backend session tokens in workspace config files
- A shadow proxy relay mirroring backend state as a separate daemon

All backend sessions stay authoritative inside their owning backend (`Herdr`, `Rex Server`, or future adapter).

---

## 2. Stable Domain Model & IDs

Display names, paths, host labels, and tab indices are **mutable presentation fields**. They must never serve as identity keys.

```swift
// Local organization IDs (generated once by ReGroup, never recycled)
struct GroupID: RawRepresentable, Hashable, Codable { let rawValue: String }      // e.g. "grp_01J..."
struct ProjectID: RawRepresentable, Hashable, Codable { let rawValue: String }    // e.g. "prj_01J..."
struct WorkRootID: RawRepresentable, Hashable, Codable { let rawValue: String }   // e.g. "wr_01J..."
struct EndpointID: RawRepresentable, Hashable, Codable { let rawValue: String }   // e.g. "ep_01J..."

// Backend-scoped opaque IDs (always paired with EndpointID / BackendKind)
struct RemoteRef: Hashable, Codable {
    let endpointID: EndpointID
    let backendKind: BackendKind      // .herdr | .rex (future extensible)
    let sessionID: String             // backend-native immutable session/workspace ID
    let tabID: String?                // backend-native tab/window ID (if distinct)
    let paneID: String?               // backend-native pane/block ID
}

enum BackendKind: String, Codable {
    case herdr
    case rex
}

struct Group: Identifiable, Codable {
    let id: GroupID
    var name: String
    var order: Int
    var isCollapsed: Bool
}

struct Project: Identifiable, Codable {
    let id: ProjectID
    var groupID: GroupID
    var name: String
    var isCollapsed: Bool
    var tabOrder: [RemoteRef]         // project-local visual tab order (does NOT mutate backend)
    var lastSelectedWorkRootID: WorkRootID?
}

struct WorkRoot: Identifiable, Codable {
    let id: WorkRootID
    let projectID: ProjectID
    var alias: String                 // short label shown in sidebar / Option A tab marker (e.g. "gpu-01")
    var endpointID: EndpointID
    var remoteSessionID: String       // bound by ID; renaming remote session never breaks lookup
    var workingDirectory: String      // display / spawn default hint; NOT identity
}

struct TabRecord: Identifiable {
    let ref: RemoteRef                // unique (endpointID, sessionID, tabID)
    let workRootID: WorkRootID
    var title: String                 // custom name or auto-generated title
    var isCustomTitle: Bool
    var panes: [PaneRecord]
    var layout: PaneLayoutNode        // binary split tree referencing pane refs
    var isReadOnlyOffline: Bool       // true iff WorkRoot endpoint is currently non-online
}

struct PaneRecord: Identifiable {
    let ref: RemoteRef                // unique (endpointID, sessionID, tabID, paneID)
    var title: String
    var foregroundProcess: String?
    var cwd: String?
    var activity: ActivitySnapshot
    var ownership: OwnershipState
}
```

### Identity & Persistence Rules
1. **Local metadata IDs are immutable:** Renaming a `Group`, `Project`, or `WorkRoot`, moving a `Project` between groups, or reordering tabs never regenerates any ID.
2. **Backend references are always scoped:** A `RemoteRef` always includes `endpointID` — two machines returning tab ID `"1"` or block ID `"blk_0"` never collide.
3. **Project-local tab order:** Reordering tabs mutates only `Project.tabOrder`. Newly discovered backend tabs append to the end of `Project.tabOrder`. Multiple projects referencing the same `remoteSessionID` keep independent tab orders while sharing authoritative lifecycle events (rename, split, close).
4. **Atomic persistence:** Workspace metadata writes to a sibling temporary file in the same directory and commits via atomic rename (`replaceItemAt` / POSIX `rename`), preserving previous valid state on crash or disk-full error.

---

## 3. Detach vs. Terminate Semantics

Users must never confuse closing the macOS UI with killing a long-running agent or shell.

| User Action | Transport / Attach Effect | Remote Process (PTY) | Confirmation Required? | Reconnect / Reopen Behavior |
| --- | --- | --- | --- | --- |
| **Quit ReGroup (`⌘Q`)** | Closes client sockets / detaches PTY attachers. | **Continues running** inside backend. | No (optional warning only if an attach is mid-flight during a destructive op). | Reattaches to existing sessions & running TUIs without restart. |
| **Close Window** | Detaches views in that window. | **Continues running**. | No. | Reopening window reattaches. |
| **Disconnect Host / Endpoint** | Tears down endpoint transport cleanly. | **Continues running** on host. | No. | Manual or backoff reconnect re-reads backend snapshot. |
| **Switch Tab / Filter Root** | Detaches viewport focus or keeps lightweight stream paused. | **Continues running**. | No. | Restores live screen & scrollback immediately. |
| **Close Pane (`⌘W` on split)** | Dispatches pinned terminate command to backend. | **Terminates process** in that pane. | **Yes — pinned confirmation.** | Pane removed only after backend confirms removal. |
| **Close Tab (single or multi-pane)** | Dispatches pinned terminate command for tab/panes. | **Terminates process(es)** in that tab. | **Yes — pinned confirmation.** | Tab removed across all Projects referencing that session once backend confirms. |
| **Remove Work Root from Project** | Removes local ReGroup binding only. | **Continues running** on backend. | Light confirm naming "Unlink only — processes keep running." | Can re-bind by selecting the backend session again. |
| **Force Kill / Backend Stop** | Explicit separate action (not bound to `⌘W`). | **Kills process / server.** | **Yes — explicit typed/named confirm.** | Not auto-restarted. |

**Invariant:** Detaching never sends `SIGHUP`/`SIGTERM` to the backend-managed PTY or terminates the backend server.

---

## 4. Close-Target ID Pinning

Retains the safety guarantee from [archive/rexfold/plans/rexfold.md](../archive/rexfold/plans/rexfold.md):

```swift
struct PinnedCloseTarget: Equatable {
    let ref: RemoteRef            // immutable (endpointID, backendKind, sessionID, tabID, paneID)
    let workRootID: WorkRootID
    let capturedHostAlias: String
    let capturedWorkRootAlias: String
    let capturedTitle: String
    let capturedAt: Date
    let scope: CloseScope         // .pane | .tab
}
```

### Mandatory Sequence
1. **Capture before prompt:** Resolve `PinnedCloseTarget` *before* presenting the confirmation dialog. Snapshot all IDs and human-readable labels.
2. **Display pinned identity:** The confirmation sheet renders `capturedHostAlias`, `capturedWorkRootAlias`, `capturedTitle`, and `scope` (never live-binding to "currently focused tab").
3. **Invariant across UI drift:** Focus changes, sidebar selection changes, tab drags, or new tabs arriving while the dialog is open **cannot** alter the target being closed.
4. **Pre-dispatch re-verification:** On confirm, verify:
   - `endpoint.connectivity == .online`
   - The exact `ref` still exists in the latest authoritative snapshot
   - The client holds valid ownership (or backend allows owner-confirmed close)
5. **Single-shot, zero auto-retry:** Dispatch the close RPC once for `pinned.ref`. If the user cancels, the dialog times out, the endpoint disconnects, or the backend returns an ambiguous/timeout error, **do not close and do not retry automatically**. Refresh state and show an explicit outcome message.

---

## 5. Ownership Conflict Rules

Multiple clients (e.g., two Macs, a CLI attach, or Rex.app / Herdr TUI) may observe the same backend session simultaneously.

```swift
enum OwnershipState: Equatable {
    case ownedBySelf(leaseID: String?)
    case sharedAttach                       // backend supports safe multi-client view
    case ownedByOther(clientHint: String?)  // exclusive lock held elsewhere
    case unowned
    case unknown
}
```

### Rules
1. **Never steal silently:** If a pane/session reports `ownedByOther`, ReGroup must **not** force-takeover or drop the other client on tab selection.
2. **Graceful fallback:** Show the pane in **read-only observer mode** (if the backend permits read-only stream/capture) or show an inline calm state bar:
   - `Owned by another client (cli / host-b)` with two explicit actions: **Retry Check** and **Take Over Ownership** (explicit user confirmation only).
3. **Explicit takeover confirmation:** Taking over ownership states clearly that the other client's input/control channel will be detached (not killing the PTY).
4. **Session creation ownership:** Newly created tabs/panes owned by this client must release ownership cleanly on detach (`Quit` / `Close Window`), never leaving orphaned exclusive locks when possible.

---

## 6. Offline Write Restrictions

Each `EndpointID` owns an independent connectivity state machine. Failure of one host never degrades sibling hosts.

```
  ┌──────────┐    transport drop     ┌──────────────┐
  │  online  ├──────────────────────►│ reconnecting │
  └────▲─────┘                       └───┬──────┬───┘
       │  reconcile ok                   │      │ backoff exhausted / manual pause
       │                         auth    │      ▼
       │                         error   │  ┌─────────┐
  ┌────┴────────┐                        └─►│ offline │
  │ reconciling │◄──── retry / probe ───────┤ authFailed
  └─────────────┘                           └─────────┘
```

### Mandatory Offline Restrictions
When `endpoint.connectivity != .online`:
1. **Retain cached layout:** Keep existing tabs/panes visible in their Project tab bar with muted styling and a non-modal read-only strip.
2. **Hard-block all mutating operations** for that endpoint locally (both UI and adapter layer):
   - PTY input / paste / bracketed paste
   - Terminal resize dispatches
   - Create tab, split pane, close tab/pane, rename remote tab
   - Ownership takeover
3. **No blind input queue:** Keystrokes typed while offline are **dropped immediately** (never buffered and silently replayed on reconnect — replaying stale input into an agent or shell causes destructive surprises).
4. **Allow local-only organization:** Users may still collapse/expand groups, reorder tabs in `Project.tabOrder`, rename local `Group`/`Project`/`WorkRoot` aliases, and interact fully with any sibling online endpoint.
5. **Authoritative reconciliation on reconnect:** Before re-enabling writes, fetch a full snapshot of the bound `remoteSessionID`. Preserve local `tabOrder` for tabs that still exist; append newly discovered tabs at the end; **remove a tab only after the authoritative snapshot confirms it no longer exists**.

---

## 7. SSH Authentication & Trust Model

Remote backends (both `herdr --remote` and SSH-tunneled `Rex Server`) rely on SSH as the authentication and confidentiality boundary, because local Unix-socket backends and Rex preview network endpoints do not provide independent per-caller authentication.

### Trust & Auth Requirements
1. **Strict host-key verification:** Use OpenSSH's `known_hosts` verification (`StrictHostKeyChecking=yes` / `accept-new` only with explicit first-connect user confirmation displaying the fingerprint). **Never** pass `StrictHostKeyChecking=no` or `UserKnownHostsFile=/dev/null`. Host key mismatches hard-fail into `authFailed` with a clear security warning.
2. **Zero stored passwords:** Authenticate via the user's SSH config (`~/.ssh/config`), SSH agent (`SSH_AUTH_SOCK`), macOS Keychain-backed keys, or interactive system prompt/askpass. ReGroup stores only the SSH alias/host target string, port, and username — never plaintext passwords, passphrases, or private keys.
3. **No unauthenticated listeners:** ReGroup runs **no** local relay HTTP/WebSocket daemon. If a local socket connection is used directly, require a Unix domain socket accessible only to the same UID (0600/0700 directory permissions).
4. **Explicit target separation:** Do not honor `Host`-spoofed or browser-originated URLs; parse endpoint strings strictly (reject embedded credentials, query strings, fragments, and unexpected path redirects — matching the strict parsing discipline from `archive/rexfold/internal/rex/endpoint.go`).
5. **Per-host credential scope:** One host's `authFailed` state (expired cert, locked key, changed host key) pauses retries for that host only and prompts explicitly; it must not spam password dialogs in a tight retry loop.
6. **Remote binary policy:** Do not silently auto-download/execute arbitrary unsigned remote binaries without user awareness and checksum/source notice.

---

## 8. Activity & Connectivity Contracts

Activity and connectivity are **separate enums**. Never overload `unknown` or `stale` to mean "disconnected", and never infer `completed` merely because a connection dropped or stdout stopped.

### 8.1 Connectivity Enum
```swift
enum ConnectivityState: String, Codable {
    case online        // control & stream transport healthy
    case reconnecting  // transient drop; bounded exponential backoff active
    case offline       // unreachable or user-disconnected; writes hard-blocked
    case authFailed    // SSH host key mismatch, rejected key, or auth error; retries paused
}
```

### 8.2 Activity Enum
```swift
enum ActivityState: String, Codable {
    case working    // actively executing tool/model/command work
    case waiting    // explicitly waiting on user input, approval, or prompt
    case blocked    // error, permission failure, test/hook block, or stuck state requiring intervention
    case completed  // explicit finished turn/task (tracks unseen flag separately)
    case stale      // previously active/waiting, exceeded freshness TTL with no heartbeat/update
    case unknown    // no reliable signal available (plain shell or unsupported backend report)
}

enum ActivitySource: String, Codable {
    case selfReported    // explicit agent hook / OSC / backend self-report (highest confidence)
    case backendDerived  // multiplexer prompt/process heuristics (medium confidence)
    case heuristic       // local exit-code / idle detection fallback (low confidence)
    case manual          // user override (e.g. "mark seen" / clear)
}

struct ActivitySnapshot: Equatable, Codable {
    var state: ActivityState
    var source: ActivitySource
    var isUnseen: Bool           // meaningful for .completed / .blocked / .waiting notifications
    var updatedAt: Date
    var lastHeartbeatAt: Date?
    var summary: String?         // short tooltip text only (e.g. "awaiting approval")
}
```

### 8.3 Allowed State Transitions
| From | Trigger | To | Notes |
| --- | --- | --- | --- |
| `unknown` | Agent starts / hook reports active | `working` | Clears `isUnseen`. |
| `unknown` | Shell exits non-zero (when opted in) | `blocked` | `source: .heuristic`. |
| `working` | Hook / detector reports user prompt | `waiting` | Sets `isUnseen = true` if unfocused. |
| `working` | Error / approval denial / fatal hook | `blocked` | Sets `isUnseen = true`. |
| `working` | Explicit turn/task completion signal | `completed` | Sets `isUnseen = true` if unfocused. |
| `working` / `waiting` | Silence > TTL (default `10 min` without heartbeat) while `online` | `stale` | **Never** transitions to `completed` on timeout alone. |
| `waiting` / `blocked` | User sends input or approves action | `working` | Clears `isUnseen`. |
| `completed` | User focuses pane/tab | `completed` (`isUnseen = false`) | Dot fades quietly; record stays truthful. |
| `completed` / `stale` | New command/turn starts | `working` | Refreshes `updatedAt`. |
| `stale` | Fresh heartbeat/event arrives | Reported state | Immediately supersedes staleness. |
| *Any state* | Endpoint enters `offline` / `authFailed` | **Unchanged** (frozen) | UI overlays connectivity ring and labels tooltip `Last known: <state>`. |

### 8.4 Rollup Precedence (Pane -> Tab -> Work Root -> Project -> Group)
```
blocked  >  waiting  >  working  >  completed (isUnseen == true)  >  stale  >  unknown
```
- `completed` with `isUnseen == false` rolls up as `unknown` (quiet/hidden) so finished old tabs never clutter collapsed project rows.

### 8.5 Verified Gate 0 Backend Mapping
| Contract Concept | Herdr `0.9.5` (Backend #1, Conditional-Go — [report](../spikes/herdr-attach/REPORT.md)) | Rex Server `1.0.1` (Future #2, No-Go for #1 — [report](../spikes/rex-snapshot/REPORT.md)) |
| --- | --- | --- |
| **Session / Tab / Pane IDs** | `workspace_id`, `tab_id`, `pane_id`, non-reused `terminal_id` (pin `terminal_id` for streams; handle `pane_moved`). | `session_id` + `block_id` (API rev 31; up from rev 19 in `archive/rexfold/`). |
| **Interactive Attach** | Prefer `terminal session control` / `observe` NDJSON (avoids PTY `ctrl+b q` conflict and `SIGHUP` lock leak). | `rex block stream` unimplemented; no `rex attach`; `/api/data` ignores raw input (writes via `/api/control` RPC); `GHOSTSNP` matches `libghostty-vt` v1 format (not importable into full `GhosttyKit`). |
| **Ownership** | Exclusive controller + concurrent passive `observe`; `control` exits `0` on conflict so client must inspect `terminal.closed.reason`. | `session.attach` + `session.own_block` (`mode: "request"` queues resize in `desired[]`; `"take"` applies it). |
| **Activity Signals** | Writable `idle|working|blocked|unknown`, synthesized `done` + `completion_seq`, live `events.subscribe`, no `stale`/`offline` enum (`working` does not auto-clear on child exit). | Colon-separated OSC 7501 (`program_status`) only; no heuristic detection or server-side seen/unread state. |
| **Remote SSH** | `--machine` is non-interactive, `--remote` attaches full TUI; ReGroup runs direct OpenSSH + `terminal session control` per pane. | CLI `ssh://` now exists (`rex -S ssh://HOST`), reusing user SSH config; wire client still needs an `ssh -L` tunnel. |
