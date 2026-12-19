"""Native-messaging host for the thunderbird-tray add-on.

Thunderbird starts this and stops it when it quits. Both ways:
- the add-on's messages (stdin: a 32-bit native-endian length, then JSON)
  go to the tray icon's socket, one JSON line each;
- the icon's lines from the socket go to the add-on (stdout, same framing).

The icon may start later or restart: while there's no connection, this
tries again every few seconds, and sends the newest message once it's in.
"""

import json
import os
import select
import socket
import struct
import sys

SOCKET = os.environ.get("THUNDERBIRD_TRAY_SOCKET") or os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "thunderbird-tray.sock"
)
RETRY = 5


def connect():
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        conn.connect(SOCKET)
    except OSError:
        conn.close()
        return None
    return conn


def send(conn, data):
    try:
        conn.sendall(data)
        return True
    except OSError:
        return False


def main():
    stdin, stdout = 0, sys.stdout.buffer
    from_addon = b""
    from_tray = b""
    conn = None
    last = None
    while True:
        watch = [stdin] + ([conn] if conn else [])
        ready, _, _ = select.select(watch, [], [], None if conn else RETRY)
        if conn is None and last is not None and stdin not in ready:
            conn = connect()
            if conn and not send(conn, last):
                conn.close()
                conn = None
            continue

        if stdin in ready:
            chunk = os.read(stdin, 65536)
            if not chunk:
                return  # Thunderbird closed the pipe: it's quitting.
            from_addon += chunk
            while len(from_addon) >= 4:
                (length,) = struct.unpack("=I", from_addon[:4])
                if len(from_addon) < 4 + length:
                    break
                message = json.loads(from_addon[4 : 4 + length])
                from_addon = from_addon[4 + length :]
                line = (json.dumps(message) + "\n").encode()
                # The newest count is sent again on a new connection: the
                # icon knows the host by it.
                if isinstance(message, dict) and "new" in message:
                    last = line
                if conn is None:
                    conn = connect()
                    if conn and last is not None and line != last and not send(conn, last):
                        conn.close()
                        conn = None
                if conn and not send(conn, line):
                    conn.close()
                    conn = None

        if conn is not None and conn in ready:
            try:
                chunk = conn.recv(65536)
            except OSError:
                chunk = b""
            if not chunk:
                conn.close()
                conn = None
                from_tray = b""
                continue
            from_tray += chunk
            while b"\n" in from_tray:
                line, from_tray = from_tray.split(b"\n", 1)
                try:
                    data = json.dumps(json.loads(line)).encode()
                except ValueError:
                    continue
                stdout.write(struct.pack("=I", len(data)) + data)
                stdout.flush()


if __name__ == "__main__":
    main()
