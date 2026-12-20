#!/usr/bin/env python3
"""
Disposable, isolated probe for Herdr 0.9.5 local attach, TUI restoration,
exclusive ownership, activity/seen-state contract, and stream protocol.

Safety:
- Runs strictly inside a temporary directory with env -i and isolated
  HOME, XDG_CONFIG_HOME, XDG_STATE_HOME, XDG_RUNTIME_DIR, HERDR_HOME,
  HERDR_CONFIG_PATH, and --session regroup-spike-iso.
- Never inspects, attaches to, modifies, or stops live user Herdr sessions.
"""

from __future__ import annotations

import base64
import fcntl
import json
import os
import pty
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from typing import Any

HERDR = "/Users/yfhe/.local/bin/herdr"
SESSION = "rs1"


def set_winsize(fd: int, rows: int, cols: int) -> None:
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def read_for(fd: int, secs: float = 0.5, stop_on: bytes | None = None) -> bytes:
    out = bytearray()
    end = time.time() + secs
    while time.time() < end:
        timeout = max(0.01, min(0.05, end - time.time()))
        r, _, _ = select.select([fd], [], [], timeout)
        if r:
            try:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                out.extend(chunk)
                if stop_on and stop_on in out:
                    break
            except OSError:
                break
    return bytes(out)


def spawn_pty_cmd(cmd: list[str], env: dict[str, str], rows: int = 24, cols: int = 80):
    master, slave = pty.openpty()
    set_winsize(master, rows, cols)
    proc = subprocess.Popen(
        cmd,
        env=env,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave)
    return proc, master


def wait_exit(proc: subprocess.Popen, timeout: float = 2.0) -> int | None:
    try:
        return proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        return None


def close_pty(proc: subprocess.Popen, master: int) -> int:
    rc = proc.poll()
    if rc is None:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        rc = wait_exit(proc, 2.0)
    if rc is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        rc = wait_exit(proc, 2.0)
    try:
        os.close(master)
    except OSError:
        pass
    return rc if rc is not None else -999


def strip_ansi(data: bytes) -> str:
    import re
    s = data.decode("utf-8", errors="replace")
    # Remove CSI, OSC, DCS, single escapes
    s = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", s)
    s = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", s)
    s = re.sub(r"\x1b[@-Z\\-_]", "", s)
    return s


TUI_SCRIPT = r'''
import json, os, select, signal, sys, termios, time, tty

state_path = sys.argv[1]
pid = os.getpid()
tick = 0
sigwinch_count = 0
sizes = []
keys = []

def get_size():
    s = os.get_terminal_size()
    return [s.rows if hasattr(s, "rows") else s.lines, s.columns]

def record():
    cur = get_size()
    with open(state_path, "w") as f:
        json.dump({
            "pid": pid,
            "tick": tick,
            "sigwinch_count": sigwinch_count,
            "current_size": cur,
            "sizes": sizes,
            "keys": keys,
        }, f)

def draw():
    rows, cols = get_size()
    buf = []
    buf.append("\x1b[2J\x1b[H")
    buf.append(f"\x1b[1;1H+{'-' * max(1, cols - 2)}+")
    buf.append(f"\x1b[2;1H| TUI_MARKER pid={pid} size={cols}x{rows} tick={tick} winch={sigwinch_count} |")
    buf.append(f"\x1b[3;1H| keys={''.join(keys)} |")
    buf.append(f"\x1b[4;1H+{'-' * max(1, cols - 2)}+")
    buf.append(f"\x1b[{rows};1HBOTTOM_ROW_{cols}x{rows}_PID_{pid}")
    sys.stdout.write("".join(buf))
    sys.stdout.flush()

def on_winch(signum, frame):
    global sigwinch_count
    sigwinch_count += 1
    sizes.append(get_size())
    record()
    draw()

# 1. Print 200 scrollback lines on primary screen
for i in range(1, 201):
    print(f"SCROLL_LINE_{i:03d}")
sys.stdout.flush()
time.sleep(0.1)

# 2. Enter alternate screen
sys.stdout.write("\x1b[?1049h\x1b[?25l")
sys.stdout.flush()
sizes.append(get_size())
signal.signal(signal.SIGWINCH, on_winch)

fd = sys.stdin.fileno()
old_attrs = termios.tcgetattr(fd)
try:
    tty.setraw(fd)
    record()
    draw()
    while True:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            ch = os.read(fd, 32)
            if not ch:
                break
            text = ch.decode("utf-8", errors="replace")
            if text == "q":
                keys.append("q")
                record()
                break
            keys.append(repr(text)[1:-1])
            record()
            draw()
        else:
            tick += 1
            record()
            draw()
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, old_attrs)
    sys.stdout.write("\x1b[?25h\x1b[?1049l")
    sys.stdout.flush()
    print(f"TUI_EXITED_CLEANLY pid={pid} tick={tick}")
    sys.stdout.flush()
'''


def main() -> int:
    results: dict[str, Any] = {}
    sandbox = tempfile.mkdtemp(prefix="hs-", dir="/tmp")
    for d in ["home", "config", "state", "run", "herdr-home"]:
        os.makedirs(os.path.join(sandbox, d), exist_ok=True)
    cfg = os.path.join(sandbox, "config", "config.toml")
    with open(cfg, "w") as f:
        f.write(
            "onboarding = false\n"
            "[update]\nversion_check = false\nmanifest_check = false\n"
            "[ui.sound]\nenabled = false\n"
        )

    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/Users/yfhe/.local/bin",
        "HOME": os.path.join(sandbox, "home"),
        "TERM": "xterm-256color",
        "SHELL": "/bin/zsh",
        "XDG_CONFIG_HOME": os.path.join(sandbox, "config"),
        "XDG_STATE_HOME": os.path.join(sandbox, "state"),
        "XDG_RUNTIME_DIR": os.path.join(sandbox, "run"),
        "HERDR_HOME": os.path.join(sandbox, "herdr-home"),
        "HERDR_CONFIG_PATH": cfg,
        "HERDR_LOG": os.path.join(sandbox, "state", "herdr.log"),
    }

    def cli(*args: str, timeout: float = 10.0) -> tuple[int, str, str]:
        r = subprocess.run(
            [HERDR, "--session", SESSION, *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return r.returncode, r.stdout, r.stderr

    def cli_json(*args: str) -> dict[str, Any]:
        rc, out, err = cli(*args)
        if rc != 0:
            raise RuntimeError(f"CLI failed ({rc}) {args}: stdout={out!r} stderr={err!r}")
        if not out.strip():
            return {}
        return json.loads(out)

    tui_path = os.path.join(sandbox, "tui_app.py")
    tui_state_path = os.path.join(sandbox, "tui_state.json")
    with open(tui_path, "w") as f:
        f.write(TUI_SCRIPT)

    sock_path = os.path.join(
        sandbox, "config", "herdr", "sessions", SESSION, "herdr.sock"
    )

    srv = subprocess.Popen(
        [HERDR, "--session", SESSION, "server"],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    try:
        # Wait for socket
        for _ in range(50):
            if os.path.exists(sock_path):
                break
            time.sleep(0.1)
        assert os.path.exists(sock_path), (
            f"socket not created at {sock_path} (len={len(sock_path)}), "
            f"srv_poll={srv.poll()}, stderr={srv.stderr.read() if srv.poll() is not None else 'running'}"
        )
        status = cli_json("status", "--json")
        results["isolation"] = {
            "sandbox_dir": sandbox,
            "socket_path": sock_path,
            "socket_inside_sandbox": sock_path.startswith(sandbox),
            "client_version": status["client"]["version"],
            "client_protocol": status["client"]["protocol"],
            "server_capabilities": status["server"]["capabilities"],
            "server_socket": status["server"]["socket"],
        }

        # ------------------------------------------------------------
        # 1. Create workspace, inspect IDs & non-reuse on close
        # ------------------------------------------------------------
        ws = cli_json("workspace", "create", "--label", "spike-ws")["result"]
        pane1 = ws["root_pane"]
        pid1 = pane1["pane_id"]
        tid1 = pane1["terminal_id"]

        split = cli_json("pane", "split", pid1, "--direction", "right")["result"]
        pane2 = split["pane"]
        pid2 = pane2["pane_id"]
        tid2 = pane2["terminal_id"]
        cli_json("pane", "close", pid2)
        split2 = cli_json("pane", "split", pid1, "--direction", "right")["result"]
        pane3 = split2["pane"]
        results["ids"] = {
            "workspace_id": ws["workspace"]["workspace_id"],
            "tab_id": ws["tab"]["tab_id"],
            "pane1": {"pane_id": pid1, "terminal_id": tid1},
            "closed_pane2": {"pane_id": pid2, "terminal_id": tid2},
            "new_pane3": {"pane_id": pane3["pane_id"], "terminal_id": pane3["terminal_id"]},
            "pane_id_reused": pane3["pane_id"] == pid2,
            "terminal_id_reused": pane3["terminal_id"] == tid2,
        }

        # ------------------------------------------------------------
        # 2. Direct `terminal attach` semantics & error/exit codes
        # ------------------------------------------------------------
        attach_errs = {}
        for name, target in [("pane_id", pid1), ("nonexistent", "term_deadbeef0000")]:
            p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", target], env)
            data = read_for(m, 0.5)
            rc = wait_exit(p, 1.5)
            if rc is None:
                rc = close_pty(p, m)
            else:
                os.close(m)
            attach_errs[name] = {
                "exit_code": rc,
                "output_clean": strip_ansi(data).strip()[:300],
            }

        # Prefix double-tap and detach key
        p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        init_raw = read_for(m, 0.5)
        uses_alt_screen = b"\x1b[?1049h" in init_raw
        uses_sync_output = b"\x1b[?2026h" in init_raw
        os.write(m, b"\x02q")
        after_detach = read_for(m, 0.6)
        detach_rc = wait_exit(p, 1.5)
        os.close(m)

        # SIGTERM detach exit code
        p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        read_for(m, 0.4)
        os.kill(p.pid, signal.SIGTERM)
        sigterm_rc = wait_exit(p, 1.5)
        os.close(m)

        # SIGHUP (closing PTY master)
        p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        read_for(m, 0.4)
        os.close(m)
        sighup_rc = wait_exit(p, 2.0)
        sighup_stayed_alive = sighup_rc is None

        # Measure whether the server releases the lock after abrupt PTY close while client wasn't SIGTERM'd
        p_after_hup, m_after_hup = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        after_hup_data = read_for(m_after_hup, 0.4)
        after_hup_rc = wait_exit(p_after_hup, 0.8)
        if after_hup_rc is None:
            os.write(m_after_hup, b"\x02q")
            read_for(m_after_hup, 0.2)
            after_hup_rc = wait_exit(p_after_hup, 1.0)
            reattach_immediately_after_hup_ok = True
        else:
            reattach_immediately_after_hup_ok = False
        os.close(m_after_hup)

        # Clean up hung client if still alive
        if p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            wait_exit(p, 1.5)
        time.sleep(0.2)

        # Verify flag ordering quirk: `--takeover <tid>` vs `<tid> --takeover`
        p_ord, m_ord = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", "--takeover", tid1], env, 24, 80)
        ord_data = read_for(m_ord, 0.4)
        ord_rc = wait_exit(p_ord, 1.0)
        if ord_rc is None:
            ord_rc = close_pty(p_ord, m_ord)
        else:
            os.close(m_ord)

        # Test clean reattach after SIGTERM cleanup
        p_clean, m_clean = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1, "--takeover"], env, 24, 80)
        read_for(m_clean, 0.4)
        if p_clean.poll() is None:
            os.write(m_clean, b"\x02q")
            read_for(m_clean, 0.2)
        wait_exit(p_clean, 1.5)
        os.close(m_clean)

        # Pane still alive after all those detaches?
        pinfo = cli_json("pane", "process-info", "--pane", pid1)["result"]
        results["attach_basics"] = {
            "error_cases": attach_errs,
            "outer_alt_screen_1049h": uses_alt_screen,
            "outer_sync_output_2026h": uses_sync_output,
            "init_bytes_len": len(init_raw),
            "ctrl_b_q_exit_code": detach_rc,
            "ctrl_b_q_restores_alt_screen_1049l": b"\x1b[?1049l" in after_detach,
            "sigterm_exit_code": sigterm_rc,
            "pty_close_exit_code": sighup_rc,
            "pty_close_stayed_alive_2s": sighup_stayed_alive,
            "reattach_immediately_after_hup_ok": reattach_immediately_after_hup_ok,
            "reattach_after_hup_msg": strip_ansi(after_hup_data).strip()[:300],
            "reattach_after_hup_exit_code": after_hup_rc,
            "flag_before_positional_takeover": {
                "exit_code": ord_rc,
                "output": strip_ansi(ord_data).strip()[:200],
            },
            "pane_shell_process_info_after_detaches": pinfo.get("process_info", pinfo),
        }

        # ------------------------------------------------------------
        # 3. Running TUI restoration, resize, rapid detach+reattach, scrollback
        # ------------------------------------------------------------
        cli_json("pane", "run", pid1, f"python3 {tui_path} {tui_state_path}")
        for _ in range(40):
            if os.path.exists(tui_state_path):
                break
            time.sleep(0.1)
        assert os.path.exists(tui_state_path), "TUI state file was not created"
        time.sleep(0.4)
        with open(tui_state_path) as f:
            state0 = json.load(f)

        # Initial attach at 80x24
        p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        raw_80x24 = read_for(m, 0.6)
        clean_80x24 = strip_ansi(raw_80x24)
        time.sleep(0.2)
        with open(tui_state_path) as f:
            state_80x24 = json.load(f)

        # Resize to 120x36 live
        set_winsize(m, 36, 120)
        os.kill(p.pid, signal.SIGWINCH)
        raw_120x36 = read_for(m, 0.7)
        clean_120x36 = strip_ansi(raw_120x36)
        with open(tui_state_path) as f:
            state_120x36 = json.load(f)

        # Detach via ctrl+b q
        if p.poll() is not None:
            print(f"DEBUG attach exited before detach! rc={p.poll()} raw_80={strip_ansi(raw_80x24)[:200]!r} raw_120={strip_ansi(raw_120x36)[:200]!r}", file=sys.stderr)
        else:
            os.write(m, b"\x02q")
            read_for(m, 0.3)
        rc_first = wait_exit(p, 1.5)
        os.close(m)

        # Rapid detach/reattach 5 cycles with varying sizes
        cycle_sizes = [(30, 100), (20, 70), (40, 132), (24, 80), (35, 110)]
        cycles = []
        for idx, (rows, cols) in enumerate(cycle_sizes, 1):
            t0 = time.time()
            cp, cm = spawn_pty_cmd(
                [HERDR, "--session", SESSION, "terminal", "attach", tid1], env, rows, cols
            )
            cdata = read_for(cm, 0.5)
            cclean = strip_ansi(cdata)
            with open(tui_state_path) as f:
                cst = json.load(f)
            # Send a key during cycle 3 to verify input works immediately after reattach
            key_sent = None
            if idx == 3:
                key_sent = "X"
                os.write(cm, b"X")
                read_for(cm, 0.4)
                with open(tui_state_path) as f:
                    cst = json.load(f)
            os.write(cm, b"\x02q")
            read_for(cm, 0.25)
            crc = wait_exit(cp, 1.5)
            os.close(cm)
            cycles.append({
                "cycle": idx,
                "requested_size": f"{cols}x{rows}",
                "tui_pid": cst["pid"],
                "same_pid": cst["pid"] == state0["pid"],
                "tui_size": cst["current_size"],
                "tui_marker_rendered": f"TUI_MARKER pid={state0['pid']}" in cclean,
                "bottom_row_rendered": f"BOTTOM_ROW_{cols}x{rows}_PID_{state0['pid']}" in cclean,
                "tick": cst["tick"],
                "sigwinch_count": cst["sigwinch_count"],
                "key_sent": key_sent,
                "keys_seen": cst["keys"],
                "detach_rc": crc,
                "elapsed_ms": round((time.time() - t0) * 1000),
            })
            time.sleep(0.08)

        # Check scrollback via pane read while in alt-screen (returns plain text)
        _, alt_text, _ = cli("pane", "read", pid1, "--source", "recent-unwrapped", "--lines", "250")

        # Now attach, press 'q' to exit TUI cleanly, check scrollback + outer stream
        p, m = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        read_for(m, 0.4)
        os.write(m, b"q")
        after_q = read_for(m, 0.6)
        still_attached = p.poll() is None
        os.write(m, b"\x02q")
        read_for(m, 0.25)
        wait_exit(p, 1.5)
        os.close(m)

        time.sleep(0.2)
        _, after_text, _ = cli("pane", "read", pid1, "--source", "recent-unwrapped", "--lines", "250")

        results["tui_restoration"] = {
            "initial_tui_state": state0,
            "attach_80x24_marker_ok": f"TUI_MARKER pid={state0['pid']}" in clean_80x24,
            "attach_80x24_tui_size": state_80x24["current_size"],
            "resize_120x36_tui_size": state_120x36["current_size"],
            "resize_120x36_sigwinch_delta": state_120x36["sigwinch_count"] - state_80x24["sigwinch_count"],
            "resize_120x36_bottom_rendered": f"BOTTOM_ROW_120x36_PID_{state0['pid']}" in clean_120x36,
            "first_detach_rc": rc_first,
            "rapid_cycles": cycles,
            "all_same_pid": all(c["same_pid"] for c in cycles),
            "tick_strictly_increasing": cycles[-1]["tick"] > state0["tick"],
            "pane_read_while_alt_has_scroll_001": "SCROLL_LINE_001" in alt_text,
            "pane_read_while_alt_has_scroll_200": "SCROLL_LINE_200" in alt_text,
            "attach_stays_open_when_tui_exits_to_shell": still_attached,
            "pane_read_after_exit_has_scroll_001": "SCROLL_LINE_001" in after_text,
            "pane_read_after_exit_has_scroll_200": "SCROLL_LINE_200" in after_text,
            "pane_read_after_exit_has_clean_exit": "TUI_EXITED_CLEANLY" in after_text,
            "outer_after_q_contains_scroll_001": "SCROLL_LINE_001" in strip_ansi(after_q),
        }

        # ------------------------------------------------------------
        # 4. Exclusive ownership / dual-attach / observe / control
        # ------------------------------------------------------------
        pa, ma = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        read_for(ma, 0.5)

        # Client B without --takeover
        pb, mb = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", tid1], env, 24, 80)
        b_data = read_for(mb, 0.6)
        b_rc = wait_exit(pb, 1.5)
        if b_rc is None:
            b_rc = close_pty(pb, mb)
        else:
            os.close(mb)
        a_alive_after_b = pa.poll() is None

        # Concurrent `terminal session observe` while A is attached
        p_obs = subprocess.Popen(
            [HERDR, "--session", SESSION, "terminal", "session", "observe", tid1],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        time.sleep(0.5)
        obs_alive_with_a = p_obs.poll() is None
        a_alive_after_obs = pa.poll() is None
        p_obs.terminate()
        obs_out, obs_err = p_obs.communicate(timeout=3)

        # Concurrent `terminal session control` WITHOUT --takeover while A is attached
        p_ctl = subprocess.Popen(
            [HERDR, "--session", SESSION, "terminal", "session", "control", tid1],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        time.sleep(0.5)
        ctl_rc = p_ctl.poll()
        if ctl_rc is None:
            p_ctl.terminate()
        ctl_out, ctl_err = p_ctl.communicate(timeout=3)
        a_alive_after_ctl = pa.poll() is None

        # Client C WITH --takeover while A is attached (positional BEFORE flag!)
        pc, mc = spawn_pty_cmd(
            [HERDR, "--session", SESSION, "terminal", "attach", tid1, "--takeover"], env, 24, 80
        )
        c_data = read_for(mc, 0.6)
        a_data_after_c = read_for(ma, 0.6)
        a_rc_after_c = wait_exit(pa, 2.0)
        c_alive = pc.poll() is None
        close_pty(pa, ma)
        close_pty(pc, mc)

        # Test `terminal session control` NDJSON input/error schema
        p_ctl2 = subprocess.Popen(
            [HERDR, "--session", SESSION, "terminal", "session", "control", tid1, "--cols", "90", "--rows", "28"],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        time.sleep(0.4)
        p_ctl2.stdin.write('{"invalid":"msg"}\n')
        p_ctl2.stdin.flush()
        time.sleep(0.4)
        p_ctl2.terminate()
        ctl2_out, ctl2_err = p_ctl2.communicate(timeout=3)
        obs_first_line = obs_out.decode("utf-8", errors="replace").splitlines()[0] if obs_out else ""
        try:
            obs_sample = json.loads(obs_first_line)
            obs_decoded_preview = base64.b64decode(obs_sample.get("bytes", "")).decode("utf-8", errors="replace")[:120]
            obs_keys = sorted(obs_sample.keys())
        except Exception as e:
            obs_keys = [f"parse_error: {e}"]
            obs_decoded_preview = obs_first_line[:120]

        results["ownership"] = {
            "second_attach_no_takeover": {
                "exit_code": b_rc,
                "message": strip_ansi(b_data).strip()[:300],
                "client_a_still_alive": a_alive_after_b,
            },
            "observe_concurrent_with_attach": {
                "observe_stayed_alive": obs_alive_with_a,
                "client_a_still_alive": a_alive_after_obs,
                "stderr": obs_err.decode("utf-8", errors="replace").strip()[:200],
                "ndjson_keys": obs_keys,
                "decoded_preview": repr(obs_decoded_preview),
            },
            "control_no_takeover_concurrent_with_attach": {
                "exit_code": ctl_rc,
                "stderr": ctl_err.decode("utf-8", errors="replace").strip()[:300],
                "client_a_still_alive": a_alive_after_ctl,
            },
            "third_attach_with_takeover": {
                "client_a_exit_code": a_rc_after_c,
                "client_a_message": strip_ansi(a_data_after_c).strip()[:300],
                "client_c_alive": c_alive,
                "client_c_bytes": len(c_data),
            },
            "control_invalid_stdin_test": {
                "stderr": ctl2_err.strip()[:300],
                "stdout_lines": len(ctl2_out.splitlines()),
            },
        }

        # ------------------------------------------------------------
        # 5. Activity / status contract, events.subscribe, seen state
        # ------------------------------------------------------------
        # Create a SECOND pane (unfocused!) to test seen-state accurately
        unfocus_tab = cli_json("tab", "create", "--workspace", ws["workspace"]["workspace_id"], "--label", "bg-tab")["result"]
        bg_pid = unfocus_tab["root_pane"]["pane_id"]
        bg_tid = unfocus_tab["root_pane"]["terminal_id"]
        # Focus pane1's tab so bg_pid is definitely NOT focused, and let zsh settle
        cli_json("tab", "focus", ws["tab"]["tab_id"])
        time.sleep(0.5)

        # Subscribe to live events over Unix domain socket
        events: list[dict[str, Any]] = []
        ev_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        ev_sock.connect(sock_path)
        ev_sock.sendall((json.dumps({
            "id": "sub1",
            "method": "events.subscribe",
            "params": {
                "subscriptions": [
                    {"type": "pane.agent_status_changed", "pane_id": bg_pid},
                    {"type": "pane.agent_detected"},
                ]
            },
        }) + "\n").encode())
        ev_stop = threading.Event()

        def ev_reader():
            buf = b""
            ev_sock.settimeout(0.2)
            while not ev_stop.is_set():
                try:
                    chunk = ev_sock.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        try:
                            events.append(json.loads(line.decode("utf-8", errors="replace")))
                        except Exception:
                            pass
                except socket.timeout:
                    continue
                except OSError:
                    break

        t_ev = threading.Thread(target=ev_reader, daemon=True)
        t_ev.start()
        time.sleep(0.2)

        def get_agent_info(pane_id: str) -> dict[str, Any]:
            d = cli_json("agent", "get", pane_id)
            return d["result"]

        def get_pane_info(pane_id: str) -> dict[str, Any]:
            d = cli_json("pane", "get", pane_id)
            return d["result"]

        trace = []
        def snap_state(step: str):
            p = get_pane_info(bg_pid)
            p_inner = p.get("pane", p)
            a_rc, a_out, a_err = cli("agent", "get", bg_pid)
            a_info = json.loads(a_out)["result"].get("agent") if a_rc == 0 else {"error": a_err.strip()}
            trace.append({
                "step": step,
                "pane_focused": p_inner.get("focused"),
                "pane_agent_status": p_inner.get("agent_status"),
                "pane_agent": p_inner.get("agent"),
                "agent_status": a_info.get("agent_status") if isinstance(a_info, dict) else None,
                "completion_seq": a_info.get("completion_seq") if isinstance(a_info, dict) else None,
                "state_change_seq": a_info.get("state_change_seq") if isinstance(a_info, dict) else None,
                "revision": a_info.get("revision") if isinstance(a_info, dict) else None,
            })

        snap_state("initial_no_agent")
        cli_json("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "working", "--message", "running test", "--seq", "1")
        snap_state("after_working_seq1")
        cli_json("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "blocked", "--message", "needs approval", "--seq", "2")
        snap_state("after_blocked_seq2")
        cli_json("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "working", "--seq", "3")
        snap_state("after_working_seq3")
        cli_json("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "idle", "--seq", "4")
        snap_state("after_idle_from_working_unfocused")

        # Stale seq test (--seq 2 < 4)
        stale_rc, stale_out, stale_err = cli("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "working", "--seq", "2")
        snap_state("after_stale_seq2")

        # Does `terminal attach` to bg_tid clear `done` -> `idle`?
        pa_bg, ma_bg = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", bg_tid], env, 24, 80)
        read_for(ma_bg, 0.4)
        os.write(ma_bg, b"\x02q")
        read_for(ma_bg, 0.25)
        wait_exit(pa_bg, 1.5)
        os.close(ma_bg)
        snap_state("after_terminal_attach_detach")

        # Now explicitly focus bg_pid's tab
        cli_json("tab", "focus", unfocus_tab["tab"]["tab_id"])
        time.sleep(0.1)
        snap_state("after_explicit_pane_focus")

        # Report unknown
        cli_json("pane", "report-agent", bg_pid, "--source", "spike", "--agent", "custom", "--state", "unknown", "--seq", "5")
        snap_state("after_unknown_seq5")

        # Release agent
        cli_json("pane", "release-agent", bg_pid, "--source", "spike", "--agent", "custom")
        snap_state("after_release_agent")

        # Report working on pane1, inspect full raw JSON of `agent get`
        cli_json("pane", "report-agent", pid1, "--source", "spike", "--agent", "custom", "--state", "working", "--message", "hi", "--seq", "1")
        sample_agent_json = cli_json("agent", "get", pid1)["result"]

        # Wait briefly for events, then inspect
        time.sleep(0.2)
        ev_stop.set()
        t_ev.join(timeout=1.0)
        ev_sock.close()

        status_events = [
            e for e in events
            if e.get("event") in ("pane.agent_status_changed", "pane_agent_detected")
        ]
        results["activity"] = {
            "transitions": trace,
            "stale_seq_result": {
                "exit_code": stale_rc,
                "stdout": stale_out.strip()[:300],
                "stderr": stale_err.strip()[:300],
            },
            "sample_agent_get": sample_agent_json,
            "total_events_received": len(events),
            "sample_status_event": status_events[0] if status_events else (events[1] if len(events) > 1 else None),
            "event_kinds_seen": sorted({
                e.get("event", "ack") for e in events
            }),
        }

        # ------------------------------------------------------------
        # 6. Detach/terminate semantics: pane close while attached
        # ------------------------------------------------------------
        p_close, m_close = spawn_pty_cmd([HERDR, "--session", SESSION, "terminal", "attach", bg_tid], env, 24, 80)
        read_for(m_close, 0.4)
        cli_json("pane", "close", bg_pid)
        close_data = read_for(m_close, 0.6)
        close_rc = wait_exit(p_close, 2.0)
        if close_rc is None:
            close_rc = close_pty(p_close, m_close)
        else:
            os.close(m_close)
        results["pane_close_while_attached"] = {
            "exit_code": close_rc,
            "message": strip_ansi(close_data).strip()[:300],
        }

    finally:
        # Stop isolated server cleanly
        try:
            cli("server", "stop", timeout=5.0)
        except Exception:
            pass
        if srv.poll() is None:
            try:
                srv.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                srv.kill()
                srv.wait(timeout=2.0)
        shutil.rmtree(sandbox, ignore_errors=True)

    print(json.dumps(results, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
