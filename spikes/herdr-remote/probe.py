#!/usr/bin/env python3
"""Gate 0B remote probe: Herdr 0.9.5 over SSH for ReGroup.

Checks, against a disposable Herdr server on a remote host (never the user's sessions):
  1. Control plane: OpenSSH Unix-socket forwarding (-L local.sock:remote.sock) carries the
     NDJSON socket API (session.snapshot, tab.create) unchanged.
  2. Terminal stream: regroup-herdr-bridge --ssh attaches, receives frames, detaches on SIGTERM
     (exit 0), and the remote process survives repeated detach/reattach with the same PID.
  3. Ownership: a second controller on the same terminal exits 10 (conflict).

Usage:
  python3 -I spikes/herdr-remote/probe.py --host oncology.gradebot.org \
      --remote-herdr /home/USER/.local/bin/herdr --bridge app/bridge/.build/regroup-herdr-bridge
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from typing import Any

SSH_OPTS = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=15"]
SESSION = "rgr"

REMOTE_SETUP = r"""
set -eu
H={herdr}
R=$(mktemp -d /tmp/rgr-XXXXXX)
mkdir -p "$R/home" "$R/xdg" "$R/state" "$R/run"
printf '[remote]\nmanage_ssh_config = false\n' > "$R/herdr.toml"
E="env -i PATH=/usr/bin:/bin HOME=$R/home XDG_CONFIG_HOME=$R/xdg XDG_STATE_HOME=$R/state XDG_RUNTIME_DIR=$R/run HERDR_HOME=$R/home/.herdr HERDR_CONFIG_PATH=$R/herdr.toml HERDR_LOG=$R/h.log"
SOCK="$R/xdg/herdr/sessions/{session}/herdr.sock"
setsid nohup $E "$H" server --session {session} > "$R/server.out" 2>&1 < /dev/null &
for i in $(seq 1 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
[ -S "$SOCK" ] || {{ echo "NO_SOCKET"; cat "$R/server.out"; exit 1; }}
WS=$($E "$H" --session {session} workspace create --label remote --cwd "$R")
echo "DIR=$R"
echo "SOCK=$SOCK"
echo "SOCKDIR=$(ls "$(dirname "$SOCK")" | tr '\n' ' ')"
echo "WSJSON=$WS"
"""

REMOTE_RUN = r"""
H={herdr}; R={dir}
E="env -i PATH=/usr/bin:/bin HOME=$R/home XDG_CONFIG_HOME=$R/xdg XDG_STATE_HOME=$R/state XDG_RUNTIME_DIR=$R/run HERDR_HOME=$R/home/.herdr HERDR_CONFIG_PATH=$R/herdr.toml"
$E "$H" --session {session} pane run {pane} 'i=0; while true; do i=$((i+1)); printf "tick %d pid %d\n" $i $$; sleep 1; done' >/dev/null
"""

REMOTE_CLEANUP = r"""
H={herdr}; R={dir}
case "$R" in /tmp/rgr-*) ;; *) echo "refusing to clean $R"; exit 1;; esac
E="env -i PATH=/usr/bin:/bin HOME=$R/home XDG_CONFIG_HOME=$R/xdg XDG_STATE_HOME=$R/state XDG_RUNTIME_DIR=$R/run HERDR_HOME=$R/home/.herdr HERDR_CONFIG_PATH=$R/herdr.toml"
$E "$H" --session {session} server stop >/dev/null 2>&1 || true
sleep 0.5
pkill -f "$R" 2>/dev/null || true
rm -rf "$R"
[ -e "$R" ] && echo "LEFTOVER $R" || echo "CLEAN"
"""


def ssh(host: str, script: str, timeout: float = 60) -> str:
    """Runs a bash script on the remote host and returns stdout."""
    out = subprocess.run(["ssh", *SSH_OPTS, host, "bash -s"], input=script, capture_output=True,
                         text=True, timeout=timeout)
    if out.returncode != 0:
        raise RuntimeError(f"remote script failed ({out.returncode}): {out.stdout}{out.stderr}")
    return out.stdout


def rpc(sock_path: str, method: str, params: dict[str, Any] | None = None) -> tuple[dict[str, Any], float]:
    """Sends one NDJSON request over a Unix socket; returns (result, seconds)."""
    t0 = time.monotonic()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(20)
    s.connect(sock_path)
    s.sendall((json.dumps({"id": "probe", "method": method, "params": params or {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = s.recv(1 << 16)
        if not chunk:
            break
        buf += chunk
    s.close()
    obj = json.loads(buf)
    if "error" in obj:
        raise RuntimeError(f"{method}: {obj['error']}")
    return obj["result"], time.monotonic() - t0


BRIDGE_TARGET: list[str] = []  # set in main(): either --ssh/--socket(remote) or --socket(local forward)


def run_bridge(bridge: str, terminal: str, seconds: float,
               env: dict[str, str] | None = None) -> tuple[int, bytes, str, float]:
    """Attaches via the bridge, reads for `seconds`, then SIGTERMs; returns (exit, stdout, stderr, first_byte_s)."""
    cmd = [bridge, "--pane", terminal, *BRIDGE_TARGET]
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    os.set_blocking(p.stdout.fileno(), False)
    data, first = b"", -1.0
    deadline = t0 + seconds
    while time.monotonic() < deadline and p.poll() is None:
        try:
            chunk = p.stdout.read()
        except BlockingIOError:
            chunk = None
        if chunk:
            if first < 0:
                first = time.monotonic() - t0
            data += chunk
        time.sleep(0.05)
    if p.poll() is None:
        p.send_signal(signal.SIGTERM)
    try:
        code = p.wait(timeout=15)
    except subprocess.TimeoutExpired:
        p.kill()
        code = -9
    rest = p.stdout.read() or b""
    return code, data + rest, (p.stderr.read() or b"").decode(errors="replace"), first


def ticks(data: bytes) -> list[tuple[int, int]]:
    return [(int(a), int(b)) for a, b in re.findall(rb"tick (\d+) pid (\d+)", data)]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", required=True)
    ap.add_argument("--remote-herdr", required=True, help="absolute path (no ~) to herdr on the remote host")
    ap.add_argument("--bridge", required=True)
    ap.add_argument("--attach-seconds", type=float, default=30,
                    help="window per bridge attach; must exceed SSH connect time when not multiplexed")
    ap.add_argument("--stream-via-forward", action="store_true",
                    help="bridge runs the LOCAL herdr CLI against the forwarded socket (no remote exec per attach)")
    ap.add_argument("--local-herdr", default=os.path.expanduser("~/.local/bin/herdr"))
    ap.add_argument("--mux", action="store_true",
                    help="share one OpenSSH ControlMaster connection for setup, forward, and every bridge attach")
    a = ap.parse_args()

    results: list[tuple[str, bool, str]] = []
    def record(name: str, ok: bool, detail: str) -> None:
        results.append((name, ok, detail))
        print(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}", flush=True)

    fmt = {"herdr": shlex.quote(a.remote_herdr), "session": SESSION}
    remote_dir = ""
    fwd = None
    local_dir = tempfile.mkdtemp(prefix="rgr-", dir=os.environ.get("TMPDIR", "/tmp"))
    local_sock = os.path.join(local_dir, "herdr.sock")
    # `herdr terminal session control` also dials a sibling "<name>-client.sock"; forward both.
    local_client_sock = os.path.join(local_dir, "herdr-client.sock")
    bridge_env = None
    master = None
    if a.mux:
        cm = os.path.join(local_dir, "cm")
        mux_opts = ["-o", f"ControlPath={cm}", "-o", "ControlMaster=auto", "-o", "ControlPersist=no"]
        SSH_OPTS.extend(mux_opts)
        t0 = time.monotonic()
        master = subprocess.Popen(["ssh", *SSH_OPTS, "-M", "-N", a.host], stdin=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL)
        while subprocess.run(["ssh", "-S", cm, "-O", "check", a.host], capture_output=True).returncode != 0:
            if master.poll() is not None or time.monotonic() - t0 > 60:
                print("FAIL  ssh ControlMaster did not come up")
                return 1
            time.sleep(0.2)
        print(f"INFO  ControlMaster up in {time.monotonic() - t0:.1f}s", flush=True)
        shim = os.path.join(local_dir, "bin")
        os.mkdir(shim)
        with open(os.path.join(shim, "ssh"), "w") as f:  # bridge execs `ssh` from PATH
            f.write("#!/bin/sh\nexec /usr/bin/ssh " + " ".join(shlex.quote(o) for o in mux_opts) + ' "$@"\n')
        os.chmod(os.path.join(shim, "ssh"), 0o755)
        bridge_env = dict(os.environ, PATH=shim + ":" + os.environ["PATH"])
    try:
        t0 = time.monotonic()
        out = ssh(a.host, REMOTE_SETUP.format(**fmt))
        kv = dict(line.split("=", 1) for line in out.splitlines() if "=" in line and line.split("=", 1)[0].isupper())
        remote_dir, remote_sock = kv["DIR"], kv["SOCK"]
        ws = json.loads(kv["WSJSON"])["result"]
        pane_id = ws["root_pane"]["pane_id"]
        record("remote disposable server", True,
               f"{remote_dir} in {time.monotonic() - t0:.1f}s; socket dir: {kv.get('SOCKDIR', '?').strip()}")
        ssh(a.host, REMOTE_RUN.format(dir=shlex.quote(remote_dir), pane=shlex.quote(pane_id), **fmt))

        # 1. Control plane over ssh -L unix socket forwarding
        t0 = time.monotonic()
        fwd = subprocess.Popen(["ssh", *SSH_OPTS, "-N", "-o", "ExitOnForwardFailure=yes",
                                "-o", "StreamLocalBindUnlink=yes", "-L", f"{local_sock}:{remote_sock}",
                                "-L", f"{local_client_sock}:{remote_sock[:-len('.sock')]}-client.sock", a.host],
                               stdin=subprocess.DEVNULL, stderr=subprocess.PIPE)
        ok = False
        while fwd.poll() is None and time.monotonic() - t0 < 60:  # socket file appears before the link is ready
            try:
                rpc(local_sock, "session.snapshot")
                ok = True
                break
            except (OSError, ValueError):
                time.sleep(0.2)
        record("ssh -L unix socket forward", ok,
               f"up in {time.monotonic() - t0:.1f}s" if ok else (fwd.stderr.read() or b"").decode())
        if not ok:
            return 1

        res, dt = rpc(local_sock, "session.snapshot")
        snap = res.get("snapshot", res)  # same unwrapping as SessionBackend.fetchSnapshot
        panes = snap.get("panes", [])
        term = next((p["terminal_id"] for p in panes if p.get("pane_id") == pane_id), None)
        if term is None:
            record("session.snapshot via forward", False, f"pane {pane_id} not found; keys {list(res)}")
            return 1
        record("session.snapshot via forward", True,
               f"{len(snap.get('workspaces', []))} ws / {len(snap.get('tabs', []))} tabs / {len(panes)} panes, {dt * 1000:.0f} ms")
        lat = [rpc(local_sock, "session.snapshot")[1] * 1000 for _ in range(5)]
        record("snapshot latency (5 calls)", True, f"min {min(lat):.0f} / max {max(lat):.0f} ms")

        created, dt = rpc(local_sock, "tab.create", {"workspace_id": ws["workspace"]["workspace_id"], "focus": False})
        new_tab = (created.get("tab") or {}).get("tab_id")
        res2, _ = rpc(local_sock, "session.snapshot")
        snap2 = res2.get("snapshot", res2)
        visible = any(t.get("tab_id") == new_tab for t in snap2.get("tabs", []))
        record("tab.create via forward", bool(new_tab) and visible, f"tab_id={new_tab}, visible={visible}, {dt * 1000:.0f} ms")

        # 2. Terminal stream via the bridge, repeated detach/reattach
        if a.stream_via_forward:
            BRIDGE_TARGET[:] = ["--socket", local_sock, "--herdr-bin", a.local_herdr]
        else:
            BRIDGE_TARGET[:] = ["--ssh", a.host, "--socket", remote_sock, "--herdr-bin", a.remote_herdr]
        print(f"INFO  bridge target: {' '.join(BRIDGE_TARGET)}", flush=True)
        seen: list[list[tuple[int, int]]] = []
        for i in range(3):
            code, data, err, first = run_bridge(a.bridge, term, a.attach_seconds, env=bridge_env)
            tk = ticks(data)
            seen.append(tk)
            record(f"bridge attach #{i + 1}", code == 0 and bool(tk),
                   f"exit {code}, {len(data)} bytes, first byte {first:.1f}s, ticks {tk[:1]}..{tk[-1:]}"
                   + (f", stderr {err.strip()[:200]}" if code != 0 else ""))
        pids = {pid for tk in seen for _, pid in tk}
        firsts = [tk[-1][0] for tk in seen if tk]
        record("remote process survives detach", len(pids) == 1 and firsts == sorted(firsts),
               f"pids {sorted(pids)}, last tick per attach {firsts}")

        # 3. Ownership conflict: hold one controller, start a second
        holder = subprocess.Popen([a.bridge, "--pane", term, *BRIDGE_TARGET],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  env=bridge_env)
        os.set_blocking(holder.stdout.fileno(), False)
        t0 = time.monotonic()
        while time.monotonic() - t0 < a.attach_seconds:  # wait until the holder is really attached
            try:
                if holder.stdout.read():
                    break
            except BlockingIOError:
                pass
            time.sleep(0.1)
        code, _, err, _ = run_bridge(a.bridge, term, a.attach_seconds, env=bridge_env)
        holder.send_signal(signal.SIGTERM)
        hcode = holder.wait(timeout=15)
        record("second controller conflict", code == 10, f"second exit {code}, holder exit {hcode}")
        code, data, _, _ = run_bridge(a.bridge, term, a.attach_seconds, env=bridge_env)
        record("lock released after holder SIGTERM", code == 0 and bool(ticks(data)), f"exit {code}")
    except Exception as e:  # noqa: BLE001 - report any probe failure, then clean up
        record("probe", False, f"{type(e).__name__}: {e}")
    finally:
        if fwd and fwd.poll() is None:
            fwd.terminate()
            fwd.wait(timeout=10)
        if remote_dir:
            out = ssh(a.host, REMOTE_CLEANUP.format(dir=shlex.quote(remote_dir), **fmt)).strip()
            record("remote cleanup", out == "CLEAN", out)
        if master and master.poll() is None:
            master.terminate()
            master.wait(timeout=10)
        shutil.rmtree(local_dir, ignore_errors=True)

    failed = [r for r in results if not r[1]]
    print(f"{len(results) - len(failed)}/{len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
