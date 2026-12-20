#!/usr/bin/env python3
"""Launches ReGroup against a disposable Herdr server on a real SSH host.

Remote side: a throwaway Herdr under /tmp/rgr-* (isolated HOME/XDG; the user's sessions are never
touched) with a ticking pane. Local side: a workspace.json with two SSH endpoints:
  - "<alias>"        remoteSocketPath pinned to the disposable server (forward only, no discovery)
  - "<alias>·default" no remoteSocketPath, so ReGroup discovers the remote default session itself

Usage:
  python3 -I app/scripts/run-remote-sandbox.py --host oncology.gradebot.org \
      --remote-herdr /home/USER/.local/bin/herdr [--seconds 40 --screenshot out.png]
Without --seconds it runs until Ctrl-C. Everything is torn down on exit.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

APP_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(APP_DIR), "spikes", "herdr-remote"))
import probe as P  # noqa: E402  (reuses the disposable-server scripts)

APP_BIN = os.path.join(APP_DIR, ".build", "ReGroup.app", "Contents", "MacOS", "ReGroup")
BRIDGE_BIN = os.path.join(APP_DIR, "bridge", ".build", "regroup-herdr-bridge")


def window_id(pid: int) -> str:
    code = f"""
import CoreGraphics
if let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {{
  for w in l {{ if let p = w[kCGWindowOwnerPID as String] as? Int, p == {pid}, (w[kCGWindowLayer as String] as? Int) == 0,
               let id = w[kCGWindowNumber as String] as? Int {{ print(id); break }} }} }}"""
    return subprocess.run(["xcrun", "swift", "-e", code], capture_output=True, text=True).stdout.strip()


def children(pattern: str) -> list[str]:
    out = subprocess.run(["pgrep", "-fl", pattern], capture_output=True, text=True).stdout
    return [line for line in out.splitlines() if line.strip()]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", required=True)
    ap.add_argument("--remote-herdr", required=True)
    ap.add_argument("--alias", default="oncology")
    ap.add_argument("--seconds", type=float, default=0, help="auto-quit after N seconds (0 = until Ctrl-C)")
    ap.add_argument("--screenshot", default="")
    a = ap.parse_args()

    for path in (APP_BIN, BRIDGE_BIN):
        if not os.access(path, os.X_OK):
            print(f"error: {path} not built (run app/build.sh and app/bridge/build.sh)", file=sys.stderr)
            return 1

    fmt = {"herdr": shlex.quote(a.remote_herdr), "session": P.SESSION}
    local = tempfile.mkdtemp(prefix="rg-remote-")
    remote_dir = ""
    app = None
    code = 1
    try:
        t0 = time.monotonic()
        out = P.ssh(a.host, P.REMOTE_SETUP.format(**fmt), timeout=120)
        kv = dict(l.split("=", 1) for l in out.splitlines() if "=" in l and l.split("=", 1)[0].isupper())
        remote_dir, remote_sock = kv["DIR"], kv["SOCK"]
        ws = json.loads(kv["WSJSON"])["result"]
        P.ssh(a.host, P.REMOTE_RUN.format(dir=shlex.quote(remote_dir), pane=shlex.quote(ws["root_pane"]["pane_id"]), **fmt))
        print(f"remote sandbox {remote_dir} ready in {time.monotonic() - t0:.1f}s", flush=True)

        cfg = {
            "version": 1,
            "selectedProjectID": "prj_remote",
            "endpoints": [
                {"id": "ep_remote", "alias": a.alias, "backendKind": "herdr", "sshTarget": a.host,
                 "remoteSocketPath": remote_sock},
                {"id": "ep_remote_default", "alias": f"{a.alias}·default", "backendKind": "herdr", "sshTarget": a.host},
            ],
            "groups": [{"id": "grp_remote", "name": "Remote", "order": 0, "isCollapsed": False}],
            "projects": [
                {"id": "prj_remote", "groupID": "grp_remote", "name": "Remote sandbox", "isCollapsed": False,
                 "tabOrder": [], "lastSelectedWorkRootID": "wr_remote"},
                {"id": "prj_default", "groupID": "grp_remote", "name": "Remote default session", "isCollapsed": False,
                 "tabOrder": [], "lastSelectedWorkRootID": "wr_default"},
            ],
            "workRoots": [
                {"id": "wr_remote", "projectID": "prj_remote", "alias": a.alias, "endpointID": "ep_remote",
                 "remoteSessionID": ws["workspace"]["workspace_id"], "workingDirectory": remote_dir},
                {"id": "wr_default", "projectID": "prj_default", "alias": f"{a.alias}·default",
                 "endpointID": "ep_remote_default", "remoteSessionID": "w1", "workingDirectory": "~"},
            ],
        }
        cfg_path = os.path.join(local, "workspace.json")
        with open(cfg_path, "w") as f:
            json.dump(cfg, f, indent=2)

        log_path = os.path.join(local, "app.log")
        app = subprocess.Popen([APP_BIN, "--config", cfg_path, "--bridge", BRIDGE_BIN],
                               stdout=open(log_path, "w"), stderr=subprocess.STDOUT)
        print(f"ReGroup pid {app.pid}; log {log_path}", flush=True)

        deadline = time.monotonic() + (a.seconds or 1e9)
        reported = False
        while time.monotonic() < deadline and app.poll() is None:
            time.sleep(1)
            if not reported and time.monotonic() - t0 > 0:
                bridges = children("^[^ ]*/regroup-herdr-bridge --pane")
                if bridges:
                    reported = True
                    print("bridge processes:", *bridges, sep="\n  ", flush=True)
                    print("ssh forwards:", *children("^/usr/bin/ssh -N .*rg-fwd-"), sep="\n  ", flush=True)
                    if a.screenshot:
                        time.sleep(3)
                        wid = window_id(app.pid)
                        if wid and subprocess.run(["screencapture", "-x", "-o", "-l", wid, a.screenshot]).returncode == 0:
                            print(f"screenshot {a.screenshot}", flush=True)
        code = 0 if reported else 1
        if not reported:
            print("no bridge process started within the time limit", flush=True)
    except KeyboardInterrupt:
        code = 0
    finally:
        if app and app.poll() is None:
            app.send_signal(signal.SIGTERM)  # ReGroup treats SIGTERM like ⌘Q
            try:
                app.wait(timeout=15)
            except subprocess.TimeoutExpired:
                app.kill()
        time.sleep(1)
        print("leftover local ssh forwards:", children("^/usr/bin/ssh -N .*rg-fwd-") or "none", flush=True)
        print("leftover bridges:", children("^[^ ]*/regroup-herdr-bridge --pane") or "none", flush=True)
        log = os.path.join(local, "app.log")
        if os.path.exists(log):
            lines = [l for l in open(log) if "SSH forward" in l or "stale ssh" in l or "event stream" in l]
            print("app log (forwarder lines):", *[l.rstrip() for l in lines[-8:]] or ["none"], sep="\n  ")
        if remote_dir:
            print("remote cleanup:", P.ssh(a.host, P.REMOTE_CLEANUP.format(dir=shlex.quote(remote_dir), **fmt)).strip())
        shutil.rmtree(local, ignore_errors=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
