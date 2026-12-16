#!/usr/bin/env python3
"""Run `gtk4-broadwayd` with a viewer attached, for GUI tests.

Usage: broadway-display.py [--screen WxH] :DISPLAY

Takes the place of `gtk4-broadwayd :DISPLAY`. GTK limits an app on a Broadway
display to one frame a second while no browser is connected: animations, page
swaps and everything that waits for a frame then take seconds, and a check
made in between sees the old state. This process is that browser without the
drawing. It reads the display's commands and answers the ones that a browser
answers (frame round trips, surface sizes, grabs), so the app draws at full
speed.

The display and the viewer end together: killing this process, also with
SIGKILL, ends broadwayd, and it exits with broadwayd's status. A browser that
opens http://127.0.0.1:(8080 + DISPLAY) to watch takes over as the viewer.

The wire format is GTK 4's gdk/broadway/broadway-output.c and broadway.js; it
is the same in 4.14 (Ubuntu 24.04) and 4.22 (Ubuntu 26.04).
"""

import argparse
import base64
import ctypes
import os
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

(GRAB_POINTER, UNGRAB_POINTER, NEW_SURFACE, SHOW_SURFACE, HIDE_SURFACE, RAISE_SURFACE, LOWER_SURFACE,
 DESTROY_SURFACE, MOVE_RESIZE, SET_TRANSIENT_FOR, DISCONNECTED, SURFACE_UPDATE, SET_SHOW_KEYBOARD,
 UPLOAD_TEXTURE, RELEASE_TEXTURE, SET_NODES, ROUNDTRIP) = range(17)
EVENT_GRAB_NOTIFY, EVENT_UNGRAB_NOTIFY, EVENT_CONFIGURE_NOTIFY, EVENT_SCREEN_SIZE_CHANGED = 9, 10, 11, 12
EVENT_ROUNDTRIP_NOTIFY = 14

# Commands whose arguments need no answer, with the arguments' size.
IGNORED = {SHOW_SURFACE: 2, HIDE_SURFACE: 2, RAISE_SURFACE: 2, LOWER_SURFACE: 2,
           SET_TRANSIENT_FOR: 4, SET_SHOW_KEYBOARD: 2, RELEASE_TEXTURE: 4}


class ProtocolError(Exception):
    pass


class Viewer:
    """The browser's half of the protocol: `handle` takes one message and returns the answers."""

    def __init__(self):
        self.surfaces = {}
        self.disconnected = False

    def handle(self, message):
        answers = []
        position = 0

        def take(layout):
            nonlocal position
            values = struct.unpack_from("<" + layout, message, position)
            position += struct.calcsize("<" + layout)
            return values

        while position < len(message):
            command, serial = take("BI")

            def answer(event, *arguments):
                answers.append(struct.pack(f">III{len(arguments)}i", event, serial, 0, *arguments))

            if command in IGNORED:
                position += IGNORED[command]
            elif command == NEW_SURFACE:
                surface, *geometry = take("HhhHH")
                self.surfaces[surface] = geometry
                answer(EVENT_CONFIGURE_NOTIFY, surface, *geometry)
            elif command == MOVE_RESIZE:
                surface, flags = take("HB")
                geometry = self.surfaces.setdefault(surface, [0, 0, 0, 0])
                if flags & 1:
                    geometry[0:2] = take("hh")
                if flags & 2:
                    geometry[2:4] = take("HH")
                answer(EVENT_CONFIGURE_NOTIFY, surface, *geometry)
            elif command == DESTROY_SURFACE:
                self.surfaces.pop(take("H")[0], None)
            elif command == ROUNDTRIP:
                surface, tag = take("Hi")
                answer(EVENT_ROUNDTRIP_NOTIFY, surface, tag)
            elif command == UPLOAD_TEXTURE:
                _, size = take("II")
                position += size
            elif command == SET_NODES:
                _, words = take("HI")
                position += words * 4
            elif command == GRAB_POINTER:
                take("HB")
                answer(EVENT_GRAB_NOTIFY)
            elif command == UNGRAB_POINTER:
                answer(EVENT_UNGRAB_NOTIFY)
            elif command == DISCONNECTED:
                self.disconnected = True
                return answers
            else:
                raise ProtocolError(f"unknown command {command} at byte {position}")
        if position != len(message):
            raise ProtocolError(f"message of {len(message)} bytes ended at {position}")
        return answers


def send_frame(connection, payload):
    # A client masks its frames; a zero mask leaves the payload as it is.
    connection.sendall(struct.pack(">BB", 0x82, 0x80 | len(payload)) + b"\0\0\0\0" + payload)


def view(port, screen, deadline):
    """Connect to the display on `port` and answer it until it closes."""
    while True:
        try:
            connection = socket.create_connection(("127.0.0.1", port), timeout=5)
            break
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.02)
    connection.settimeout(None)
    connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    key = base64.b64encode(os.urandom(16)).decode()
    connection.sendall((f"GET /socket HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
                        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                        "Sec-WebSocket-Protocol: broadway\r\n\r\n").encode())
    stream = connection.makefile("rb", buffering=1 << 20)
    status = stream.readline()
    if b" 101 " not in status:
        raise ProtocolError(f"no WebSocket: {status!r}")
    while stream.readline() not in (b"\r\n", b""):
        pass
    if screen:
        send_frame(connection, struct.pack(">6I", EVENT_SCREEN_SIZE_CHANGED, 0, 0, *screen, 1))
    viewer = Viewer()
    while not viewer.disconnected:
        header = stream.read(2)
        if len(header) < 2:
            return
        size = header[1] & 0x7F
        if size == 126:
            size = struct.unpack(">H", stream.read(2))[0]
        elif size == 127:
            size = struct.unpack(">Q", stream.read(8))[0]
        payload = stream.read(size)
        if len(payload) < size:
            return
        if header[0] & 0x0F == 2:
            for message in viewer.handle(payload):
                send_frame(connection, message)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--screen", metavar="WxH", help="the size of the display's screen (broadwayd's default: 1024x768)")
    parser.add_argument("display", help="the display, such as :70")
    arguments = parser.parse_args()
    display = int(arguments.display.lstrip(":"))
    screen = tuple(int(side) for side in arguments.screen.split("x")) if arguments.screen else None

    # Test runs at the same time choose displays at random. The first to take
    # the name has the display, before broadwayd finds its port in use.
    name = socket.socket(socket.AF_UNIX)
    try:
        name.bind(f"\0toastty-broadway-display-{display}")
    except OSError:
        sys.exit(f"broadway-display: :{display} is in use")

    libc = ctypes.CDLL(None)
    parent = os.getpid()

    def end_with_parent():
        libc.prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
        if os.getppid() != parent:
            os._exit(1)

    broadwayd = subprocess.Popen(["gtk4-broadwayd", f":{display}"], preexec_fn=end_with_parent)
    # broadwayd ignores SIGTERM.
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda *_: broadwayd.kill())

    def run_viewer():
        try:
            view(8080 + display, screen, time.monotonic() + 10)
        except (OSError, ProtocolError, struct.error) as error:
            if broadwayd.poll() is None:
                print(f"broadway-display: no viewer on :{display}, frames are limited to one a second: {error}",
                      file=sys.stderr, flush=True)

    threading.Thread(target=run_viewer, daemon=True).start()
    status = broadwayd.wait()
    sys.exit(status if status >= 0 else 128 - status)


if __name__ == "__main__":
    main()
