# Gate 0 Experiment C: Rex `GHOSTSNP` Snapshot Restoration & Remote SSH Feasibility

**Date:** 2026-12-20
**Owner:** `@rex-snapshot`
**Status:** Completed (isolated disposable Rex Server 1.0.1 probe; live user Rex.app/Rex Server never touched)
**Repro script:** [probe.py](file:///Users/yfhe/repos/ReGroup/spikes/rex-snapshot/probe.py)

---

## Executive Verdict

**No-Go for Rex Server as ReGroup's *first* backend. Conditional-Go as a *future* Backend #2.**

This probe corrected two stale assumptions from `archive/rexfold/` (which targeted `0.1.0-preview.23`, API rev 19):
- **Better than expected:** `GHOSTSNP` is *not* an undocumented proprietary blob — it matches Ghostty's open `libghostty-vt` v1 snapshot format (`include/ghostty/vt/snapshot.h`) byte for byte, with CRC32C-verified records and trailing transport bytes explicitly supported. In addition, `rex 1.0.1` (API rev 31) now supports `ssh://` natively in the CLI.
- **Worse than expected for a Swift + `GhosttyKit` MVP:** `rex block stream` is **literally unimplemented** in Rex 1.0.1 (`Error: command "rex block stream" is not implemented`), there is no `rex attach` CLI command, `/api/data` does not accept client→server terminal input frames (input goes over `/api/control` RPC), and full `GhosttyKit` (`include/ghostty.h`) exposes **neither** snapshot import **nor** custom I/O streams. Combined with API churn (rev 19 → rev 31) and OSC 7501–only activity reporting, Rex imposes far too much glue for ReGroup's first backend.

---

## 1. Environment & Binary Observed

`rex` is **not** on the default `$PATH`; it is bundled inside `/Applications/Rex.app`:

| Field | Value |
| --- | --- |
| Bundle | `/Applications/Rex.app` (`com.superlogical.rex`, `1.0.1`, build `2429`) |
| Server/CLI binary | `/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex` |
| `rex version` | `rex 1.0.1` / commit `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0` / built `2026-12-03T16:21:45Z` |
| API revision | `revision 31 (supports 0 to 31)` (up from rev 19 in `archive/rexfold/` preview.23) |
| Ghostty reference checked | Ghostty v1.4.0 clone at `/tmp/ghostty-spike/ghostty` (`include/ghostty/vt/snapshot.h`, `include/ghostty.h`, `src/terminal/snapshot/record.zig`) |

All live experiments ran inside a fresh `/tmp/rs-*` directory with `env -i`, empty Lua config, temporary `--state-dir`, `--restore=false`, and `--autostart=false`. No live user Rex session, socket, or config was inspected or modified.

Note also: `/Applications/Rex.app/Contents/Resources/` contains `swift-ghostty_GhosttyRender.bundle`, confirming `Rex.app` integrates Ghostty's rendering directly rather than going through an external PTY attach helper.

---

## 2. `GHOSTSNP` Snapshot & `\x1b_rex1;<nonce>;` Wire Protocol

### 2.1 Exact Observed Format (Verified Live with CRC32C)

Opening `/api/data` with subprotocol `rex.data.terminal.v1` and sending the 17-byte `HELLO` (`0x01 || 16-byte single-use ticket` from `data.connect`) returns a 32-byte `WELCOME`:

- byte `0`: `0x81`
- bytes `1..16`: 16-byte `resume_token`
- bytes `17..19`: `00 00 00`
- bytes `20..23`: `retention_ms` (`u32 LE`, observed `60000`)
- bytes `24..31`: `nonce` (`u64 LE`, used in `\x1b_rex1;<nonce>;...`)

The **very first binary WebSocket message** contains a complete `GHOSTSNP` v1 snapshot followed immediately (in the same frame) by the initial resize APC:

1. **10-byte envelope:** `"GHOSTSNP"` (8 bytes) + `version` (`u16 LE = 1`)
2. **CRC32C-protected record sequence:** `tag u16 LE | payload_len u32 LE | CRC32C u32 LE | payload` (CRC32C covers `tag + payload_len + payload`, not the CRC field itself)
3. **Observed records (primary-only session, 80×24, 640×384 px):** 7 records, **all `crc_ok=True`**, `finish_end_offset=1914` / `total_frame_bytes=2072`:
   `terminal(1, 921B)` → `screen(2, 54B)` → `page(3, 853B)` → `continuation(7, 0B)` → `ready(5, 0B)` → `history(4, 6B)` → `finish(6, 0B)`
4. **Observed records (alternate-screen session, 97×31, 776×496 px):** 10 records, **all `crc_ok=True`**, `finish_end_offset=2301` / `total_frame_bytes=2459`:
   `terminal(1, 924B)` → `screen(2, 77B)` → `page(3, 872B)` → `screen(2, 54B)` → `page(3, 252B)` → `continuation(7, 0B)` → `ready(5, 0B)` → `history(4, 6B)` → `history(4, 6B)` → `finish(6, 0B)`
5. **Unconsumed trailing bytes immediately after `finish` (tag `6`):**
   ```text
   \x1b_rex1;<nonce>;{"type":"resize","cols":97,"rows":31,"cell_width_px":8,"cell_height_px":16,"owner":"client:..."}\x1b\\
   ```
   This matches `include/ghostty/vt/snapshot.h` exactly: *"At FINISH this identifies the first byte after the snapshot. Trailing bytes are not consumed."*

Note why naive byte scraping fails: on the alternate screen, `ALT_SCREEN_MARKER` was not contiguous in raw snapshot bytes even though `com.superlogical.terminal.format(format: "vt")` confirmed it was present on screen. Decoding requires `libghostty-vt` (not substring scanning).

### 2.2 Can ReGroup Feed `GHOSTSNP` Directly Into `GhosttyKit` or a PTY Helper?

| Target | Direct `GHOSTSNP` feed? | Evidence / Constraint |
| --- | --- | --- |
| **`libghostty-vt` (standalone VT core)** | **Yes** | `include/ghostty/vt/snapshot.h` defines `ghostty_snapshot_decoder_new_buf`, `ready()`, `next()`, `decode()`, and `GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET`. Caveat in header: *"Snapshot format version 1 is a work in progress and does not yet carry a binary-compatibility guarantee."* |
| **Full `GhosttyKit` (`include/ghostty.h`, `ghostty_surface_t`)** | **No** | Zero references to `snapshot` and zero custom I/O stream/FD hooks in `include/ghostty.h` (`ghostty_surface_*` manages Metal UI/focus/keys/selection/split over Ghostty's internal PTY). |
| **PTY attach helper subprocess** | **No** | A PTY expects VT byte streams, not binary `GHOSTSNP` records. |

**Practical consequence for ReGroup (Swift + `GhosttyKit`):** Without forking/patching `GhosttyKit` (Option C below), there are only two non-fork workarounds, both imperfect:
- **Option A — `format("vt")` RPC shim:** Open control + data WebSockets, fetch `com.superlogical.terminal.format` (`format: "vt"`, `extra_*` flags), replay VT into the surface's PTY, strip `\x1b_rex1;<nonce>;` APCs, stream subsequent `/api/data` bytes, and send keystrokes via `com.superlogical.terminal.write`. **Risks:** race window between `format` RPC and `/api/data` live stream; loses exact scrollback/history overlap, unfinished VT continuation, and Kitty images.
- **Option B — `libghostty-vt` decode → VT re-encode shim:** Decode `GHOSTSNP` into a temp `libghostty-vt` terminal, serialize back to VT with `formatter`, replay into `GhosttyKit` PTY, then strip `\x1b_rex1;` APCs and stream live bytes. **Risks:** eliminates the snapshot-to-live race, but still loses Kitty image payloads / unfinished continuation across the VT boundary, links *both* `GhosttyKit` and `libghostty-vt` snapshot APIs, and inherits the unstable v1 format warning.
- **Option C — Fork/patch `GhosttyKit`:** Add snapshot-backed surface init + custom I/O callbacks (essentially replicating what `Rex.app` maintains internally). High ongoing maintenance cost.

---

## 3. `rex block stream` & `/api/data` Directionality

- **`rex block stream` is NOT implemented in Rex 1.0.1:**
  ```text
  returncode=1 stdout_len=0 stderr='Error: command "rex block stream" is not implemented\n'
  ```
  Closing stdin immediately yields `BrokenPipeError`. There is no `rex attach` CLI command either.
- **`/api/data` (`rex.data.terminal.v1`) is one-way for terminal input in practice:**
  Sending raw binary bytes `b"DIRECT_DATA_WS_INPUT\n"` over `/api/data` produced **no echo** (`stream_contains_ECHO_DIRECT_DATA_WS_INPUT: False`). Interactive typing goes over the separate `/api/control` WebSocket via `com.superlogical.terminal.write` (UTF-8 string `args.data`, returns `bytes_written`).

---

## 4. `session.attach`, `session.own_block`, `data.connect`, Resize, Alt Screen & Recovery

Verified live against isolated Rex 1.0.1:

- **Attachment prerequisite:** `data.connect` requires `session.attach` or `session.bootstrap` on the calling control connection; `session.attach_all` fails with `conflict`. Tickets are single-use and user-scoped (`expires_in_ms: 60000`).
- **Dual-client ownership & resize queueing:**
  - Client 1 called `session.own_block(mode: "take")` and resized to `97×31`.
  - Client 2 called `session.own_block(mode: "request")` → response kept `owner = client1`.
  - Client 2 called `com.superlogical.terminal.resize(60×20)` → live PTY **stayed `97×31`**, while Client 2's request was queued in `size.desired[]`.
  - Client 2 called `session.own_block(mode: "take")` → `owner` switched to `client2` and the deferred `60×20` resize applied automatically.
  - Every applied resize emitted `\x1b_rex1;<nonce>;{"type":"resize","cols":97,"rows":31,"cell_width_px":8,"cell_height_px":16,"owner":"client:..."}` on `/api/data` (validated via `stty size` returning `31 97`).
- **Scrollback & TUI alternate screen:**
  - Primary and alternate screens are serialized separately as two `screen`+`page`+`history` groups inside `GHOSTSNP`.
  - `com.superlogical.terminal.modes` accurately reported `screen: "alternate"`.
  - `com.superlogical.terminal.format(format: "vt", extra_modes: true, extra_cursor: true, extra_style: true)` returned 129 bytes starting with `\x1b[?1049h` and ending with cursor restore `\x1b[8;14H\x1b[0m`.
- **Disconnect / offline recovery & resume (`0x02`):**
  - Shell PID (`72764`) remained identical across disconnect, alternate screen switch, ownership handoff, and fresh-ticket reconnect.
  - Sending resume frame `0x02 || resume_token || offset` returned reject **`0x82 0x03`** after both clean close and abrupt socket drop across all tested offsets (`0`, `len(live)`, `len(snap)+len(live)`). **Fallback to fresh `data.connect` + fresh `GHOSTSNP` is mandatory today.**

---

## 5. Remote SSH Transport & Authentication

`archive/rexfold/internal/rex/endpoint.go` (preview.23, rev 19) only supported `unix`, `http(s)`, and `ws(s)`. **Rex 1.0.1 (rev 31) changed this materially:**

- **CLI SSH support now exists:** `rex __internal skill` and `rex server install --help` document:
  - `rex -S ssh://[USER@]HOST[:PORT] ...` (runs the user's own `ssh`, reusing keys, `ssh-agent`, `ssh_config`, and `known_hosts`; non-interactive — fails instead of prompting for passwords/host keys).
  - `rex hosts add LABEL ssh://HOST` (note: `hosts add --help` also notes `unix:///tmp/rex.sock` works as the local end of an `ssh -L` forward).
  - `rex server install --label LABEL ssh://HOST` (**Linux with systemd only** today; macOS/BSD remote install is unsupported).
- **Direct wire transport options** (from `rex server run --help` and `api list`):
  - `unix` socket (`peer_credentials`, default mode `0600`)
  - Plain TCP HTTP/WS (`--allow-anonymous` — admits every caller with full access, no independent caller auth)
  - Embedded Tailscale (`tsnet` via `--tailscale`) or host `tailscaled` (`--tailnet-allow-identified` / `--tailscale-allow-tailnet-members`)
  - Device pairing (`server.pairing.open|confirm|reject|close|remove`)
  - Multi-account `rex login-server` (runs as root, PAM/shadow/tailnet)
- **Implication for ReGroup:** Because ReGroup connects directly without a separate local relay daemon, SSH access to a remote Rex Server still requires ReGroup to manage its own `ssh -L` tunnel (or invoke `rex` CLI for discovery/forwarding), locate the remote Unix socket, and handle non-interactive SSH failures cleanly.

---

## 6. Program-Status / Activity Reporting vs. Herdr

Rex exposes `com.superlogical.terminal.program_status`, backed strictly by **OSC 7501** escape sequences:

- **Verified live syntax:** colon-separated `key=value` terminated by ST (`\x1b\\`), with base64 `msg`:
  ```text
  \x1b]7501;state=blocked:kind=permission:app=claude:msg=QXBwcm92ZSBiYXNoPw==\x1b\\
  ```
  Returned:
  ```json
  {
    "records": [{
      "state": "blocked",
      "kind": "permission",
      "app": "claude",
      "effective_app": "claude",
      "msg": "Approve bash?",
      "updated_at": "2026-12-20T13:05:42.922857-08:00",
      "owner": { "pid": 72764, "name": "bash" }
    }]
  }
  ```
  (JSON, semicolon-separated, and BEL-terminated test payloads were ignored.)
- **Schema:** `state` (`idle` | `working` | `done` | `blocked` | `error`), `kind` (`permission` | `question` | `auth`), optional `progress` (0–100), hierarchical `id` (`parent/child`), `app`/`effective_app`, `title`, `msg`, `updated_at`, and foreground `owner` (`pid` + `name` to detect PID reuse).
- **Gap vs. Herdr:** Rex only reports *program-emitted* OSC 7501 records. It has **no** output-heuristic detection for agents/tools that don't emit OSC 7501, and **no** server-side `seen`/unread dismissal state — ReGroup must layer `unknown`, `stale`, and `seen` tracking client-side.

---

## 7. Comparison vs. Herdr as ReGroup's First Backend

*(Herdr comparison uses `plans/motivation-plan.md` §5 & §7; check `spikes/herdr-attach/REPORT.md` from `@herdr-spike` for live Herdr 0.9.5 measurements.)*

| Dimension | Rex Server `1.0.1` (rev 31) | Herdr `0.9.5` (per plan) |
| --- | --- | --- |
| Direct CLI PTY attach | **None** (`rex block stream` unimplemented; no `rex attach`) | `herdr terminal attach` documented |
| `GhosttyKit` integration (no fork) | Hard: requires custom WS client + `GHOSTSNP`→VT bridge (or `format("vt")` shim) + APC stripping | Straightforward PTY attach command per surface |
| Terminal I/O symmetry | Split: binary server→client WS (`/api/data`) + RPC client→server writes (`/api/control`) | Standard bidirectional PTY |
| Snapshot restoration fidelity | High *with* `libghostty-vt` (`GHOSTSNP` v1, CRC32C, Kitty images), unstable v1 spec | Delegated to `herdr terminal attach` |
| API stability & distribution | Closed-source; bundled in `Rex.app` (not on `$PATH`); jumped rev 19 → 31 in weeks; non-redistributable | Separate installed CLI (`herdr`) |
| Remote SSH | CLI supports `ssh://` (`rex 1.0.1`); direct client still needs `ssh -L` tunnel + Linux-only remote install | To be validated in `spikes/herdr-attach/` |
| Activity reporting | Clean structured OSC 7501 (`blocked` kinds, `progress`, `owner`), no heuristic detection or seen-state | Detection + seen-state semantics |

### Recommendation

1. **Choose Herdr (not Rex) for Gate 0/2 MVP** assuming `spikes/herdr-attach/` confirms reliable `terminal attach` restoration and SSH behavior. It avoids fighting `GhosttyKit`'s lack of snapshot/custom-I/O APIs and lets ReGroup validate its real differentiator (4-level calm sidebar + `GhosttyKit` craft).
2. **Keep Rex as a strong Backend #2 candidate** once ReGroup either (a) lands a stable `libghostty-vt` snapshot bridge or (b) builds against a Ghostty API that exposes snapshot import + custom I/O, or (c) Rex ships an interactive `rex attach` / working `rex block stream`.

---

## 8. Open Unknowns

1. **Exact meaning of reject code `0x82 0x03`** on `rex.data.terminal.v1` resume (`0x02`) — returned across both clean close and abrupt socket drop for all tested offsets; undocumented in public search results. (Note: `archive/rexfold/` preview.23 observed `0x82 0x01`.)
2. **Actual `GhosttySnapshotDecoder` round-trip test:** We verified `GHOSTSNP` record layout and CRC32C in Python against `snapshot.h`, and did not yet compile C code linking `libghostty-vt` to decode a live Rex 1.0.1 snapshot end-to-end (specifically confirming whether Rex 1.0.1's `terminal`/`page` payloads match Ghostty v1.4.0's exact struct fields, since v1 carries no binary-compatibility guarantee).
3. **Real remote `ssh://` end-to-end probe:** We inspected `rex 1.0.1`'s CLI help/skill docs without dialing any remote SSH host (no disposable remote test VM configured).
4. **Client→server resize latency and Kitty image payload size** over SSH tunnels under high-output TUIs.
5. **Rex license terms for third-party clients:** Closed-source binary; ReGroup must not bundle or redistribute `rex`.
