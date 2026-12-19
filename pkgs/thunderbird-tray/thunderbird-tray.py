"""A tray icon for Thunderbird on KDE Plasma (Wayland), like Thunderbird's
own on Windows: Thunderbird starts in the tray, a click shows or hides it,
closing the main window sends it to the tray, and a red dot marks new mail.

Thunderbird's Linux tray icon (162) only shows the unread count and offers
Quit. The thunderbird-tray@local add-on does the rest inside Thunderbird:
its Experiment API (addon/implementation.js) hides the main window natively
on close and on the icon's command, and it reports the new-mail count. It
talks to this icon through its native-messaging host (host.py) and a local
socket. KWin scripts (kwin/*.js) keep the window out of sight while
Thunderbird starts, before the add-on runs, focus it when it comes back,
and stand in while the add-on isn't connected.

Usage: thunderbird-tray [--show] [Thunderbird arguments...]. Without
--show (autostart), Thunderbird starts in the tray. With --show (the menu
entry), it starts or comes forward. Other arguments (mailto: links, .eml
files, -compose) go to Thunderbird. If a tray icon is already running, the
request is passed to it over its socket, and this one exits.

Environment, for testing: THUNDERBIRD_TRAY_CLASS (window class,
"thunderbird"), THUNDERBIRD_TRAY_COMMAND (how to start Thunderbird,
"thunderbird"), THUNDERBIRD_TRAY_MATCH (text in the command line of the
Thunderbird process to watch, such as its profile path; any Thunderbird
by default), THUNDERBIRD_TRAY_SOCKET, THUNDERBIRD_TRAY_DEBUG (log counts).
"""

import json
import os
import shlex
import signal
import subprocess
import sys
import time
from pathlib import Path

from PyQt6.QtCore import QTimer, Qt
from PyQt6.QtDBus import QDBusConnection, QDBusInterface
from PyQt6.QtGui import QAction, QColor, QIcon, QPainter, QPixmap
from PyQt6.QtNetwork import QLocalServer
from PyQt6.QtWidgets import QApplication, QMenu, QSystemTrayIcon

SHARE = Path(__file__).resolve().parent.parent / "share" / "thunderbird-tray"
CLASS = os.environ.get("THUNDERBIRD_TRAY_CLASS", "thunderbird")
COMMAND = shlex.split(os.environ.get("THUNDERBIRD_TRAY_COMMAND", "thunderbird"))
RUNTIME = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp"))
MATCH = os.environ.get("THUNDERBIRD_TRAY_MATCH", "").encode()
DEBUG = bool(os.environ.get("THUNDERBIRD_TRAY_DEBUG"))
SOCKET = os.environ.get("THUNDERBIRD_TRAY_SOCKET") or str(
    RUNTIME / "thunderbird-tray.sock"
)
# Names of the KWin scripts, per window class so a test doesn't clash.
PREFIX = f"thunderbird-tray-{CLASS}"
# How long KWin holds the first window out of sight after starting
# Thunderbird, at most: the add-on takes over as soon as it connects.
START_HIDDEN_MS = 60000


class KWin:
    """Loads the scripts in kwin/, with the window class filled in."""

    def __init__(self):
        self.bus = QDBusConnection.sessionBus()
        self.scripting = QDBusInterface(
            "org.kde.KWin", "/Scripting", "org.kde.kwin.Scripting", self.bus
        )
        self.dir = RUNTIME / PREFIX
        self.dir.mkdir(mode=0o700, exist_ok=True)
        self.count = 0

    def load(self, script, name):
        text = (SHARE / "kwin" / script).read_text().replace("@CLASS@", CLASS)
        path = self.dir / f"{name}.js"
        path.write_text(text)
        self.unload(name)
        reply = self.scripting.call("loadScript", str(path), name)
        args = reply.arguments()
        if not args or int(args[0]) < 0:
            print(f"thunderbird-tray: KWin didn't load {script}", file=sys.stderr)
            return False
        QDBusInterface(
            "org.kde.KWin", f"/Scripting/Script{int(args[0])}",
            "org.kde.kwin.Script", self.bus,
        ).call("run")
        return True

    def unload(self, name):
        self.scripting.call("unloadScript", name)

    def once(self, script):
        """Run a script once, then unload it."""
        self.count += 1
        name = f"{PREFIX}-{script[:-3]}-{self.count}"
        if self.load(script, name):
            QTimer.singleShot(2000, lambda: self.unload(name))


def thunderbird_running():
    """Whether Thunderbird's main process is running."""
    for proc in Path("/proc").iterdir():
        if not proc.name.isdigit():
            continue
        try:
            argv = (proc / "cmdline").read_bytes().split(b"\0")
        except OSError:
            continue
        name = os.path.basename(argv[0]).decode(errors="replace")
        if name in ("thunderbird", ".thunderbird-wrapped", ".thunderbird-wrapped_") \
                and b"-contentproc" not in argv \
                and (not MATCH or any(MATCH in a for a in argv)):
            return True
    return False


class Tray:
    def __init__(self, app):
        self.app = app
        self.kwin = KWin()
        self.new = 0
        self.started = 0
        self.host = None
        # Started in the tray: the add-on hides the window once it connects.
        self.hide_on_connect = False
        # Whether Thunderbird runs. Event-driven, no polling: its
        # native-messaging host connects when it starts and disconnects
        # when it quits (Thunderbird stops its hosts on exit).
        self.running = thunderbird_running()
        base = QIcon.fromTheme("thunderbird", QIcon.fromTheme("internet-mail"))
        self.plain = base
        self.dotted = self.with_dot(base)
        self.stopped = QIcon(base.pixmap(64, 64, QIcon.Mode.Disabled))

        self.icon = QSystemTrayIcon(self.plain)
        self.icon.activated.connect(self.on_activated)
        menu = QMenu()
        show = QAction("Show or hide Thunderbird", menu)
        show.triggered.connect(self.toggle)
        write = QAction("Write a message", menu)
        write.triggered.connect(lambda: self.start("-compose"))
        quit_ = QAction("Close tray icon", menu)
        quit_.triggered.connect(app.quit)
        menu.addAction(show)
        menu.addAction(write)
        menu.addSeparator()
        menu.addAction(quit_)
        self.menu = menu
        self.icon.setContextMenu(menu)
        self.update()
        self.icon.show()

        self.server = QLocalServer()
        QLocalServer.removeServer(SOCKET)
        if not self.server.listen(SOCKET):
            print(f"thunderbird-tray: can't listen on {SOCKET}", file=sys.stderr)
        self.server.newConnection.connect(self.on_connection)

        app.aboutToQuit.connect(self.on_quit)

    def request(self, show, args):
        """--show and Thunderbird arguments, from argv or another instance."""
        if not thunderbird_running():
            if not show and not args:
                name = f"{PREFIX}-start-hidden"
                if self.kwin.load("start-hidden.js", name):
                    QTimer.singleShot(START_HIDDEN_MS, lambda: self.kwin.unload(name))
                self.hide_on_connect = True
            self.start(*args)
            return
        if args:
            self.start(*args)
        if show:
            if not self.command("show"):
                self.kwin.once("show.js")

    @staticmethod
    def with_dot(icon):
        size = 64
        pixmap = icon.pixmap(size, size)
        painter = QPainter(pixmap)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(QColor("white"))
        painter.setBrush(QColor("#e0262b"))
        d = size * 0.42
        painter.drawEllipse(int(size - d - 1), int(size - d - 1), int(d), int(d))
        painter.end()
        return QIcon(pixmap)

    def update(self):
        if not self.running:
            self.icon.setIcon(self.stopped)
            self.icon.setToolTip("Thunderbird isn't running: click to start it")
        elif self.new:
            self.icon.setIcon(self.dotted)
            self.icon.setToolTip(f"Thunderbird: {self.new} new")
        else:
            self.icon.setIcon(self.plain)
            self.icon.setToolTip("Thunderbird")

    def start(self, *args):
        self.running = True
        self.update()
        # In a scope of its own, like apps started from Plasma's menu: in
        # this process's unit (autostart runs it as one), Thunderbird would
        # be stopped along with the tray icon.
        self.started += 1
        scope = [
            "systemd-run", "--user", "--scope", "--quiet", "--slice=app.slice",
            f"--unit=app-thunderbird-tray-{os.getpid()}-{self.started}", "--",
        ]
        for command in (scope + COMMAND + list(args), COMMAND + list(args)):
            try:
                subprocess.Popen(
                    command, start_new_session=True,
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                )
                return
            except FileNotFoundError:
                continue

    def command(self, cmd):
        """Send a command to the add-on; False if it isn't connected."""
        if self.host is None:
            return False
        self.host.write((json.dumps({"cmd": cmd}) + "\n").encode())
        self.host.flush()
        return True

    def toggle(self):
        if not thunderbird_running():
            self.start()
        elif not self.command("toggle"):
            self.kwin.once("toggle.js")

    def on_activated(self, reason):
        if reason == QSystemTrayIcon.ActivationReason.Trigger:
            self.toggle()

    def on_connection(self):
        while self.server.hasPendingConnections():
            conn = self.server.nextPendingConnection()
            conn.readyRead.connect(lambda c=conn: self.on_data(c))
            conn.disconnected.connect(lambda c=conn: self.on_disconnect(c))

    def on_data(self, conn):
        while conn.canReadLine():
            try:
                message = json.loads(bytes(conn.readLine()).decode())
            except ValueError:
                continue
            if not isinstance(message, dict):
                continue
            if "new" in message:
                # From the add-on, through its native-messaging host.
                self.host = conn
                self.running = True
                self.new = int(message["new"] or 0)
                if DEBUG:
                    print(f"thunderbird-tray: {self.new} new", file=sys.stderr, flush=True)
                self.update()
                if self.hide_on_connect:
                    # Started in the tray: from KWin's hold to a native hide.
                    self.hide_on_connect = False
                    self.command("hide")
                    QTimer.singleShot(
                        1000, lambda: self.kwin.unload(f"{PREFIX}-start-hidden")
                    )
            elif "reply" in message:
                if DEBUG:
                    print(f"thunderbird-tray: {message}", file=sys.stderr, flush=True)
                if message.get("result") in ("shown", "show"):
                    # Undo any KWin hold and give the window the focus.
                    self.kwin.once("show.js")
            elif "request" in message:
                # From another thunderbird-tray (the menu entry).
                request = message["request"]
                self.request(bool(request.get("show")), list(request.get("args", [])))

    def on_disconnect(self, conn):
        if conn is self.host:
            # Thunderbird quit (its host goes with it), or the add-on
            # restarted: check once, after Thunderbird's had time to exit.
            self.host = None
            self.new = 0
            self.update()
            QTimer.singleShot(2000, self.check_running)
        conn.deleteLater()

    def check_running(self):
        if self.host is None:
            self.running = thunderbird_running()
            self.update()

    def on_quit(self):
        # Leave nothing hidden: without the icon there's no way back.
        if self.command("show"):
            self.host.waitForBytesWritten(1000)
        self.kwin.unload(f"{PREFIX}-start-hidden")
        # Not once(): its timer wouldn't fire, the event loop is ending.
        name = f"{PREFIX}-release"
        if self.kwin.load("release.js", name):
            time.sleep(0.5)
            self.kwin.unload(name)
        self.server.close()


def parse_args(argv):
    show = "--show" in argv
    args = [a for a in argv if a not in ("--show", "--no-start")]
    return show, args


def pass_to_running(show, args):
    """Hand the request to a running tray icon; False if there's none."""
    import socket

    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        conn.connect(SOCKET)
        message = {"request": {"show": show, "args": args}}
        conn.sendall((json.dumps(message) + "\n").encode())
    except OSError:
        return False
    finally:
        conn.close()
    return True


def main():
    show, args = parse_args(sys.argv[1:])
    if pass_to_running(show, args):
        return
    app = QApplication(sys.argv[:1])
    app.setQuitOnLastWindowClosed(False)
    app.setApplicationName("thunderbird-tray")
    app.setDesktopFileName("thunderbird")
    tray = Tray(app)
    if "--no-start" not in sys.argv[1:]:
        tray.request(show, args)
    # Quit cleanly on SIGTERM (logout), so windows in the tray are released.
    signal.signal(signal.SIGTERM, lambda *_: app.quit())
    signal.signal(signal.SIGINT, lambda *_: app.quit())
    # Lets Python run its signal handlers while Qt's loop runs.
    ticker = QTimer()
    ticker.timeout.connect(lambda: None)
    ticker.start(500)
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
