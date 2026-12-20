#!/usr/bin/env python3
"""Isolated Gate 0 Experiment C probe for Rex Server 1.0.1 (API rev 31).

Starts a strictly disposable Rex Server inside a fresh /tmp/rs-probe-* directory
with `env -i`, empty config, temp state dir, and `--restore=false`. Never touches
any live user Rex.app / Rex Server session or socket.

Verifies:
  1. `rex block stream` output format and stdin behavior (read-only vs bidirectional).
  2. Control WebSocket handshake (`rex.control.v1`, rev 31) and ownership RPCs.
  3. Data WebSocket handshake (`rex.data.terminal.v1`), WELCOME layout, and initial
     `GHOSTSNP` snapshot header/size/contents (primary screen + scrollback vs alt screen).
  4. Nonce-tagged resize APC (`\x1b_rex1;<nonce>;{...}\x1b\\`) and bidirectional data writes.
  5. Stream resume (`0x02`) behavior on rev 31 (accepted vs rejected).
  6. `com.superlogical.terminal.program_status` (OSC 7501) reporting shape.
  7. `com.superlogical.terminal.format` (`vt` format) fallback output.
  8. Dual-client ownership conflict (`mode: "request"` vs `mode: "take"`, non-owner resize).
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REX_BIN = os.environ.get(
    "REX_BIN",
    "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex",
)
CONTROL_SUBPROTO = "rex.control.v1"
TERMINAL_SUBPROTO = "rex.data.terminal.v1"


class UnixWebSocket:
    """Minimal stdlib RFC 6455 client over a Unix domain socket."""

    def __init__(self, sock_path: str, path: str, subprotocol: str, timeout: float = 5.0):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        self.sock.connect(sock_path)
        self._buf = bytearray()
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: localhost\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Protocol: {subprotocol}\r\n"
            f"\r\n"
        ).encode("ascii")
        self.sock.sendall(req)
        hdr = bytearray()
        while b"\r\n\r\n" not in hdr:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("EOF during WS upgrade")
            hdr.extend(chunk)
        end = hdr.index(b"\r\n\r\n") + 4
        head = hdr[:end].decode("ascii", "replace")
        self._buf.extend(hdr[end:])
        status_line = head.splitlines()[0]
        if "101" not in status_line:
            raise RuntimeError(f"WS upgrade failed: {status_line}\n{head}")
        expected_accept = base64.b64encode(
            hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        ).decode("ascii")
        headers = {}
        for line in head.splitlines()[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        if headers.get("sec-websocket-accept") != expected_accept:
            raise RuntimeError("WS Sec-WebSocket-Accept mismatch")
        self.subprotocol = headers.get("sec-websocket-protocol", "")
        if self.subprotocol != subprotocol:
            raise RuntimeError(f"Subprotocol mismatch: got {self.subprotocol!r}, want {subprotocol!r}")

    def _read_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("WS socket closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def send(self, opcode: int, payload: bytes) -> None:
        mask = os.urandom(4)
        header = bytearray([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def send_text(self, text: str) -> None:
        self.send(0x1, text.encode("utf-8"))

    def send_binary(self, data: bytes) -> None:
        self.send(0x2, data)

    def recv(self, timeout: float | None = None) -> tuple[int, bytes]:
        if timeout is not None:
            self.sock.settimeout(timeout)
        fragments = bytearray()
        msg_opcode = None
        while True:
            b0, b1 = self._read_exact(2)
            fin = (b0 & 0x80) != 0
            opcode = b0 & 0x0F
            masked = (b1 & 0x80) != 0
            length = b1 & 0x7F
            if length == 126:
                (length,) = struct.unpack("!H", self._read_exact(2))
            elif length == 127:
                (length,) = struct.unpack("!Q", self._read_exact(8))
            mask = self._read_exact(4) if masked else None
            data = self._read_exact(length)
            if mask:
                data = bytes(b ^ mask[i & 3] for i, b in enumerate(data))
            if opcode == 0x9:  # ping
                self.send(0xA, data)
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode == 0x8:  # close
                return (0x8, data)
            if opcode != 0x0:
                msg_opcode = opcode
            fragments.extend(data)
            if fin:
                return (msg_opcode or 0, bytes(fragments))

    def close(self) -> None:
        try:
            self.send(0x8, struct.pack("!H", 1000))
        except Exception:
            pass
        try:
            self.sock.close()
        except Exception:
            pass


class RexControl:
    def __init__(self, sock_path: str, name: str = "ReGroupProbe"):
        self.ws = UnixWebSocket(sock_path, "/api/control", CONTROL_SUBPROTO)
        self._id = 0
        self.events: list[dict] = []
        hello = {
            "type": "hello",
            "api_revision": 31,
            "api_min_revision": 17,
            "client": {"kind": "other", "name": name, "platform": "macos"},
        }
        self.ws.send_text(json.dumps(hello))
        _, raw = self.ws.recv()
        self.welcome = json.loads(raw)

    def call(self, method: str, payload: dict | None = None, timeout: float = 5.0) -> dict:
        self._id += 1
        req_id = str(self._id)
        msg = {"type": "request", "id": req_id, "method": method}
        if payload is not None:
            msg["payload"] = payload
        self.ws.send_text(json.dumps(msg))
        deadline = time.monotonic() + timeout
        while True:
            rem = max(0.05, deadline - time.monotonic())
            op, raw = self.ws.recv(timeout=rem)
            if op == 0x8:
                raise RuntimeError(f"Control socket closed during {method}")
            obj = json.loads(raw)
            if obj.get("type") == "event":
                self.events.append(obj)
                continue
            if obj.get("id") == req_id:
                if obj.get("error"):
                    raise RuntimeError(f"RPC {method} error: {obj['error']}")
                return obj

    def close(self) -> None:
        self.ws.close()


def b64url_decode_nopad(s: str) -> bytes:
    pad = "=" * ((4 - len(s) % 4) % 4)
    return base64.urlsafe_b64decode(s + pad)


def parse_welcome(frame: bytes) -> dict:
    if len(frame) == 2 and frame[0] == 0x82:
        return {"rejected": True, "reason": hex(frame[1])}
    assert len(frame) == 32 and frame[0] == 0x81, f"unexpected welcome: len={len(frame)} head={frame[:4].hex()}"
    return {
        "rejected": False,
        "resume_token_hex": frame[1:17].hex(),
        "resume_token": frame[1:17],
        "bytes_17_20_hex": frame[17:20].hex(),
        "retention_ms": struct.unpack_from("<I", frame, 20)[0],
        "nonce": struct.unpack_from("<Q", frame, 24)[0],
    }


def open_data(sock_path: str, ctrl: RexControl, session_id: str, block_id: str) -> tuple[UnixWebSocket, dict]:
    grant = ctrl.call(
        "data.connect",
        {
            "session_id": session_id,
            "block_id": block_id,
            "data_ref_id": "terminal",
            "subprotocol": TERMINAL_SUBPROTO,
        },
    )["payload"]
    ticket = b64url_decode_nopad(grant["ticket"])
    ws = UnixWebSocket(sock_path, "/api/data", TERMINAL_SUBPROTO)
    ws.send_binary(bytes([0x01]) + ticket)
    _, raw = ws.recv()
    return ws, parse_welcome(raw)


def crc32c(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if (crc & 1) else (crc >> 1)
    return crc ^ 0xFFFFFFFF


SNAPSHOT_TAGS = {
    1: "terminal",
    2: "screen",
    3: "page",
    4: "history",
    5: "ready",
    6: "finish",
    7: "continuation",
    8: "kitty_image_storage",
    9: "kitty_image_payload",
    10: "kitty_image_page_placements",
}


def parse_ghostsnp_records(data: bytes) -> dict:
    if not data.startswith(b"GHOSTSNP") or len(data) < 10:
        return {"is_ghostsnp": False, "len": len(data), "head_hex": data[:32].hex()}
    version = struct.unpack_from("<H", data, 8)[0]
    off = 10
    records = []
    all_crc_ok = True
    finished = False
    while off + 10 <= len(data):
        tag, plen, crc = struct.unpack_from("<HII", data, off)
        if off + 10 + plen > len(data):
            records.append({"off": off, "tag": tag, "name": SNAPSHOT_TAGS.get(tag, "unknown"), "truncated": True})
            all_crc_ok = False
            break
        payload = data[off + 10 : off + 10 + plen]
        ok = crc32c(data[off : off + 6] + payload) == crc
        if not ok:
            all_crc_ok = False
        rec: dict = {"off": off, "tag": tag, "name": SNAPSHOT_TAGS.get(tag, "unknown"), "plen": plen, "crc_ok": ok}
        if tag == 1 and plen >= 12:
            cols, rows, w_px, h_px = struct.unpack_from("<HHII", payload, 0)
            rec["dims"] = {"cols": cols, "rows": rows, "width_px": w_px, "height_px": h_px}
        records.append(rec)
        off += 10 + plen
        if tag == 6:
            finished = True
            break
    return {
        "is_ghostsnp": True,
        "version": version,
        "total_frame_bytes": len(data),
        "finish_end_offset": off,
        "finished": finished,
        "all_crc_ok": all_crc_ok,
        "record_count": len(records),
        "records": records,
        "trailing_bytes": data[off:].decode("utf-8", "replace"),
    }


def describe_snapshot(data: bytes) -> dict:
    return parse_ghostsnp_records(data)


def main() -> None:
    tmp = tempfile.mkdtemp(prefix="rs-probe-")
    sock_path = os.path.join(tmp, "r.sock")
    state_dir = os.path.join(tmp, "state")
    cfg_path = os.path.join(tmp, "empty.lua")
    log_path = os.path.join(tmp, "server.log")
    Path(cfg_path).write_text("")
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": tmp, "XDG_RUNTIME_DIR": tmp}
    srv = None
    try:
        with open(log_path, "wb") as log_f:
            srv = subprocess.Popen(
                [
                    REX_BIN,
                    "server",
                    "run",
                    "--listen",
                    sock_path,
                    "--state-dir",
                    state_dir,
                    "--config",
                    cfg_path,
                    "--restore=false",
                ],
                env=env,
                stdout=log_f,
                stderr=log_f,
            )
        for _ in range(100):
            if os.path.exists(sock_path):
                break
            time.sleep(0.05)
        if not os.path.exists(sock_path):
            raise RuntimeError("Isolated Rex server failed to open socket")

        def rex_cli(*args: str, stdin_bytes: bytes | None = None, timeout: float = 4.0) -> subprocess.CompletedProcess:
            return subprocess.run(
                [REX_BIN, "--autostart=false", "-S", f"unix://{sock_path}", *args],
                env=env,
                input=stdin_bytes,
                capture_output=True,
                timeout=timeout,
            )

        ver = rex_cli("version").stdout.decode("utf-8", "replace").strip()
        print("=== 1. VERSION ===")
        print(ver)

        # Create isolated session running an interactive shell harness
        script = r"""
stty -echo
printf 'PID=%s\n' "$$"
i=1
while [ "$i" -le 25 ]; do
  printf 'SCROLL_LINE_%02d hello world\n' "$i"
  i=$((i+1))
done
printf '\033[1;32mANSI_GREEN_MARKER\033[0m\n'
while IFS= read -r line; do
  case "$line" in
    ENTER_ALT)
      printf '\033[?1049h\033[2J\033[5;10H\033[1;36mALT_SCREEN_MARKER\033[0m\033[8;10HROW8'
      ;;
    LEAVE_ALT)
      printf '\033[?1049l\nLEFT_ALT\n'
      ;;
    SIZE)
      printf 'SIZE='; stty size
      ;;
    OSC_BLOCKED)
      printf '\033]7501;state=blocked:kind=permission:app=claude:msg=QXBwcm92ZSBiYXNoPw==\033\\'
      printf 'OSC_SENT_BLOCKED\n'
      ;;
    OSC_WORKING)
      printf '\033]7501;state=working:app=claude:progress=42:msg=UnVubmluZyB0ZXN0cw==\033\\'
      printf 'OSC_SENT_WORKING\n'
      ;;
    OSC_DONE)
      printf '\033]7501;state=done:app=claude:msg=QWxsIGdyZWVu\033\\'
      printf 'OSC_SENT_DONE\n'
      ;;
    OSC_KV)
      printf '\033]7501;state=working:app=codex:msg=a3YtZm9ybQ==\033\\'
      printf 'OSC_SENT_KV\n'
      ;;
    *)
      printf 'ECHO=%s\n' "$line"
      ;;
  esac
done
"""
        new_res = rex_cli("new", "probe-sess", "--shell=none", "--json", "--", "/bin/sh", "-c", script)
        assert new_res.returncode == 0, new_res.stderr.decode()
        fixture = json.loads(new_res.stdout)
        session_id = fixture["session_id"]
        block_id = fixture["initial_windows"][0]["block_ids"][0]
        print("\n=== 2. FIXTURE ===")
        print(json.dumps({"session_id": session_id, "block_id": block_id}))

        # Give shell a moment to print initial scrollback
        time.sleep(0.3)

        # Test `rex block stream` behavior (read-only vs interactive stdin)
        print("\n=== 3. rex block stream PROBE ===")
        proc = subprocess.Popen(
            [REX_BIN, "--autostart=false", "-S", f"unix://{sock_path}", "block", "stream", block_id],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        time.sleep(0.35)
        try:
            proc.stdin.write(b"STREAM_STDIN_TEST\n")
            proc.stdin.flush()
            proc.stdin.close()
        except BrokenPipeError:
            print("stdin closed with BrokenPipeError")
        time.sleep(0.35)
        proc.terminate()
        try:
            out, err = proc.communicate(timeout=2.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        print(f"returncode={proc.returncode} stdout_len={len(out)} stderr={err.decode('utf-8','replace')!r}")
        print(f"stdout_head_hex={out[:32].hex()}")
        print(f"stdout_is_ghostsnp={out.startswith(b'GHOSTSNP')}")
        print(f"stdout_contains_SCROLL_LINE_01={b'SCROLL_LINE_01' in out}")
        print(f"stdout_contains_ECHO_STREAM_STDIN_TEST={b'ECHO=STREAM_STDIN_TEST' in out}")
        cap_after_stream = rex_cli("capture", "--block", block_id, "--trim").stdout.decode("utf-8", "replace")
        print(f"capture_contains_ECHO_STREAM_STDIN_TEST={'ECHO=STREAM_STDIN_TEST' in cap_after_stream}")

        # Direct control + data WebSocket probe
        ctrl1 = RexControl(sock_path, name="ProbeClient1")
        print("\n=== 4. CONTROL WELCOME ===")
        print(json.dumps(ctrl1.welcome, indent=2))
        ctrl1.call("session.attach", {"session_id": session_id})
        own1 = ctrl1.call("session.own_block", {"session_id": session_id, "block_ids": [block_id], "mode": "take"})
        print("\n=== 5. OWN BLOCK (Client1 take) ===")
        print(json.dumps(own1["payload"]))

        # Open primary-screen data stream
        ds1, w1 = open_data(sock_path, ctrl1, session_id, block_id)
        _, snap1 = ds1.recv()
        print("\n=== 6. DATA WELCOME & PRIMARY GHOSTSNP SNAPSHOT ===")
        print("welcome:", json.dumps({k: v for k, v in w1.items() if k != "resume_token"}))
        print("snapshot_primary:", json.dumps(describe_snapshot(snap1), indent=2))

        # Resize via control RPC and observe APC on data stream
        ctrl1.call(
            "com.superlogical.terminal.resize",
            {
                "session_id": session_id,
                "block_id": block_id,
                "args": {"columns": 97, "rows": 31, "cell_width_px": 8, "cell_height_px": 16},
            },
        )
        # Test sending input DIRECTLY as binary frame on /api/data
        ds1.send_binary(b"DIRECT_DATA_WS_INPUT\n")
        # Also send SIZE via control RPC write
        ctrl1.call(
            "com.superlogical.terminal.write",
            {"session_id": session_id, "block_id": block_id, "args": {"data": "SIZE\n"}},
        )
        apc_prefix = f"\x1b_rex1;{w1['nonce']};".encode()
        stream_buf = bytearray()
        t_end = time.monotonic() + 1.5
        while time.monotonic() < t_end:
            try:
                _, frame = ds1.recv(timeout=0.3)
                stream_buf.extend(frame)
                if b"SIZE=31 97" in stream_buf:
                    break
            except (socket.timeout, TimeoutError):
                pass
        print("\n=== 7. RESIZE APC & BIDIRECTIONAL DATA CHECK ===")
        print("apc_prefix:", repr(apc_prefix))
        apcs = []
        if apc_prefix in stream_buf:
            for part in stream_buf.split(apc_prefix)[1:]:
                payload, _, _ = part.partition(b"\x1b\\")
                apcs.append(payload.decode("utf-8", "replace"))
        print("apcs_observed:", apcs)
        print("stream_contains_ECHO_DIRECT_DATA_WS_INPUT:", b"ECHO=DIRECT_DATA_WS_INPUT" in stream_buf)
        print("stream_contains_SIZE_31_97:", b"SIZE=31 97" in stream_buf)

        # Enter alternate screen & re-snapshot on a fresh ticket
        ctrl1.call(
            "com.superlogical.terminal.write",
            {"session_id": session_id, "block_id": block_id, "args": {"data": "ENTER_ALT\n"}},
        )
        time.sleep(0.3)
        modes_alt = ctrl1.call(
            "com.superlogical.terminal.modes",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        print("\n=== 8. ALT SCREEN MODES & SNAPSHOT ===")
        print("screen:", modes_alt.get("screen"))

        # Test stream resume (0x02) on API rev 31 after abrupt socket close
        ds1.sock.close()
        resume_results = {}
        for label, off in [("0", 0), ("len(live)", len(stream_buf)), ("len(snap)+len(live)", len(snap1) + len(stream_buf))]:
            resume_ws = UnixWebSocket(sock_path, "/api/data", TERMINAL_SUBPROTO)
            resume_frame = bytes([0x02]) + w1["resume_token"] + struct.pack("<Q", off)
            resume_ws.send_binary(resume_frame)
            try:
                op, r_resp = resume_ws.recv(timeout=1.5)
                resume_results[label] = {"offset": off, "opcode": op, "hex": r_resp.hex(), "parsed": parse_welcome(r_resp) if len(r_resp) in (2, 32) else "other"}
            except Exception as exc:
                resume_results[label] = {"offset": off, "error": str(exc)}
            resume_ws.close()
        print("\n=== 9. RESUME (0x02) RESULT ON REV 31 (ABRUPT CLOSE) ===")
        print(json.dumps(resume_results, indent=2))

        # Open fresh ticket while in alternate screen
        ds2, w2 = open_data(sock_path, ctrl1, session_id, block_id)
        _, snap_alt = ds2.recv()
        print("\n=== 10. ALT-SCREEN FRESH GHOSTSNP SNAPSHOT ===")
        print("snapshot_alt:", json.dumps(describe_snapshot(snap_alt), indent=2))
        print("alt_snapshot_delta_bytes:", len(snap_alt) - len(snap1))

        # Check com.superlogical.terminal.format (vt) while in alternate screen
        fmt_vt_alt = ctrl1.call(
            "com.superlogical.terminal.format",
            {
                "session_id": session_id,
                "block_id": block_id,
                "args": {
                    "format": "vt",
                    "extra_modes": True,
                    "extra_cursor": True,
                    "extra_style": True,
                },
            },
        )["payload"]
        print("\n=== 11. FORMAT=VT IN ALT SCREEN ===")
        print("len:", len(fmt_vt_alt["content"]), "sample:", repr(fmt_vt_alt["content"][:240]))

        # Leave alt screen and test OSC 7501 program_status
        ctrl1.call(
            "com.superlogical.terminal.write",
            {"session_id": session_id, "block_id": block_id, "args": {"data": "LEAVE_ALT\nOSC_BLOCKED\n"}},
        )
        time.sleep(0.3)
        ps_blocked = ctrl1.call(
            "com.superlogical.terminal.program_status",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        ctrl1.call(
            "com.superlogical.terminal.write",
            {"session_id": session_id, "block_id": block_id, "args": {"data": "OSC_KV\n"}},
        )
        time.sleep(0.3)
        ps_kv = ctrl1.call(
            "com.superlogical.terminal.program_status",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        print("\n=== 12. PROGRAM_STATUS (OSC 7501) ===")
        print("after_blocked_osc:", json.dumps(ps_blocked, indent=2))
        print("after_working_osc:", json.dumps(ps_kv, indent=2))

        # Dual-client ownership conflict probe
        ctrl2 = RexControl(sock_path, name="ProbeClient2")
        ctrl2.call("session.attach", {"session_id": session_id})
        own2_req = ctrl2.call(
            "session.own_block", {"session_id": session_id, "block_ids": [block_id], "mode": "request"}
        )["payload"]
        ctrl2.call(
            "com.superlogical.terminal.resize",
            {"session_id": session_id, "block_id": block_id, "args": {"columns": 60, "rows": 20}},
        )
        sz_after_nonowner = ctrl1.call(
            "com.superlogical.terminal.size",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        own2_take = ctrl2.call(
            "session.own_block", {"session_id": session_id, "block_ids": [block_id], "mode": "take"}
        )["payload"]
        time.sleep(0.15)
        sz_after_take = ctrl1.call(
            "com.superlogical.terminal.size",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        print("\n=== 13. DUAL-CLIENT OWNERSHIP & RESIZE ===")
        print("client1_id:", ctrl1.welcome["client"]["id"])
        print("client2_id:", ctrl2.welcome["client"]["id"])
        print("client2_request:", json.dumps(own2_req))
        print("size_after_nonowner_resize:", json.dumps(sz_after_nonowner))
        print("client2_take:", json.dumps(own2_take))
        print("size_after_take:", json.dumps(sz_after_take))

        # Check process PID remained unchanged throughout
        proc_info = ctrl1.call(
            "com.superlogical.terminal.process",
            {"session_id": session_id, "block_id": block_id, "args": {}},
        )["payload"]
        print("\n=== 14. PROCESS PID CHECK ===")
        print("child_pid:", (proc_info.get("child") or {}).get("pid"))
        print("fg_pid:", (proc_info.get("foreground") or {}).get("pid"))

        ds2.close()
        ctrl2.close()
        ctrl1.close()
    finally:
        if srv is not None:
            srv.terminate()
            try:
                srv.wait(timeout=3)
            except subprocess.TimeoutExpired:
                srv.kill()
                srv.wait()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
