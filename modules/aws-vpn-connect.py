"""Connect to an AWS Client VPN endpoint that uses SAML (Entra) sign-in.

The flow, after samm-git/aws-vpn-client's aws-connect.sh:

1. Resolve a random name under the endpoint once, so both connections below
   reach the same server.
2. Connect with user "N/A", password "ACS::35001". The server refuses with
   AUTH_FAILED,CRV1:R:<sid>:<user>:<sign-in URL>.
3. Open the sign-in URL in Windows' Firefox, headless, with a fresh profile.
   Windows SSO satisfies Conditional Access there; a browser on Linux is
   refused (AADSTS53003). Entra posts the SAMLResponse to
   http://127.0.0.1:35001, which WSL's localhost forwarding carries to the
   listener here. A headless sign-in that doesn't finish is tried again
   (Windows' AWS VPN Client, while it runs, can take port 35001 on the
   Windows side). If none finishes, the URL is opened in the default Windows
   browser, to finish by hand. Without a network (the sign-in page doesn't
   answer), nothing is opened: it starts over from step 2 once it is back.
4. Exec the patched OpenVPN with password "CRV1::<sid>::<SAMLResponse>".

The tunnel never re-authenticates (the profiles set reneg-sec 0): when it
drops, OpenVPN exits and systemd runs all of this again.

The SAMLResponse is a credential. It never reaches argv or the log: it goes
through a 0600 file in the service's runtime directory, which is deleted once
routes are up (and by systemd when the service stops).
"""

import argparse
import base64
import fcntl
import http.server
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
import zlib

IDP_PREFIX = "https://login.microsoftonline.com/"
SAML_PORT = 35001
# One sign-in at a time across profiles: they share port 35001.
LOCK_FILE = "/run/aws-vpn-signin.lock"
WIN_DIR = "/mnt/c"
FIREFOX = "/mnt/c/Program Files/Mozilla Firefox/firefox.exe"
POWERSHELL = "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
# Opens a URL in the default browser as given. explorer.exe doesn't: it
# parses the query string (?, &) and opens Documents instead.
RUNDLL32 = "/mnt/c/Windows/System32/rundll32.exe"
# Between headless attempts, for the Windows side to free port 35001.
RETRY_PAUSE = 10
# Before starting over when the sign-in page can't be reached.
OFFLINE_PAUSE = 30
# Profile options that the flow below replaces or that would prompt. Whole
# option names only: `remote` must not catch `remote-cert-tls`.
DROP = re.compile(
    r"^\s*(auth-user-pass|auth-retry|auth-federate|remote|"
    r"remote-random-hostname|resolv-retry|dev|dev-type)(\s|$)"
)


def log(msg):
    print(msg, flush=True)


def fail(msg):
    log(f"error: {msg}")
    sys.exit(1)


def read_profile(path):
    remote, proto, keep = None, "udp", []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\r\n")
            m = re.match(r"^\s*remote\s+(\S+)\s+(\d+)", line)
            if m and remote is None:
                remote = (m.group(1), m.group(2))
            m = re.match(r"^\s*proto\s+(\S+)", line)
            if m:
                proto = m.group(1)
            if not DROP.match(line):
                keep.append(line)
    if remote is None:
        fail(f"{path}: no 'remote' line")
    return remote, proto, "\n".join(keep) + "\n"


def path_mtu(server, mark=None):
    """MTU of the interface that leads to the VPN server.

    WSL's eth0 is smaller than the 1500 the server pushes (1360 here), and
    Windows' NAT for WSL drops the fragments of oversized UDP. Small packets
    get through and anything full-sized (a TLS certificate chain) stalls.
    With a socket mark, the route its packets take.
    """
    cmd = ["ip", "-o", "route", "get", server]
    if mark:
        cmd += ["mark", mark]
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    dev = re.search(r"\bdev (\S+)", out).group(1)
    with open(f"/sys/class/net/{dev}/mtu", encoding="ascii") as f:
        return int(f.read())


def write_private(path, text):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)


def saml_request_id(url):
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
    raw = base64.b64decode(query["SAMLRequest"][0])
    xml = zlib.decompress(raw, -15).decode("utf-8", "replace")
    m = re.search(r'\bID="([^"]+)"', xml)
    return m.group(1) if m else None


def saml_in_response_to(response):
    try:
        xml = base64.b64decode(response).decode("utf-8", "replace")
    except ValueError:
        return None
    m = re.search(r'\bInResponseTo="([^"]+)"', xml)
    return m.group(1) if m else None


def wait_for_response(request_id, seconds):
    """Listen on 127.0.0.1:35001 until a SAMLResponse for request_id arrives."""
    got = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", 0))
            form = urllib.parse.parse_qs(self.rfile.read(length).decode())
            response = form.get("SAMLResponse", [""])[0]
            if response and saml_in_response_to(response) == request_id:
                got["response"] = response
                body = b"Signed in. You can close this window.\n"
            else:
                log("ignored a POST that doesn't answer this sign-in")
                body = b"This sign-in was not expected.\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    class Server(http.server.HTTPServer):
        allow_reuse_address = True

    server = Server(("127.0.0.1", SAML_PORT), Handler)
    server.timeout = 1
    deadline = time.monotonic() + seconds
    try:
        while "response" not in got and time.monotonic() < deadline:
            server.handle_request()
    finally:
        server.server_close()
    return got.get("response")


# Lists the processes that hold a file open, through Windows' Restart
# Manager (no admin rights needed for one's own processes).
LOCK_HOLDERS_CS = r"""
using System;
using System.Runtime.InteropServices;
public static class LockHolders {
  // RM_UNIQUE_PROCESS: the PID and a FILETIME, as two DWORDs.
  [StructLayout(LayoutKind.Sequential)]
  struct UniqueProcess { public int Pid; public uint StartLow, StartHigh; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct ProcessInfo {
    public UniqueProcess Process;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string App;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Svc;
    public int Type; public uint Status; public uint Session;
    [MarshalAs(UnmanagedType.Bool)] public bool Restartable;
  }
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
  static extern int RmStartSession(out uint h, int flags, string key);
  [DllImport("rstrtmgr.dll")]
  static extern int RmEndSession(uint h);
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
  static extern int RmRegisterResources(uint h, uint nFiles, string[] files,
    uint nApps, IntPtr apps, uint nSvcs, string[] svcs);
  [DllImport("rstrtmgr.dll")]
  static extern int RmGetList(uint h, out uint needed, ref uint n,
    [In, Out] ProcessInfo[] info, ref uint reasons);
  public static int[] Of(string[] paths) {
    uint h;
    if (RmStartSession(out h, 0, Guid.NewGuid().ToString()) != 0)
      return new int[0];
    try {
      if (RmRegisterResources(h, (uint)paths.Length, paths, 0, IntPtr.Zero, 0, null) != 0)
        return new int[0];
      uint needed = 0, n = 0, reasons = 0;
      if (RmGetList(h, out needed, ref n, null, ref reasons) != 234 || needed == 0)
        return new int[0];
      var info = new ProcessInfo[needed];
      n = needed;
      if (RmGetList(h, out needed, ref n, info, ref reasons) != 0)
        return new int[0];
      var pids = new int[n];
      for (int i = 0; i < n; i++) pids[i] = info[i].Process.Pid;
      return pids;
    } finally { RmEndSession(h); }
  }
}
"""


def ps_quote(s):
    return "'" + s.replace("'", "''") + "'"


def stop_headless_firefox(profiles, profile_marker):
    """Stop every sign-in Firefox, wait until it is gone, delete the profiles.

    Two ways to find them. By the marker in the command line: the Firefox
    this script started, and one showing a dialog before it took its
    profile. And by the profiles' lock files: a Firefox that relaunches
    itself carries the profile over in its environment, with an empty
    command line, and keeps the profile locked, headless and invisible
    (seen 2026-12-16). The lock check only looks under `profiles`, so it
    never finds a Firefox on one of the user's own profiles.

    Stop-Process returns before Windows has ended the process, so this
    waits for each. Windows processes also outlive WSL restarts and crashed
    units, which is why this runs before each launch too. Then every
    profile under `profiles` is deleted; only one sign-in runs at a time.
    Returns how many were stopped (None if PowerShell didn't answer in
    time).
    """
    script = (
        "$ErrorActionPreference = 'SilentlyContinue'\n"
        f"Add-Type -TypeDefinition @'\n{LOCK_HOLDERS_CS}\n'@\n"
        f"$base = {ps_quote(profiles)}\n"
        "function Held {\n"
        "  $locks = @(Get-ChildItem -LiteralPath $base -Directory | "
        "ForEach-Object { Join-Path $_.FullName 'parent.lock' } | "
        "Where-Object { Test-Path -LiteralPath $_ })\n"
        "  if ($locks.Count -eq 0) { return @() }\n"
        "  @([LockHolders]::Of([string[]]$locks) | Where-Object { "
        "(Get-Process -Id $_).ProcessName -eq 'firefox' })\n"
        "}\n"
        "$ids = @(Get-CimInstance Win32_Process -Filter \"Name='firefox.exe'\" "
        f"| Where-Object {{ $_.CommandLine -like {ps_quote('*' + profile_marker + '*')} }} "
        "| ForEach-Object { $_.ProcessId })\n"
        "$ids = @($ids + (Held) | Sort-Object -Unique)\n"
        "$ids | ForEach-Object { Stop-Process -Id $_ -Force }\n"
        "$ids | ForEach-Object { Wait-Process -Id $_ -Timeout 20 }\n"
        "Get-ChildItem -LiteralPath $base -Directory | "
        "Remove-Item -Recurse -Force\n"
        "\"$($ids.Count) $(@(Held).Count)\"\n"
    )
    encoded = base64.b64encode(script.encode("utf-16-le")).decode()
    try:
        out = subprocess.run(
            [POWERSHELL, "-NoProfile", "-NonInteractive",
             "-EncodedCommand", encoded],
            cwd=WIN_DIR, capture_output=True, text=True, timeout=60,
            check=False,
        ).stdout.strip().splitlines()
    except subprocess.TimeoutExpired:
        log("stopping the sign-in Firefox took over 60 s; going on")
        return None
    # The last line is the summary: "<stopped> <still holding>".
    out = out[-1].split() if out else []
    if len(out) != 2 or not all(x.isdigit() for x in out):
        log("couldn't check for a sign-in Firefox; going on")
        return 0
    stopped, held = int(out[0]), int(out[1])
    if held:
        log(f"a sign-in profile is still held by {held} Firefox "
            f"process(es) after stopping {stopped}")
    return stopped


def idp_reachable():
    """Whether the sign-in page's server answers at all.

    A headless sign-in without a network only times out, and the fallback
    would leave a browser tab that can't load for every try.
    """
    host = urllib.parse.urlsplit(IDP_PREFIX).hostname
    try:
        socket.create_connection((host, 443), timeout=10).close()
        return True
    except OSError:
        return False


# sign_in's answer when the network went away: start over from the
# challenge once it is back, without opening a browser.
OFFLINE = object()


def headless_sign_in(url, request_id, args):
    if stop_headless_firefox(args.profiles_win, args.firefox_profile_marker):
        log("stopped a sign-in Firefox left over from an earlier run")
    # A fresh profile each time; stop_headless_firefox deletes it.
    name = f"run-{secrets.token_hex(4)}"
    os.makedirs(os.path.join(args.firefox_profiles, name))
    firefox = subprocess.Popen(
        [FIREFOX, "--headless", "--no-remote", "--profile",
         f"{args.profiles_win}\\{name}", url],
        cwd=WIN_DIR, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        return wait_for_response(request_id, args.headless_timeout)
    finally:
        stop_headless_firefox(args.profiles_win, args.firefox_profile_marker)
        # Reap the interop process, which ends with the Windows one; left
        # alone, it stays a zombie under the OpenVPN this script becomes.
        try:
            firefox.wait(timeout=30)
        except subprocess.TimeoutExpired:
            log("the sign-in Firefox's interop process didn't end")


def sign_in(url, request_id, args):
    for attempt in range(1, args.headless_attempts + 1):
        if attempt > 1:
            time.sleep(RETRY_PAUSE)
        if not idp_reachable():
            return OFFLINE
        log(f"signing in with headless Windows Firefox "
            f"(attempt {attempt} of {args.headless_attempts})")
        response = headless_sign_in(url, request_id, args)
        if response:
            return response
    if not idp_reachable():
        return OFFLINE
    log("headless sign-in did not finish; opening it in the default "
        "Windows browser, to finish by hand")
    subprocess.Popen([RUNDLL32, "url.dll,FileProtocolHandler", url],
                     cwd=WIN_DIR,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return wait_for_response(request_id, args.manual_timeout)


def challenge_once(args, rundir, config, host, port, proto):
    """One stage-1 attempt: the session ID, sign-in URL and options, or None."""
    name = f"{secrets.token_hex(12)}.{host}"
    try:
        server = socket.getaddrinfo(name, port, socket.AF_INET)[0][4][0]
        mtu = path_mtu(server, args.mark)
    except (OSError, subprocess.CalledProcessError) as e:
        log(f"can't reach {host} yet: {e}")
        return None
    log(f"server {server}:{port}/{proto} for {host}, path MTU {mtu}")
    common = [
        "--config", config, "--verb", "3",
        "--remote", server, port, "--proto", proto,
        "--dev", args.dev, "--dev-type", "tun",
        "--auth-retry", "none",
        # Any soft restart (ping timeout, TLS error) ends the process: a
        # session can't resume without a new sign-in, so systemd reruns all
        # of this instead of OpenVPN retrying forever.
        "--remap-usr1", "SIGTERM",
        # Clamp TCP segments so the encrypted UDP fits the path unfragmented.
        "--mssfix", str(mtu), "mtu",
    ]
    if args.mark:
        common += ["--mark", str(int(args.mark, 0))]
    auth1 = os.path.join(rundir, "auth-challenge")
    write_private(auth1, f"N/A\nACS::{SAML_PORT}\n")
    try:
        out = subprocess.run(
            [args.openvpn, *common, "--auth-user-pass", auth1],
            capture_output=True, text=True, timeout=90, check=False,
        ).stdout
    except subprocess.TimeoutExpired:
        log("no answer from the server")
        return None
    m = re.search(r"AUTH_FAILED,CRV1:R:([^:]+):[^:]*:(https://[^\s'\"]+)", out)
    if not m:
        tail = "\n".join(out.splitlines()[-8:])
        log(f"no SAML challenge from the server. OpenVPN said:\n{tail}")
        return None
    return m.group(1), m.group(2), common


def get_challenge(args, rundir, config, host, port, proto):
    """Stage 1, retried with backoff until the server answers.

    Nothing opens a browser before this succeeds, so a network outage only
    waits here; it doesn't use up systemd's start limit.
    """
    delay = 15
    while True:
        got = challenge_once(args, rundir, config, host, port, proto)
        if got:
            return got
        log(f"retrying in {delay} s")
        time.sleep(delay)
        delay = min(delay * 2, 300)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--openvpn", required=True)
    p.add_argument("--profile", required=True, help=".ovpn file")
    p.add_argument("--dev", required=True, help="tun device name")
    p.add_argument("--firefox-profiles", required=True,
                   help="where each sign-in gets a fresh Firefox profile, "
                   "as a /mnt/c path")
    p.add_argument("--firefox-profile-marker", required=True,
                   help="text in that path that identifies its processes")
    p.add_argument("--headless-timeout", type=int, default=90)
    p.add_argument("--headless-attempts", type=int, default=2)
    p.add_argument("--mark", help="firewall mark for OpenVPN's socket")
    p.add_argument("--manual-timeout", type=int, default=300)
    p.add_argument("openvpn_args", nargs="*",
                   help="extra OpenVPN options for the tunnel")
    args = p.parse_args()

    # Converted here: systemd would read the backslashes of a Windows path
    # in ExecStart as C escapes.
    os.makedirs(args.firefox_profiles, exist_ok=True)
    args.profiles_win = subprocess.run(
        ["/sbin/wslpath", "-w", args.firefox_profiles],
        capture_output=True, text=True, check=True,
    ).stdout.strip()

    rundir = os.environ.get("RUNTIME_DIRECTORY")
    if not rundir:
        fail("RUNTIME_DIRECTORY is unset; run this as its systemd service")
    (host, port), proto, profile = read_profile(args.profile)
    config = os.path.join(rundir, "profile.ovpn")
    write_private(config, profile)

    while True:
        sid, url, common = get_challenge(args, rundir, config, host, port,
                                         proto)
        if not url.startswith(IDP_PREFIX):
            fail(f"refusing a sign-in URL outside {IDP_PREFIX}")
        request_id = saml_request_id(url)
        if not request_id:
            fail("can't read the SAML request ID from the sign-in URL")
        # The lock covers only the sign-in, the part that needs port 35001.
        lock = open(LOCK_FILE, "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            response = sign_in(url, request_id, args)
        finally:
            lock.close()
        if response is not OFFLINE:
            break
        # The challenge's session doesn't wait; a new one is needed. Not an
        # exit, so an outage doesn't use up systemd's start limit.
        log(f"can't reach the sign-in page; starting over in "
            f"{OFFLINE_PAUSE} s")
        time.sleep(OFFLINE_PAUSE)
    if not response:
        fail("no SAML response in time")

    auth2 = os.path.join(rundir, "auth-saml")
    write_private(
        auth2, f"N/A\nCRV1::{sid}::{urllib.parse.quote(response, safe='')}\n"
    )
    log("signed in; starting the tunnel")
    os.execv(args.openvpn, [
        args.openvpn, *common,
        "--auth-user-pass", auth2, "--auth-nocache",
        "--script-security", "2",
        "--route-up", f"{shutil.which('rm')} -f {auth2}",
        *args.openvpn_args,
    ])


if __name__ == "__main__":
    main()
