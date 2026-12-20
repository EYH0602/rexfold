# Gate 0 Experiment B: Herdr `0.9.5` Local Attach, TUI Restoration & Activity Contract

**Date:** 2026-12-20
**Binary tested:** `/Users/yfhe/.local/bin/herdr` (`herdr 0.9.5`, channel `stable`, protocol `22`, endpoint protocol generation `1`)
**Harness:** [probe.py](file:///Users/yfhe/repos/ReGroup/spikes/herdr-attach/probe.py)
**Verdict:** **Conditional-Go** as ReGroup's first backend (strongest candidate vs. Rex Server for local persistence, live events, and zero-relay stream attach — **prefer `herdr terminal session control` NDJSON over wrapping `herdr terminal attach` in a PTY**, and complete remote SSH validation before committing to full build).

---

## 1. Isolation & Safety

All runtime experiments ran against **strictly disposable, isolated headless Herdr servers** spawned inside `/tmp/hs-*` using `env -i` with isolated:
- `HOME`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, `XDG_RUNTIME_DIR`
- `HERDR_HOME`, `HERDR_CONFIG_PATH`, `HERDR_LOG`
- `--session rs1` (unique test session name)

No live user Herdr sessions, configs, logs, or sockets were inspected, attached to, modified, or stopped.

> **Key macOS isolation detail:** `herdr server` binds its socket under `$XDG_CONFIG_HOME/herdr/sessions/<session>/herdr.sock` (not `HERDR_SOCKET_PATH`). Because macOS enforces a 104-byte Unix domain socket `sun_path` limit, deep temp paths (like `$TMPDIR/herdr-spike-iso-...`) silently fail to create the socket. Short paths (`/tmp/hs-XXXXXX` + `--session rs1`) work reliably.

---

## 2. Mapped CLI & API Surface

### Top-level & terminal stream subcommands
- `herdr server` — headless persistent server (`stop`, `reload-config`, `agent-manifests`, `update-agent-manifests`, `reload-agent-manifests`)
- `herdr api schema --output <PATH>` — exports a **266 KB JSON Schema** (protocol `22`, schema version `1`) covering **102 JSON RPC methods** over `herdr.sock`
- `herdr api snapshot` — live session snapshot (`workspaces`, `tabs`, `panes`, `layouts`, `agents`, focus IDs)
- `herdr terminal attach <TERMINAL_ID> [--takeover]` — interactive PTY attach (virtualized full-viewport renderer)
- `herdr agent attach <TARGET> [--takeover]` — resolves agent target to `terminal_id`, then attaches
- `herdr terminal session control <TARGET> [--takeover] [--cols N] [--rows N]` — **NDJSON bidirectional stream** (no PTY required)
- `herdr terminal session observe <TARGET> [--cols N] [--rows N]` — **NDJSON read-only passive stream**
- `herdr machine <list|status|reconnect|add|rename|remove|enable|disable>` — saved SSH machine profiles
- `herdr --machine <label-or-id> <cmd>` — forwards API commands (non-interactive only) to a saved SSH machine
- `herdr --remote <ssh-target> [--session <name>] [--remote-keybindings local|server] [--handoff]` — attaches the full Herdr TUI over SSH

### Server capabilities reported by `herdr status --json`
```json
{
  "live_handoff": true,
  "detached_server_daemon": false,
  "endpoint_protocol_generation": 1,
  "surface_interest": true,
  "health_check": true,
  "ssh_agent_registration": true
}
```

### Public IDs & non-reuse
Verified with `workspace create` → `pane split` → `pane close` → `pane split`:
- `workspace_id`: `w1`
- `tab_id`: `w1:t1`
- `pane_id`: `w1:p1` (`w1:p2` closed → next split got `w1:p3`, **`pane_id_reused: false`**)
- `terminal_id`: `term_66317228cf6c71` (`term_...2` closed → next split got `term_...3`, **`terminal_id_reused: false`**)
- Per `herdr --skill`, moving a pane across workspaces assigns a **new** workspace-qualified `pane_id` (while `terminal_id` identifies the underlying terminal stream). ReGroup should pin **`terminal_id`** for terminal stream ownership and handle `pane_moved` events when mapping layout IDs.

---

## 3. Direct `herdr terminal attach` Findings

### Target & CLI quirks
- **Requires `<TERMINAL_ID>`, not `<PANE_ID>`:**
  - `herdr terminal attach w1:p1` → exit `1`, `"herdr: server shut down: terminal attach failed: terminal w1:p1 not found"`
  - `herdr terminal attach term_deadbeef0000` → exit `1`, `"herdr: server shut down: terminal attach failed: terminal term_deadbeef0000 not found"`
- **Flag-ordering bug vs `--help`:**
  - `--help` documents `Usage: herdr terminal attach [OPTIONS] <TERMINAL_ID>`.
  - Actual behavior: `herdr terminal attach --takeover <terminal_id>` fails with **exit `2`**: `unknown option: <terminal_id>`.
  - Must pass positional first: `herdr terminal attach <terminal_id> --takeover`.

### Rendering & scrollback implications
- On attach, `herdr terminal attach` emits **2,416 bytes** on an 80×24 pane, enters the outer terminal's **alternate screen (`\x1b[?1049h`)**, disables mouse reporting modes, probes `\x1b[?1016$p\x1b[c`, and renders synchronized frames (`\x1b[?2026h ... \x1b[?2026l`).
- On clean detach (`ctrl+b q`), it emits `\x1b[?1049l` to restore the outer terminal screen.
- **Scrollback implication for `GhosttyKit`:** Because `terminal attach` paints a virtualized viewport inside the outer alternate screen, **native `GhosttyKit` scrollback does NOT hold pane history**.
  - Verified: after printing `SCROLL_LINE_001`..`SCROLL_LINE_200`, entering alt-screen, attaching, exiting the TUI cleanly (`q`), and returning to the shell:
    - Outer attach PTY stream contained `SCROLL_LINE_001`: **`false`**
    - `herdr pane read <pane_id> --source recent-unwrapped --lines 250` while in alt-screen contained `SCROLL_LINE_001`/`200`: **`false`** (alt-screen hides primary history from `pane read`)
    - `herdr pane read <pane_id> --source recent-unwrapped --lines 250` after exiting alt-screen contained `SCROLL_LINE_001`, `SCROLL_LINE_200`, and `TUI_EXITED_CLEANLY`: **`true`**
- **Consequence:** Regardless of transport (`terminal attach` or `terminal session control`), ReGroup must route scrollback gestures/search through Herdr (`terminal.scroll` / `pane.scroll` / `pane.read`) or accept Herdr-managed viewport scrolling rather than relying on Ghostty's own scrollback ring.

### Escape / detach keys & exit codes
| Trigger | Detaches? | Exit code | Restores `\x1b[?1049l`? | Leaves pane alive? |
| --- | --- | --- | --- | --- |
| `ctrl+b q` (default `[keys] detach = "prefix+q"`) | Yes | `0` | Yes | Yes |
| `ctrl+]`, `ctrl+\`, `ctrl+q`, `ctrl+b d`, `ctrl+a d`, `ctrl+b ctrl+q`, `ctrl+b esc` | No (passed through or ignored) | — | — | Yes |
| `SIGTERM` | Yes | `0` | — | Yes |
| Closing PTY master (`SIGHUP` / hangup) | **No (hung >2.0s)** | `null` (still alive) | — | Yes, **holds lock!** |
| Pane closed while attached | Yes | `1` (`terminal attach ended: terminal <tid> not found`) | — | No (pane terminated) |
| Evicted by another client's `--takeover` | Yes | `1` (`terminal attach taken over`) | — | Yes |
| Target TUI exits back to shell | No (stays attached to shell) | — | — | Yes |

> **Critical bug/gotcha for ReGroup:** Closing the PTY master (`SIGHUP`) did **not** cause `herdr terminal attach` to exit within 2s, so it stayed alive holding the exclusive terminal lock. The very next `terminal attach` (without `--takeover`) failed with exit `1`: `already has an attached client; retry with --takeover`. ReGroup **must** send explicit detach (`ctrl+b q` or `SIGTERM` for PTY attach, or `{"type":"terminal.release"}` for NDJSON control) when closing or recycling a surface.

### Custom `[keys]` prefix/detach config
With `HERDR_CONFIG_PATH` setting `[keys] prefix = "ctrl+a"` and `detach = "prefix+d"` (validated via `herdr config check` → `config: ok`), `ctrl+b q` no longer detached `terminal attach` (`poll() == None`), though `ctrl+a d` also did not exit in the quick 300ms PTY probe — confirming `[keys]` *does* affect `terminal attach` (making hardcoded `ctrl+b q` fragile if the user customizes `config.toml`). This strongly favors `terminal session control` for ReGroup.

---

## 4. Running TUI Restoration, Resize & Rapid Detach/Reattach

A Python TUI (`tui_app.py` inside `probe.py`) printed 200 scrollback lines, entered `\x1b[?1049h`, logged its `pid`, terminal size, `SIGWINCH` count, monotonic `tick`, and received keys to a JSON file, and painted `TUI_MARKER` + `BOTTOM_ROW_<cols>x<rows>_PID_<pid>` on every tick and `SIGWINCH`.

Observed results:
- **Initial attach (`80×24`):** `TUI_MARKER` rendered (`true`), inner PTY size `[24, 80]`, PID `77168`.
- **Live resize (`80×24` → `120×36` + `SIGWINCH`):** inner PTY size updated to `[36, 120]`, `sigwinch_count` incremented (`+1`), `BOTTOM_ROW_120x36_PID_77168` rendered (`true`).
- **Simple raw alt-screen attach check** (`printf '\033[?1049h\033[2J\033[1;1HTEST_ALT_999'; sleep 30`): `TEST_ALT_999` appeared in raw attach bytes (`true`, 2,416 bytes).
- **5 rapid detach + reattach cycles** (~510–916 ms each, 80 ms gap, varying sizes `100×30`, `70×20`, `132×40`, `80×24`, `110×35`):
  - **PID stayed identical (`77168`) across all 5 cycles (`all_same_pid: true`).**
  - **Process never stopped or restarted:** `tick` rose monotonically `1 → 9 → 11 → 15 → 17 → 20`.
  - **Resize propagated on every single reattach:** `sigwinch_count` rose `0 → 1 → 2 → 3 → 4 → 5 → 6`, inner `current_size` matched every requested size.
  - **Input verified immediately after reattach (cycle 3):** sending `"X"` immediately recorded `keys_seen: ["X"]`.
  - *Minor harness note:* In cycles 1, 2, and 4, our naive substring check after `strip_ansi()` missed `TUI_MARKER` because Herdr's synchronized frame emits incremental cursor-positioned cell updates (`\x1b[row;colH`) rather than always redrawing unchanged prefix spans within the 500 ms capture window; cycles 3 and 5 matched both `TUI_MARKER` and `BOTTOM_ROW` verbatim.

---

## 5. Exclusive Ownership, Dual-Attach & `terminal session` NDJSON Protocol

| Scenario (Client A already holds `terminal attach`) | Result | Client A alive? |
| --- | --- | --- |
| Client B: `terminal attach <tid>` (no `--takeover`) | Exit `1`: `already has an attached client; retry with --takeover` | Yes |
| Client C: `terminal session observe <tid>` | Stays alive, streams full NDJSON frames passively (`stderr: ""`) | Yes |
| Client D: `terminal session control <tid>` (no `--takeover`) | **Exit `0`!** Emits stdout `{"reason":"terminal attach failed: terminal <tid> already has an attached client; retry with --takeover","type":"terminal.closed"}` (`stderr: ""`) | Yes |
| Client E: `terminal attach <tid> --takeover` | Client E connects (2,418 bytes) | **No** — exited `1`: `herdr: server shut down: terminal attach taken over` |

### Discovered `terminal session control` / `observe` NDJSON contract
> Note: This stream protocol is **not** documented in `herdr api schema` (which covers the 102 JSON RPC methods on `herdr.sock`). All fields below were verified empirically against `herdr 0.9.5`.

**Server → Client (stdout):**
```json
{"type":"terminal.frame","seq":1,"width":80,"height":24,"full":true,"encoding":"ansi","bytes":"<base64 VT bytes>"}
{"type":"terminal.frame","seq":2,"width":80,"height":24,"full":false,"encoding":"ansi","bytes":"<base64 VT bytes>"}
{"type":"terminal.frame","seq":4,"width":100,"height":30,"full":true,"encoding":"ansi","bytes":"<base64 VT bytes>"}
{"type":"terminal.closed","reason":"detached"}
```
- **Critical pitfall:** `terminal session control` exits **`0`** even on rejection (`already has an attached client`). ReGroup **must** inspect `terminal.closed.reason`, not just process exit status.

**Client → Server (stdin, exact accepted `type` variants from server error):**
- `terminal.input` — verified: `{"type":"terminal.input","bytes":"<base64>"}` wrote `echo CTL_HELLO_42\r` and returned output containing `CTL_HELLO_42`
- `terminal.resize` — verified: `{"type":"terminal.resize","cols":100,"rows":30}` emitted `full: true` frame at `100×30`
- `terminal.scroll` — requires `direction` field (error: `missing field 'direction'`)
- `terminal.mouse` — present in enum (not probed in detail)
- `terminal.release` — verified: cleanly emitted `{"reason":"detached","type":"terminal.closed"}` and exited `0`

---

## 6. Activity / Status Contract & Seen-State Semantics

### Exact enum values (from `herdr api schema`, protocol `22`)
- **`PaneAgentState` (writable via `pane.report_agent`):** `idle | working | blocked | unknown`
- **`AgentStatus` (reported in `PaneInfo`, `AgentInfo`, `TabInfo`, `WorkspaceInfo`, events):** `idle | working | blocked | done | unknown`
  - **`done` is server-synthesized**, never directly reportable.
  - **No `stale` or `offline` enum values exist** in Herdr's schema; ReGroup must derive `offline` from transport state and `stale` from heartbeat/age or missing live process.

### Observed state transitions (`bg_pid` unfocused initially)
1. Fresh shell pane → `agent: null`, `agent_status: "unknown"`.
2. `report-agent --state working --seq 1` → `agent_status: "working"`, `state_change_seq: 1`, `completion_seq: null`.
3. `report-agent --state blocked --seq 2` → `agent_status: "blocked"`, `state_change_seq: 2`.
4. `report-agent --state working --seq 3` → `agent_status: "working"`, `state_change_seq: 3`.
5. `report-agent --state idle --seq 4` (while unfocused) → **`agent_status: "done"`**, `completion_seq: 4`, `state_change_seq: 4`.
6. Stale update `report-agent --state working --seq 2` (`2 < 4`) → **exit `0` silent no-op**, stayed `done` with `completion_seq: 4`.
7. `tab focus <bg_tab_id>` → server emitted `pane.agent_status_changed` with **`agent_status: "idle"`** (seen-state cleared `done` → `idle`).
8. **Auto-release surprise:** ~150–500 ms after becoming `idle` on an ordinary `zsh` pane with no recognized agent process, Herdr's reconciler automatically released the reported agent:
   ```json
   {"data":{"agent":"custom","final_status":"unknown","pane_id":"w1:p2","released":true,"type":"pane_agent_detected","workspace_id":"w1"},"event":"pane_agent_detected"}
   ```
9. **No automatic stale timeout for `working`:** A pane set to `working` stayed `working` even after a short child command exited cleanly back to the shell prompt.

### Live `events.subscribe` contract
Dot-notation subscription types are required (underscore names return `invalid_request`):
```json
{
  "id": "s1",
  "method": "events.subscribe",
  "params": {
    "subscriptions": [
      {"type": "pane.agent_status_changed", "pane_id": "w1:p2"},
      {"type": "pane.agent_detected"}
    ]
  }
}
```
Ack: `{"id":"s1","result":{"type":"subscription_started"}}`. Events carry `event` (dot-notation for `pane.agent_status_changed`, underscore for `pane_agent_detected`) and `data` (`agent`, `agent_status`, `pane_id`, `workspace_id`, plus `released`/`final_status` on release).

### Key `AgentInfo` fields relevant to ReGroup
`terminal_id`, `pane_id`, `tab_id`, `workspace_id`, `agent`, `display_agent`, `agent_status`, `focused`, `cwd`, `foreground_cwd`, `state_change_seq`, `completion_seq`, `revision`, `state_labels`, `tokens` (max 32 key/value pairs), `agent_session`, `terminal_title`, `terminal_title_stripped`, `screen_detection_skipped`, `interactive_ready`, `launch_pending`.

> **Multi-client seen-state caveat:** Per `herdr --skill` and observed behavior, CLI/API `tab focus` / `agent focus` flips the server-global seen state (`done` → `idle`), whereas Herdr's own TUI tracks viewed completions per client. ReGroup should track its own client-side `seenCompletionSeq` against `completion_seq` rather than relying solely on calling server `focus` mutations.

---

## 7. Remote SSH Attach Feasibility (Read-Only Analysis)

*No external SSH hosts were contacted in this local spike.* Based on `herdr --help`, `herdr --skill`, `herdr --default-config`, `herdr machine -h`, and binary inspection:

- **What Herdr already supports:**
  - `herdr machine add <ssh-target>` prepares a remote Herdr server and saves a profile (uses OpenSSH `BatchMode=yes`, `StrictHostKeyChecking=yes`, `ServerAliveInterval=15`, `ServerAliveCountMax=4`, `ControlMaster=auto`, `ControlPersist=600`).
  - `herdr --machine <label-or-id> <cmd>` forwards **non-interactive API commands** to the remote session without launching a TUI. Never installs/starts/restarts servers, never falls back to Local.
  - `herdr --remote <ssh-target>` attaches the **full Herdr TUI app** over SSH (not a single pane stream).
  - `server.ssh_agent.register` capability exists for connection-scoped SSH agent registration.
  - `[remote] manage_ssh_config = true` (default) generates an SSH config that includes `~/.ssh/config` first and adds keepalive fallbacks plus a private per-attach ControlMaster socket.
- **Gap for ReGroup:**
  - Per `herdr --skill`, **"Local configuration, session management, installation commands, and interactive attachment are not forwarded"** via `herdr --machine`.
  - Therefore, ReGroup **cannot** rely solely on `herdr --machine` for remote terminal surfaces. Instead, the cleanest direct SSH path (zero local relay daemon) is:
    1. Use OpenSSH (`ControlMaster=auto`, honoring `~/.ssh/config` and `StrictHostKeyChecking=yes`) to launch `herdr --session <name> terminal session control <terminal_id> --cols C --rows R` per remote surface (with `--takeover` only on explicit user action), **and**
    2. Use a multiplexed SSH socket-forward or `herdr --machine` for snapshot/activity/lifecycle API calls.
  - This needs a dedicated live remote SSH recovery experiment (drop network, sleep/wake, version mismatch, auth failure) before shipping remote support.

---

## 8. Comparison: PTY `terminal attach` vs. NDJSON `terminal session control`

| Dimension | `herdr terminal attach` (PTY) | `herdr terminal session control` (NDJSON) |
| --- | --- | --- |
| Fits `GhosttyKit` default PTY launcher? | Yes (direct command) | Needs custom I/O bridge (or thin local PTY shim) |
| Prefix / detach key conflicts (`ctrl+b q`) | **Yes** (conflicts with tmux/Emacs; breaks if user edits `[keys]`) | **None** (`{"type":"terminal.release"}`) |
| Structured resize & scrollback | Via `SIGWINCH` only | Explicit `terminal.resize` / `terminal.scroll` |
| Structured disconnect/conflict reason | Free-form ANSI message on PTY + exit `1` | Structured JSON `{"type":"terminal.closed","reason":"..."}` (note: exit code is `0`!) |
| Passive multi-view (`observe`) | Separate command anyway | Same NDJSON frame schema (`terminal.frame`) |
| Hangup (`SIGHUP`/close) safety | **Hung >2s, held lock** | Closing stdin / `terminal.release` cleanly detaches |
| Flag-ordering bug (`--takeover`) | Yes (`exit 2` if before `<id>`) | Same CLI parser; put `<target>` first |
| Native `GhosttyKit` scrollback | No (alt-screen virtual viewport) | No (Herdr-owned virtual viewport) |
| Stability / schema contract | CLI documented | Undocumented wire format (pin to `0.9.5` / proto `22`) |

---

## 9. Verdict: **Conditional-Go**

**Go reasons (why Herdr `0.9.5` beats Rex Server for Gate 0 / MVP start):**
1. Local attach, live resize (`SIGWINCH`), alt-screen TUI restoration, and rapid detach/reattach preserve the exact same PID and running state out of the box — **no custom `GHOSTSNP` snapshot decoder needed**.
2. Stable non-reused `terminal_id` handles plus a 102-method JSON Unix socket API with bundled schema (`herdr api schema`) and real push events (`events.subscribe`).
3. Built-in passive `observe` works concurrently alongside an active controller, and explicit `--takeover` handles ownership conflicts cleanly.
4. Richer activity contract (`working`, `blocked`, `done`, `idle`, `unknown`, `completion_seq`, `state_change_seq`, stale-seq rejection) with zero extra daemon.

**Conditions before committing to full MVP:**
1. **Pick the I/O adapter intentionally:** Prefer `herdr terminal session control` (if `GhosttyKit` custom I/O or a tiny in-process PTY bridge is clean) to eliminate `ctrl+b q` prefix collisions and the `SIGHUP` lock-leak bug. If launching `herdr terminal attach` directly in `GhosttyKit`, ReGroup **must** send explicit `SIGTERM` / detach on surface teardown and pass `<terminal_id> --takeover` (flag last).
2. **Design scrollback explicitly:** Do not assume `GhosttyKit` scrollback holds Herdr pane history; wire wheel/scrollbar/search to Herdr (`terminal.scroll` / `pane.read`).
3. **Run a live remote SSH spike:** Validate `ssh` + `terminal session control` reconnect, auth prompts, host-key verification, and server version-mismatch handling against a real remote host (since `herdr --machine` does not forward interactive attachment).
4. **Pin protocol & handle activity gaps:** Pin to Herdr protocol `22` (checking `herdr status --json` on connect), track client-side `seenCompletionSeq` instead of mutating server focus, map `offline` / `stale` locally (since Herdr lacks them), and handle `pane_agent_detected{released: true}`.
5. **Confirm licensing:** Check `docs/licensing-inventory.md` before assuming bundling/redistribution terms (ReGroup should launch the user's installed `herdr` binary rather than bundling it until licensing is confirmed).
