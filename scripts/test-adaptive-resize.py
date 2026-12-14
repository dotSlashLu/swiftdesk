#!/usr/bin/env python3
"""Check real loopback capture through repeated adaptive viewport changes.

Uses normal host password authentication. Temporarily changes the host's display
layout as a regular adaptive session would, restores it on disconnect, never sends
input events, and never saves or prints captured pixels or connection passwords.
Run on an unlocked host: python3 scripts/test-adaptive-resize.py --allow-display-changes
"""
import argparse
import json
from pathlib import Path
import socket
import struct
import time
import uuid


class Core:
    def __init__(self):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(0.5)
        self.socket.connect(str(Path.home() / 'Library/Application Support/SwiftDesk/core.sock'))
        self.buffer = bytearray()
        self.request_id = 0
        self.events = []

    def send(self, method, params=None):
        self.request_id += 1
        payload = json.dumps({'id': self.request_id, 'method': method, 'params': params or {}}).encode()
        self.socket.sendall(struct.pack('>I', len(payload)) + b'\0' + payload)
        return self.request_id

    def read(self, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if len(self.buffer) >= 5:
                length = struct.unpack_from('>I', self.buffer)[0]
                assert 0 < length < 256 * 1024 * 1024, 'Invalid frame length'
                if len(self.buffer) >= 5 + length:
                    kind = self.buffer[4]
                    data = bytes(self.buffer[5:5 + length])
                    del self.buffer[:5 + length]
                    return kind, data
            try:
                chunk = self.socket.recv(1024 * 1024)
            except socket.timeout:
                continue
            if not chunk:
                raise RuntimeError('Core closed the control socket')
            self.buffer.extend(chunk)
        raise TimeoutError('Timed out reading a complete control/video frame')

    def response(self, request_id):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            kind, payload = self.read()
            if kind != 0:
                continue
            message = json.loads(payload)
            if message.get('id') == request_id:
                if 'error' in message:
                    raise RuntimeError(message['error']['message'])
                return message.get('result')
            if 'event' in message:
                self.events.append(message)
        raise TimeoutError('No RPC response')

    def call(self, method, params=None):
        return self.response(self.send(method, params))

    def wait_event(self, name, session_id):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            for index, event in enumerate(self.events):
                if event.get('event') == name and event['data'].get('session_id') == session_id:
                    return self.events.pop(index)['data']
            kind, payload = self.read()
            if kind == 0:
                event = json.loads(payload)
                if event.get('event') == 'session.msgbox':
                    data = event['data']
                    if data.get('kind') in ('input-password', 're-input-password', 'error'):
                        raise RuntimeError('Loopback authentication/connection failed: ' + str(data.get('title')))
                self.events.append(event)
        raise TimeoutError('No ' + name)

    def applied_frame(self, session_id, request_id, size):
        state = None
        frame_display = None
        session_bytes = uuid.UUID(session_id).bytes
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            if self.events:
                kind, payload = 0, json.dumps(self.events.pop(0)).encode()
            else:
                kind, payload = self.read()
            if kind == 0:
                event = json.loads(payload)
                data = event.get('data', {})
                if event.get('event') == 'session.display_state' and data.get('request_id') == request_id:
                    if data.get('error'):
                        raise RuntimeError('Adaptive screen error: ' + data['error'])
                    assert not data.get('deferred'), 'Unlock the host before testing resize'
                    state = data
            elif len(payload) >= 36 and payload[:16] == session_bytes:
                width, height, stride, _sequence, _display = struct.unpack_from('>IIIII', payload, 16)
                if (width, height) == size:
                    frame_display = payload[36 + stride * height:].decode('utf-8')
            if state and frame_display == state.get('virtual_display_id') and frame_display:
                return frame_display
        raise TimeoutError('No matching acknowledged frame at %sx%s' % size)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--allow-display-changes', action='store_true', required=True)
    parser.parse_args()
    core = Core()
    status = core.call('status')
    assert status.get('host_running'), 'Host service is stopped'
    assert not status.get('screen_locked'), 'Unlock this Mac before testing'
    assert status.get('temporary_password'), 'Enable a temporary connection password for this loopback test'
    session = None
    try:
        session = core.call('session.start', {'peer_id': '127.0.0.1',
                            'password': status['temporary_password'], 'force_relay': False})['session_id']
        core.wait_event('session.connected', session)
        info = core.wait_event('session.peer_info', session)
        assert info.get('adaptive_display'), 'Host does not support adaptive displays'
        core.call('session.set_fps', {'session_id': session, 'fps': 10})
        identity = None
        for request_id, size in enumerate([(1440, 982), (1440, 795), (900, 1400), (2560, 1440), (1024, 640)], 101):
            core.call('session.viewport', {'session_id': session, 'request_id': request_id,
                                         'width': size[0], 'height': size[1]})
            display = core.applied_frame(session, request_id, size)
            if identity is None:
                identity = display
            assert display == identity, 'Resize replaced the virtual display'
            print('PASS: acknowledged live frame %sx%s on display %s' % (*size, display), flush=True)
        for request_id, size in enumerate([(1400, 800), (1200, 900), (800, 1200)], 201):
            core.call('session.viewport', {'session_id': session, 'request_id': request_id,
                                         'width': size[0], 'height': size[1]})
        assert core.applied_frame(session, 203, (800, 1200)) == identity
        print('PASS: rapid resize requests settle at the final portrait viewport', flush=True)
    finally:
        if session:
            core.call('session.close', {'session_id': session})
        core.socket.close()
    print('PASS: real authentication, capture, encode/decode and repeated resize; no input events sent')


if __name__ == '__main__':
    main()
