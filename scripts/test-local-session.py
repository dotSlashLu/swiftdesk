#!/usr/bin/env python3
"""End-to-end local test for the ScreenSwoop core.

The host and the controller are the same core process: the script asks the core's
own RPC socket to connect to 127.0.0.1. A test-only loopback login (enabled with
SWIFTDESK_TEST=1) skips the password prompt, so the test exercises
handshake -> login -> capture -> encode -> decode -> adaptive display without a
second machine.

Run with:
    launchctl setenv SWIFTDESK_TEST 1
    # restart ScreenSwoop.app so the core inherits the variable
    scripts/test-local-session.py
    launchctl unsetenv SWIFTDESK_TEST
"""

import json
import os
import socket
import struct
import sys
import time

SOCKET = os.path.expanduser("~/Library/Application Support/SwiftDesk/core.sock")


class Core:
    def __init__(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(0.5)
        self.sock.connect(SOCKET)
        self.next_id = 1
        self.events = []

    def send(self, method, params=None):
        request_id = self.next_id
        self.next_id += 1
        body = json.dumps({"id": request_id, "method": method, "params": params or {}}).encode()
        self.sock.sendall(struct.pack(">I", len(body)) + b"\x00" + body)
        return request_id

    def read(self):
        header = self._read_exact(4)
        length = struct.unpack(">I", header)[0]
        kind = self._read_exact(1)[0]
        payload = self._read_exact(length)
        return kind, payload

    def _read_exact(self, n):
        data = b""
        while len(data) < n:
            chunk = self.sock.recv(n - len(data))
            if not chunk:
                raise ConnectionError("core closed the socket")
            data += chunk
        return data

    def wait_response(self, request_id, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                kind, payload = self.read()
            except socket.timeout:
                continue
            if kind == 0:
                message = json.loads(payload)
                if message.get("id") == request_id:
                    if "error" in message:
                        raise RuntimeError(message["error"].get("message", "RPC error"))
                    return message.get("result", {})
                if "event" in message:
                    self.events.append(message)
        raise TimeoutError("no response to request %s" % request_id)

    def wait_event(self, name, session_id, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            for message in list(self.events):
                if message.get("event") == name and message["data"].get("session_id") == session_id:
                    self.events.remove(message)
                    return message["data"]
            try:
                kind, payload = self.read()
            except socket.timeout:
                continue
            if kind == 0:
                message = json.loads(payload)
                if "event" in message:
                    self.events.append(message)
        raise TimeoutError("no event %s for %s" % (name, session_id))


def main():
    core = Core()
    status = core.wait_response(core.send("status"))
    print("core:", status.get("app"), status.get("version"), "host_running:", status.get("host_running"))

    request_id = core.send(
        "session.start",
        {
            "peer_id": "127.0.0.1",
            "password": os.environ.get("SWIFTDESK_PASSWORD", ""),
            "force_relay": False,
        },
    )
    result = core.wait_response(request_id)
    session_id = result.get("session_id")
    print("session:", session_id)

    core.wait_event("session.connected", session_id)
    print("connected")

    displays = core.wait_event("session.displays", session_id)
    print("displays:", len(displays.get("displays", [])))
    if not displays.get("displays"):
        raise RuntimeError("host reported no displays")

    # Arbitrary aspect ratio: 1024x640 is not a physical display mode.
    wanted = (1024, 640)
    core.send("session.viewport", {"session_id": session_id, "width": wanted[0], "height": wanted[1]})

    sizes = {}
    deadline = time.time() + 20
    first_frame_at = None
    while time.time() < deadline:
        try:
            kind, payload = core.read()
        except socket.timeout:
            continue
        if kind != 1:
            try:
                message = json.loads(payload)
                if "event" in message:
                    core.events.append(message)
            except json.JSONDecodeError:
                pass
            continue
        if len(payload) < 36:
            continue
        width, height, _stride, _seq, _display = struct.unpack(">IIIII", payload[16:36])
        if first_frame_at is None:
            first_frame_at = time.time()
        sizes[(width, height)] = sizes.get((width, height), 0) + 1
        if width == wanted[0] and height == wanted[1]:
            print("first frame:", width, "x", height)
            break

    print("frame sizes:", sizes)
    if "--hold" in sys.argv:
        print("HOLDING (kill this process to test disconnect cleanup)", flush=True)
        time.sleep(300)
    core.send("session.close", {"session_id": session_id})
    try:
        core.wait_event("session.closed", session_id)
    except TimeoutError:
        pass

    if wanted not in sizes:
        raise SystemExit("FAIL: no frame at requested size %sx%s" % wanted)
    print("PASS: local session reached %sx%s frames" % wanted)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("FAIL:", error, file=sys.stderr)
        sys.exit(1)
