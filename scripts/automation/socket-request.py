#!/usr/bin/env python3
"""Send one Toastty socket request: socket-request.py SOCKET COMMAND [PAYLOAD_JSON] [TIMEOUT]."""

import json
import socket
import sys
import uuid


def main():
    path, command = sys.argv[1:3]
    payload = json.loads(sys.argv[3]) if len(sys.argv) > 3 else {}
    timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 10
    request = {
        "protocolVersion": "1.0",
        "kind": "request",
        "requestID": str(uuid.uuid4()),
        "command": command,
        "payload": payload,
    }
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(timeout)
            client.connect(path)
            client.sendall((json.dumps(request) + "\n").encode())
            # Keep the write side open until the app replies. EOF and
            # shutdown behavior differ across netcat implementations.
            with client.makefile("rb") as reply:
                line = reply.readline()
        if not line.endswith(b"\n"):
            raise OSError("the app closed the socket before sending a complete reply")
        sys.stdout.buffer.write(line)
    except OSError as error:
        print(f"error: socket request {command}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
