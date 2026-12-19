"""Native-messaging host for the thunderbird-tray add-on.

Thunderbird starts this and writes the add-on's messages to its stdin
(a 32-bit native-endian length, then JSON). Each one is passed on, as a
line of JSON, to the tray icon's socket. The tray may start later or
restart, so the newest message is sent again on each new connection.
"""

import json
import os
import socket
import struct
import sys

SOCKET = os.environ.get("THUNDERBIRD_TRAY_SOCKET") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "thunderbird-tray.sock"
)


def read_message(stream):
    head = stream.read(4)
    if len(head) < 4:
        return None
    (length,) = struct.unpack("=I", head)
    return json.loads(stream.read(length))


def main():
    conn = None
    last = None
    stdin = sys.stdin.buffer
    while True:
        message = read_message(stdin)
        if message is None:
            return
        last = (json.dumps(message) + "\n").encode()
        for _ in range(2):
            if conn is None:
                try:
                    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    conn.connect(SOCKET)
                except OSError:
                    conn = None
                    break
            try:
                conn.sendall(last)
                break
            except OSError:
                conn.close()
                conn = None


if __name__ == "__main__":
    main()
