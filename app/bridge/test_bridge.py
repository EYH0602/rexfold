#!/usr/bin/env python3
"""
Isolated end-to-end tests for app/bridge/.build/regroup-herdr-bridge.

Safety:
- Runs strictly inside a disposable /tmp/hb-test-* sandbox with env -i.
- Never inspects, attaches to, modifies, or stops live user Herdr sessions.
"""

from __future__ import annotations

import fcntl
import json
import os
import pty
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time

HERDR = "/Users/yfhe/.local/bin/herdr"
BRIDGE = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), ".build", "regroup-herdr-bridge"
)
SESSION = "bt1"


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


def spawn_bridge_pty(args: list[str], env: dict[str, str], rows: int = 24, cols: int = 80):
    master, slave = pty.openpty()
    set_winsize(master, rows, cols)
    # Keep stderr on a separate pipe so we can verify exact JSON error lines.
    proc = subprocess.Popen(
        [BRIDGE, *args],
        env=env,
        stdin=slave,
        stdout=slave,
        stderr=subprocess.PIPE,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave)
    return proc, master


def parse_err_json(raw: bytes) -> dict:
    text = raw.decode("utf-8", errors="replace").strip()
    assert text, "expected JSON error on stderr, got empty"
    lines = [l for l in text.splitlines() if l.strip()]
    return json.loads(lines[-1])


def test_arg_errors() -> None:
    for label, args in [
        ("missing --pane", []),
        ("unknown flag", ["--pane", "w1:p1", "--bogus"]),
        ("mutually exclusive", ["--pane", "w1:p1", "--takeover", "--observe"]),
        ("missing herdr bin", ["--pane", "w1:p1", "--herdr-bin", "/nonexistent/herdr-xyz"]),
    ]:
        r = subprocess.run([BRIDGE, *args], capture_output=True, text=True, timeout=5)
        assert r.returncode == 13, f"{label}: expected rc=13, got {r.returncode} stderr={r.stderr!r}"
        err = json.loads(r.stderr.strip())
        assert err["code"] == 13, f"{label}: expected code=13, got {err}"
    print("PASS: arg/protocol validation (exit 13)")


def main() -> int:
    assert os.path.exists(BRIDGE), f"bridge binary missing at {BRIDGE}"
    test_arg_errors()

    sandbox = tempfile.mkdtemp(prefix="hb-test-", dir="/tmp")
    for d in ["home", "config", "state", "run", "herdr-home"]:
        os.makedirs(os.path.join(sandbox, d), exist_ok=True)
    cfg = os.path.join(sandbox, "config", "config.toml")
    with open(cfg, "w") as f:
        f.write(
            "onboarding = false\n"
            "[update]\nversion_check = false\nmanifest_check = false\n"
            "[ui.sound]\nenabled = false\n"
        )

    srv_env = {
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
    bridge_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/Users/yfhe/.local/bin",
        "HOME": os.path.join(sandbox, "home"),
        "TERM": "xterm-256color",
    }
    sock_path = os.path.join(sandbox, "config", "herdr", "sessions", SESSION, "herdr.sock")

    srv = subprocess.Popen(
        [HERDR, "--session", SESSION, "server"],
        env=srv_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    try:
        for _ in range(50):
            if os.path.exists(sock_path):
                break
            time.sleep(0.1)
        assert os.path.exists(sock_path), f"socket missing at {sock_path}"

        ws = json.loads(
            subprocess.check_output(
                [HERDR, "--session", SESSION, "workspace", "create", "--label", "btest"],
                env=srv_env,
                text=True,
            )
        )["result"]
        pid1 = ws["root_pane"]["pane_id"]
        tid1 = ws["root_pane"]["terminal_id"]
        tab2 = json.loads(
            subprocess.check_output(
                [HERDR, "--session", SESSION, "tab", "create", "--workspace", ws["workspace"]["workspace_id"], "--label", "t2"],
                env=srv_env,
                text=True,
            )
        )["result"]
        pid2 = tab2["root_pane"]["pane_id"]
        tid2 = tab2["root_pane"]["terminal_id"]
        time.sleep(0.4)

        # 1. Raw I/O roundtrip + SIGTERM clean release (no leaked lock)
        p, m = spawn_bridge_pty(["--pane", pid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(m, 0.4)
        os.write(m, b"echo BRIDGE_IO_OK_99\r")
        out = read_for(m, 0.8, stop_on=b"BRIDGE_IO_OK_99")
        assert b"BRIDGE_IO_OK_99" in out, f"missing roundtrip output: {out[:300]!r}"
        os.kill(p.pid, signal.SIGTERM)
        rc = p.wait(timeout=3)
        stderr = p.stderr.read()
        os.close(m)
        assert rc == 0, f"expected clean SIGTERM exit 0, got {rc} stderr={stderr!r}"
        print("PASS: raw I/O roundtrip + clean SIGTERM release (exit 0)")

        # 2. Verify lock was cleanly released (no --takeover needed!)
        p, m = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(m, 0.35)
        assert p.poll() is None, f"reattach after SIGTERM failed early: rc={p.poll()} stderr={p.stderr.read()!r}"
        os.kill(p.pid, signal.SIGTERM)
        assert p.wait(timeout=3) == 0
        os.close(m)
        print("PASS: no leaked lock after SIGTERM")

        # 3. Conflict exit code 10 (without --takeover) + --observe concurrent + --takeover eviction
        pa, ma = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(ma, 0.35)

        pb, mb = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        pb_rc = pb.wait(timeout=3)
        pb_err = parse_err_json(pb.stderr.read())
        os.close(mb)
        assert pb_rc == 10 and pb_err["code"] == 10, f"expected conflict 10, got rc={pb_rc} err={pb_err}"
        assert pa.poll() is None, "client A should remain alive on non-takeover conflict"

        # Passive observe works concurrently with client A
        p_obs, m_obs = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR, "--observe"], bridge_env, 24, 80)
        obs_data = read_for(m_obs, 0.45)
        assert len(obs_data) > 0, "observe stream received zero bytes"
        assert p_obs.poll() is None, "observe exited prematurely"
        assert pa.poll() is None, "client A disturbed by observe"
        os.kill(p_obs.pid, signal.SIGTERM)
        assert p_obs.wait(timeout=3) == 0
        os.close(m_obs)

        # Takeover evicts client A with exit code 10
        pc, mc = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR, "--takeover"], bridge_env, 24, 80)
        read_for(mc, 0.4)
        pa_rc = pa.wait(timeout=3)
        pa_err = parse_err_json(pa.stderr.read())
        os.close(ma)
        assert pa_rc == 10 and pa_err["code"] == 10, f"expected evicted A exit 10, got rc={pa_rc} err={pa_err}"
        assert pc.poll() is None, "takeover client C should stay alive"
        os.kill(pc.pid, signal.SIGTERM)
        assert pc.wait(timeout=3) == 0
        os.close(mc)
        print("PASS: conflict exit 10, concurrent --observe, and --takeover eviction")

        # 4. Live resize (SIGWINCH) + rapid detach/reattach keeping exact same PID
        state_file = os.path.join(sandbox, "tui_state.json")
        tui_script = os.path.join(sandbox, "tui.py")
        with open(tui_script, "w") as f:
            f.write(
                "import json, os, signal, sys, time\n"
                "sf = sys.argv[1]\n"
                "pid = os.getpid()\n"
                "tick = 0\n"
                "def save():\n"
                "    s = os.get_terminal_size()\n"
                "    open(sf, 'w').write(json.dumps({'pid': pid, 'cols': s.columns, 'rows': s.lines, 'tick': tick}))\n"
                "signal.signal(signal.SIGWINCH, lambda *_: save())\n"
                "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[1;1HTUI_UP')\n"
                "sys.stdout.flush()\n"
                "while True:\n"
                "    tick += 1; save(); time.sleep(0.15)\n"
            )
        subprocess.run(
            [HERDR, "--session", SESSION, "pane", "run", pid1, f"python3 {tui_script} {state_file}"],
            env=srv_env,
            check=True,
        )
        for _ in range(40):
            if os.path.exists(state_file):
                break
            time.sleep(0.1)
        st0 = json.loads(open(state_file).read())

        p, m = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(m, 0.4)
        set_winsize(m, 34, 118)
        os.kill(p.pid, signal.SIGWINCH)
        time.sleep(0.4)
        st_res = json.loads(open(state_file).read())
        assert st_res["pid"] == st0["pid"]
        assert (st_res["cols"], st_res["rows"]) == (118, 34), f"resize failed: {st_res}"
        os.kill(p.pid, signal.SIGTERM)
        assert p.wait(timeout=3) == 0
        os.close(m)

        # Rapid 4 detach/reattach cycles
        prev_tick = st_res["tick"]
        for rows, cols in [(26, 92), (38, 130), (22, 74), (30, 100)]:
            rp, rm = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, rows, cols)
            read_for(rm, 0.35)
            st = json.loads(open(state_file).read())
            assert st["pid"] == st0["pid"], f"PID changed: {st['pid']} != {st0['pid']}"
            assert (st["cols"], st["rows"]) == (cols, rows), f"size mismatch: {st} vs {cols}x{rows}"
            assert st["tick"] >= prev_tick
            prev_tick = st["tick"]
            os.kill(rp.pid, signal.SIGTERM)
            assert rp.wait(timeout=3) == 0
            os.close(rm)
            time.sleep(0.05)
        print(f"PASS: live resize + 4 rapid detach/reattach cycles kept PID {st0['pid']} (ticks -> {prev_tick})")

        # 5. Terminal close while attached -> exit code 11
        p2, m2 = spawn_bridge_pty(["--pane", tid2, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(m2, 0.35)
        subprocess.run([HERDR, "--session", SESSION, "pane", "close", pid2], env=srv_env, check=True)
        p2_rc = p2.wait(timeout=3)
        p2_err = parse_err_json(p2.stderr.read())
        os.close(m2)
        assert p2_rc == 11 and p2_err["code"] == 11, f"expected closed exit 11, got rc={p2_rc} err={p2_err}"
        print("PASS: terminal close while attached (exit 11)")

        # 6. Nonexistent terminal -> exit code 11
        pn, mn = spawn_bridge_pty(["--pane", "term_deadbeef0000", "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        pn_rc = pn.wait(timeout=3)
        pn_err = parse_err_json(pn.stderr.read())
        os.close(mn)
        assert pn_rc == 11 and pn_err["code"] == 11, f"expected not-found exit 11, got rc={pn_rc} err={pn_err}"
        print("PASS: nonexistent terminal (exit 11)")

        # 7. Dead socket -> exit code 12
        pd, md = spawn_bridge_pty(["--pane", tid1, "--socket", os.path.join(sandbox, "missing.sock"), "--herdr-bin", HERDR], bridge_env, 24, 80)
        pd_rc = pd.wait(timeout=3)
        pd_err = parse_err_json(pd.stderr.read())
        os.close(md)
        assert pd_rc == 12 and pd_err["code"] == 12, f"expected transport exit 12, got rc={pd_rc} err={pd_err}"
        print("PASS: missing socket transport error (exit 12)")

        # 8. EOF on non-TTY stdin cleanly detaches (exit 0) and releases lock
        pe = subprocess.Popen(
            [BRIDGE, "--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR],
            env=bridge_env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        time.sleep(0.35)
        pe.stdin.close()
        pe_rc = pe.wait(timeout=3)
        pe_err = pe.stderr.read()
        pe.stdout.close()
        assert pe_rc == 0, f"expected EOF exit 0, got {pe_rc} stderr={pe_err!r}"
        # Confirm lock released
        pf, mf = spawn_bridge_pty(["--pane", tid1, "--socket", sock_path, "--herdr-bin", HERDR], bridge_env, 24, 80)
        read_for(mf, 0.3)
        assert pf.poll() is None, "lock leaked after stdin EOF!"
        os.kill(pf.pid, signal.SIGTERM)
        assert pf.wait(timeout=3) == 0
        os.close(mf)
        print("PASS: non-TTY stdin EOF clean detach + no leaked lock (exit 0)")

    finally:
        subprocess.run([HERDR, "--session", SESSION, "server", "stop"], env=srv_env, capture_output=True)
        try:
            srv.wait(timeout=3)
        except subprocess.TimeoutExpired:
            srv.kill()
            srv.wait()
        shutil.rmtree(sandbox, ignore_errors=True)

    print("ALL BRIDGE TESTS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
