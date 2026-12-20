# Gate 0B (remote): Herdr 0.9.5 over SSH

**Date:** 2026-12-20 · **Remote:** `oncology.gradebot.org` (Ubuntu, Linux x86_64, OpenSSH 10.2p1, `herdr 0.9.5`, reached via `proxytunnel` on :443) · **Local:** macOS, `herdr 0.9.5`, `regroup-herdr-bridge` from `app/bridge/`

**Verdict: Go, with one architecture change.** Carry both the control plane and the terminal stream over a single `ssh -L` Unix-socket forward per machine, and run the *local* `herdr` CLI against the forwarded socket. Do not run `herdr` on the remote host through a new SSH exec session for each pane attach.

All tests used a disposable Herdr server under `/tmp/rgr-*` on the remote, with an isolated `HOME`/`XDG_*`. The user's real Herdr sessions were never touched, and every run ended with `remote cleanup: CLEAN`.

## Results (`probe.py --stream-via-forward`, 12/12 pass)

| Check | Result |
| --- | --- |
| `session.snapshot` through `ssh -L local.sock:remote.sock` | 1 ws / 1 tab / 1 pane, **118–149 ms** per call |
| `tab.create` through the forward | returns `tab.tab_id` (`w1:t2`), visible in the next snapshot, 128 ms |
| Bridge attach ×3 (local `herdr` CLI → forwarded socket) | exit 0 each time, **first byte 0.3 s** |
| Remote process survives detach/reattach | same PID `3613772`, ticker advanced 3 → 9 → 15 across attaches |
| Second controller on the same terminal | **exit 10** (conflict); holder exits 0 on SIGTERM |
| Lock released after holder SIGTERM | next attach exit 0 with frames |

## Findings

1. **Each new SSH exec session on oncology costs 10–17 s, even over a ControlMaster.** The remote `zsh -c true` itself takes under 20 ms, and forwarding channels (`direct-streamlocal`) open instantly. The cost comes from the server's per-session setup (likely PAM/session hooks). A per-attach `ssh host herdr terminal session control …` (the bridge's current `--ssh` mode) therefore makes every pane attach or reconnect wait 10–17 s. With the probe's original 6–8 s windows, this showed up as "0 bytes".
2. **`herdr terminal session control` dials two sockets.** Besides `herdr.sock`, it connects to the sibling `herdr-client.sock` in the same directory. When only `herdr.sock` was forwarded, the bridge failed with exit 12 (`Socket path: …/h-client.sock`). Forwarding both sockets under their real names fixes it.
3. **The local and remote CLIs interoperate.** The macOS `herdr 0.9.5` client drives the Linux `herdr 0.9.5` server through the forwarded sockets with no remote exec, including `--takeover`/conflict semantics.
4. **The `ssh -L` socket file appears before the link is usable.** Readiness must be checked with a real RPC (the probe retries `session.snapshot`), not by checking that the socket file exists.

## Implications for `app/`

*Implemented in `app/ReGroup/SSHForwarder.swift`; try it with `app/scripts/run-remote-sandbox.py`.*

- **Per endpoint**, the app should own one long-lived `ssh -N -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes -L <local>/herdr.sock:<remote>/herdr.sock -L <local>/herdr-client.sock:<remote>/herdr-client.sock <host>`. It reuses the user's `~/.ssh/config` (ProxyCommand, keys) and keeps `BatchMode=yes` / `StrictHostKeyChecking=yes`.
- `HerdrSocketClient` and the bridge then use the local forwarded socket, the same code path as local endpoints. The bridge's `--ssh` mode becomes a fallback only.
- The remote socket path must be discovered once per connection, for example `ssh host 'echo ${XDG_CONFIG_HOME:-$HOME/.config}/herdr/sessions/<name>/herdr.sock'`. That one exec still pays the 10–17 s session cost, but only once per connect, not once per attach.
- Connectivity state should follow the forwarder process: `reconnecting` while it starts or retries, `offline` when it exits, `authFailed` on BatchMode auth errors.

## Reproduce

```bash
python3 -I spikes/herdr-remote/probe.py --host oncology.gradebot.org \
    --remote-herdr /home/$USER/.local/bin/herdr \
    --bridge app/bridge/.build/regroup-herdr-bridge --stream-via-forward --attach-seconds 6
```

Other modes: omit `--stream-via-forward` to use the bridge's `--ssh` exec path (needs `--attach-seconds` > 20 on oncology). Add `--mux` to share one ControlMaster across all SSH calls.
