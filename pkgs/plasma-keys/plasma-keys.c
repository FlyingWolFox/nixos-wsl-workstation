// plasma-keys.exe: keyboard helper for the Plasma desktop shown by msrdc in
// RemoteApp mode (krdp-vsock-shared-window.patch). Windows keeps Meta, Alt+Tab
// and similar keys for itself when the focused window is a RemoteApp window,
// so they never reach Plasma. While the Plasma window has focus, this program
// takes them with a low-level keyboard hook and sends them over a Hyper-V
// socket to krdp (krdp-keys-side-channel.patch), which injects them as if
// msrdc had sent them.
//
//   plasma-keys.exe <VM-ID> <service GUID>    (password in PLASMA_KEYS_PASSWORD)
//
// Taken while Plasma has focus: Meta (and every key while Meta is held),
// Alt+Tab, Alt+Esc, Alt+F4, Ctrl+Esc. Meta+Shift+Down minimizes the Plasma
// window (Meta+Down goes to Plasma now). Also brings the window to the front
// once when it appears (msrdc started from WSL cannot take the focus itself).
// Exits when the msrdc process showing the window exits, or when a newer
// helper takes over. Not when the window goes away: after sleep msrdc shows a
// "disconnected" dialog in its place, and its Reconnect brings the window back
// in the same process.
// Log: %TEMP%\plasma-keys.log.
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

// From hvsocket.h (not in MinGW).
#define AF_HYPERV 34
#define HV_PROTOCOL_RAW 1
typedef struct {
    ADDRESS_FAMILY Family;
    USHORT Reserved;
    GUID VmId;
    GUID ServiceId;
} SOCKADDR_HV;

// RDP keyboard flags (as krdp's InputHandler expects them).
#define KBD_FLAGS_EXTENDED 0x0100
#define KBD_FLAGS_RELEASE 0x8000

static FILE *g_log;
static HWND g_plasma;          // the Plasma window, once found
static DWORD g_plasmaPid;
static BOOL g_metaDown;        // Meta held while Plasma had focus
// Key-downs we took, so their key-ups are ours too: TAKEN_FORWARDED went to
// krdp, TAKEN_LOCAL was handled here (Meta+Shift+Down).
enum { NOT_TAKEN, TAKEN_FORWARDED, TAKEN_LOCAL };
static BYTE g_taken[256];
static UINT16 g_takenScan[256], g_takenFlags[256]; // of TAKEN_FORWARDED keys
static HHOOK g_hook;
static HHOOK g_mouseHook;
// Our own record of which keys are held: keys we take never reach Windows'
// key state, so GetAsyncKeyState() would miss e.g. Shift pressed after Meta.
static BOOL g_down[256];

// Records for the sender thread (the hook must return quickly).
#define QUEUE 1024
static UINT32 g_queue[QUEUE];
static volatile LONG g_head, g_tail;
static HANDLE g_queueEvent;
static SOCKET g_socket = INVALID_SOCKET;
static GUID g_vmId, g_serviceId;
static char g_password[256];

static void logmsg(const char *fmt, ...)
{
    if (!g_log)
        return;
    SYSTEMTIME t;
    GetLocalTime(&t);
    fprintf(g_log, "%02d:%02d:%02d.%03d ", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(g_log, fmt, ap);
    va_end(ap);
    fputc('\n', g_log);
    fflush(g_log);
}

static BOOL parseGuid(const char *s, GUID *g)
{
    unsigned long d1;
    unsigned int d2, d3, b[8];
    if (sscanf(s, "%8lx-%4x-%4x-%2x%2x-%2x%2x%2x%2x%2x%2x", &d1, &d2, &d3, &b[0], &b[1], &b[2], &b[3], &b[4], &b[5], &b[6], &b[7]) != 11)
        return FALSE;
    g->Data1 = d1;
    g->Data2 = (USHORT)d2;
    g->Data3 = (USHORT)d3;
    for (int i = 0; i < 8; i++)
        g->Data4[i] = (BYTE)b[i];
    return TRUE;
}

static BOOL isPlasmaWindow(HWND hwnd)
{
    if (!hwnd)
        return FALSE;
    if (hwnd == g_plasma && IsWindow(hwnd))
        return TRUE;
    WCHAR title[64];
    if (GetWindowTextW(hwnd, title, 64) <= 0 || wcsncmp(title, L"Plasma", 6) != 0)
        return FALSE;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!p)
        return FALSE;
    WCHAR image[MAX_PATH];
    DWORD n = MAX_PATH;
    BOOL ok = QueryFullProcessImageNameW(p, 0, image, &n);
    CloseHandle(p);
    if (!ok)
        return FALSE;
    const WCHAR *base = wcsrchr(image, L'\\');
    if (!base || _wcsicmp(base + 1, L"msrdc.exe") != 0)
        return FALSE;
    g_plasma = hwnd;
    g_plasmaPid = pid;
    return TRUE;
}

static BOOL CALLBACK findPlasma(HWND hwnd, LPARAM found)
{
    if (IsWindowVisible(hwnd) && isPlasmaWindow(hwnd)) {
        *(HWND *)found = hwnd;
        return FALSE;
    }
    return TRUE;
}

static void enqueue(UINT16 code, UINT16 flags)
{
    LONG head = g_head;
    LONG next = (head + 1) % QUEUE;
    if (next == g_tail)
        return; // full: drop
    g_queue[head] = (UINT32)code | ((UINT32)flags << 16);
    g_head = next;
    SetEvent(g_queueEvent);
}

static BOOL g_logKeys; // PLASMA_KEYS_LOG=1: log every forwarded key

static void forward(const KBDLLHOOKSTRUCT *k)
{
    if (g_logKeys)
        logmsg("forward vk 0x%02lx scan 0x%02lx %s", k->vkCode, k->scanCode, (k->flags & LLKHF_UP) ? "up" : "down");
    UINT16 flags = 0;
    if (k->flags & LLKHF_EXTENDED)
        flags |= KBD_FLAGS_EXTENDED;
    if (k->flags & LLKHF_UP)
        flags |= KBD_FLAGS_RELEASE;
    enqueue((UINT16)(k->scanCode & 0xff), flags);
}

static LRESULT CALLBACK hook(int code, WPARAM wParam, LPARAM lParam)
{
    if (code != HC_ACTION)
        return CallNextHookEx(g_hook, code, wParam, lParam);
    const KBDLLHOOKSTRUCT *k = (const KBDLLHOOKSTRUCT *)lParam;
    if (k->flags & LLKHF_INJECTED)
        return CallNextHookEx(g_hook, code, wParam, lParam);
    const BOOL up = (k->flags & LLKHF_UP) != 0;
    const DWORD vk = k->vkCode & 0xff;
    g_down[vk] = !up;
    const BOOL shift = g_down[VK_LSHIFT] || g_down[VK_RSHIFT] || g_down[VK_SHIFT];
    const BOOL ctrl = g_down[VK_LCONTROL] || g_down[VK_RCONTROL] || g_down[VK_CONTROL];

    // The key-up of a key-down we took is ours too, wherever the focus is now.
    if (up && g_taken[vk] != NOT_TAKEN) {
        if (g_taken[vk] == TAKEN_FORWARDED)
            forward(k);
        g_taken[vk] = NOT_TAKEN;
        if (vk == VK_LWIN || vk == VK_RWIN)
            g_metaDown = FALSE;
        return 1;
    }
    if (up || !isPlasmaWindow(GetForegroundWindow()))
        return CallNextHookEx(g_hook, code, wParam, lParam);

    const BOOL alt = (k->flags & LLKHF_ALTDOWN) != 0;
    BOOL take = FALSE;
    if (vk == VK_LWIN || vk == VK_RWIN) {
        g_metaDown = TRUE;
        take = TRUE;
    } else if (g_metaDown && vk == VK_DOWN && shift) {
        // Our own: minimize the Plasma window (Meta+Down is Plasma's now;
        // Ctrl+Alt+Home never arrives, msrdc keeps its own hotkeys). As a
        // system command, like a user minimize, so msrdc tells krdp.
        logmsg("Meta+Shift+Down: minimize");
        // Modifiers pressed before Meta went to krdp through msrdc; their
        // key-ups will go to whatever window comes up next. Release them in
        // Plasma now, or KWin keeps them held (Shift stuck, 2026-11-08).
        static const struct { BYTE vk; UINT16 scan, flags; } mods[] = {
            { VK_LSHIFT, 0x2a, 0 }, { VK_RSHIFT, 0x36, 0 },
            { VK_LCONTROL, 0x1d, 0 }, { VK_RCONTROL, 0x1d, KBD_FLAGS_EXTENDED },
            { VK_LMENU, 0x38, 0 }, { VK_RMENU, 0x38, KBD_FLAGS_EXTENDED },
        };
        for (int i = 0; i < (int)(sizeof(mods) / sizeof(mods[0])); i++) {
            if (g_down[mods[i].vk] && g_taken[mods[i].vk] == NOT_TAKEN)
                enqueue(mods[i].scan, mods[i].flags | KBD_FLAGS_RELEASE);
        }
        PostMessageW(g_plasma, WM_SYSCOMMAND, SC_MINIMIZE, 0);
        g_taken[vk] = TAKEN_LOCAL;
        return 1;
    } else if (g_metaDown) {
        take = TRUE; // Meta+anything goes to Plasma as a whole
    } else if (alt && (vk == VK_TAB || vk == VK_ESCAPE || vk == VK_F4)) {
        take = TRUE; // Alt itself already went through msrdc
    } else if (ctrl && !alt && vk == VK_ESCAPE) {
        take = TRUE;
    }
    if (!take)
        return CallNextHookEx(g_hook, code, wParam, lParam);
    g_taken[vk] = TAKEN_FORWARDED;
    g_takenScan[vk] = (UINT16)(k->scanCode & 0xff);
    g_takenFlags[vk] = (k->flags & LLKHF_EXTENDED) ? KBD_FLAGS_EXTENDED : 0;
    forward(k);
    return 1;
}

/* Wheel events over the Plasma window go to krdp over the side channel
 * with their full delta, and msrdc never sees them: RDP's wheel field is 9
 * bits, so msrdc clamped every event to +-255 and cut the top off touchpad
 * flicks (Windows' inertia sends up to ~2500 per event; 2026-11-09).
 * Records 0xFFFF (vertical) / 0xFFFE (horizontal), delta as int16. The
 * window under the cursor counts, as Windows scrolls that one; without a
 * connection to krdp msrdc keeps them. */
static LRESULT CALLBACK mouseHook(int code, WPARAM wParam, LPARAM lParam)
{
    if (code == HC_ACTION && (wParam == WM_MOUSEWHEEL || wParam == WM_MOUSEHWHEEL) && g_socket != INVALID_SOCKET) {
        const MSLLHOOKSTRUCT *m = (const MSLLHOOKSTRUCT *)lParam;
        if (!(m->flags & LLMHF_INJECTED) && isPlasmaWindow(GetAncestor(WindowFromPoint(m->pt), GA_ROOT))) {
            const short delta = (short)HIWORD(m->mouseData);
            if (g_logKeys)
                logmsg("wheel %s %d", wParam == WM_MOUSEWHEEL ? "v" : "h", delta);
            enqueue(wParam == WM_MOUSEWHEEL ? 0xFFFF : 0xFFFE, (UINT16)delta);
            return 1;
        }
    }
    return CallNextHookEx(g_mouseHook, code, wParam, lParam);
}

static BOOL connectKrdp(void)
{
    SOCKET s = socket(AF_HYPERV, SOCK_STREAM, HV_PROTOCOL_RAW);
    if (s == INVALID_SOCKET)
        return FALSE;
    SOCKADDR_HV addr = { 0 };
    addr.Family = AF_HYPERV;
    addr.VmId = g_vmId;
    addr.ServiceId = g_serviceId;
    if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        closesocket(s);
        return FALSE;
    }
    char line[300];
    int n = snprintf(line, sizeof(line), "%s\n", g_password);
    if (send(s, line, n, 0) != n) {
        closesocket(s);
        return FALSE;
    }
    g_socket = s;
    logmsg("connected to krdp");
    return TRUE;
}

static DWORD WINAPI sender(LPVOID unused)
{
    (void)unused;
    for (;;) {
        WaitForSingleObject(g_queueEvent, 1000);
        while (g_tail != g_head) {
            UINT32 rec = g_queue[g_tail];
            g_tail = (g_tail + 1) % QUEUE;
            if (g_socket == INVALID_SOCKET && !connectKrdp())
                continue; // dropped; krdp not reachable
            unsigned char b[4] = { rec & 0xff, (rec >> 8) & 0xff, (rec >> 16) & 0xff, (rec >> 24) & 0xff };
            // A connection krdp dropped (e.g. across sleep) fails on the next
            // send: reconnect and send this record again, once.
            for (int attempt = 0; attempt < 2; attempt++) {
                if (send(g_socket, (const char *)b, 4, 0) == 4)
                    break;
                logmsg("send failed (%d), reconnecting", WSAGetLastError());
                closesocket(g_socket);
                g_socket = INVALID_SOCKET;
                if (attempt == 1 || !connectKrdp())
                    break;
            }
        }
    }
    return 0;
}

// Bring a window to the front from a background process: Windows allows it
// right after (synthetic) keyboard input.
static void bringToFront(HWND hwnd)
{
    INPUT in[2] = { 0 };
    in[0].type = in[1].type = INPUT_KEYBOARD;
    in[0].ki.wVk = in[1].ki.wVk = VK_MENU;
    in[1].ki.dwFlags = KEYEVENTF_KEYUP;
    SendInput(2, in, sizeof(INPUT));
    SetForegroundWindow(hwnd);
}

int WINAPI WinMain(HINSTANCE inst, HINSTANCE prev, LPSTR cmd, int show)
{
    (void)inst;
    (void)prev;
    (void)cmd;
    (void)show;
    char path[MAX_PATH];
    if (GetTempPathA(MAX_PATH, path)) {
        strncat(path, "plasma-keys.log", MAX_PATH - strlen(path) - 1);
        g_log = fopen(path, "a");
    }
    if (__argc < 3 || !parseGuid(__argv[1], &g_vmId) || !parseGuid(__argv[2], &g_serviceId)) {
        logmsg("usage: plasma-keys.exe <VM-ID> <service GUID>");
        return 2;
    }
    const char *pw = getenv("PLASMA_KEYS_PASSWORD");
    if (!pw || !*pw) {
        logmsg("PLASMA_KEYS_PASSWORD is not set");
        return 2;
    }
    strncpy(g_password, pw, sizeof(g_password) - 1);
    g_logKeys = getenv("PLASMA_KEYS_LOG") != NULL;

    // One helper per desktop session. A new one takes over from a running one
    // (which may be about to give up waiting, or hold the VM ID and password
    // of an earlier WSL boot): it signals the quit event and waits for the
    // mutex.
    HANDLE quit = CreateEventW(NULL, TRUE, FALSE, L"Local\\plasma-keys-quit");
    HANDLE mutex = CreateMutexW(NULL, FALSE, L"Local\\plasma-keys");
    if (!quit || !mutex) {
        logmsg("CreateEvent/CreateMutex failed: %lu", GetLastError());
        return 1;
    }
    if (WaitForSingleObject(mutex, 0) == WAIT_TIMEOUT) {
        logmsg("taking over from the running helper");
        SetEvent(quit);
        if (WaitForSingleObject(mutex, 5000) == WAIT_TIMEOUT) {
            logmsg("the running helper did not exit");
            return 1;
        }
    }
    ResetEvent(quit);

    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    g_queueEvent = CreateEventW(NULL, FALSE, FALSE, NULL);
    CreateThread(NULL, 0, sender, NULL, 0, NULL);
    connectKrdp();

    g_hook = SetWindowsHookExW(WH_KEYBOARD_LL, hook, GetModuleHandleW(NULL), 0);
    if (!g_hook) {
        logmsg("SetWindowsHookEx failed: %lu", GetLastError());
        return 1;
    }
    g_mouseHook = SetWindowsHookExW(WH_MOUSE_LL, mouseHook, GetModuleHandleW(NULL), 0);
    logmsg("started%s", g_mouseHook ? "" : " (no wheel hook)");

    // Message loop (the hook needs it); a timer watches the window, the quit
    // event hands over to a newer helper. Waits up to 10 minutes for the
    // first window (msrdc may sit on a security prompt); after that the
    // helper lives as long as the msrdc process that showed it.
    SetTimer(NULL, 0, 500, NULL);
    BOOL seen = FALSE, visible = FALSE;
    DWORD started = GetTickCount(), lastSeen = started;
    HANDLE msrdc = NULL; // the process showing the Plasma window
    DWORD msrdcPid = 0;
    MSG msg;
    BOOL done = FALSE;
    while (!done) {
        HANDLE waits[2] = { quit, msrdc };
        DWORD r = MsgWaitForMultipleObjects(msrdc ? 2 : 1, waits, FALSE, INFINITE, QS_ALLINPUT);
        if (r == WAIT_OBJECT_0) {
            logmsg("a newer helper took over, exiting");
            break;
        }
        if (msrdc && r == WAIT_OBJECT_0 + 1) {
            logmsg("msrdc (pid %lu) exited, exiting", msrdcPid);
            break;
        }
        // Drain the queue: the wait only reports messages that are new.
        while (!done && PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                done = TRUE;
            } else if (msg.message != WM_TIMER) {
                DispatchMessageW(&msg);
            } else {
                HWND found = NULL;
                EnumWindows(findPlasma, (LPARAM)&found);
                if (found) {
                    DWORD pid = 0;
                    GetWindowThreadProcessId(found, &pid);
                    if (pid != msrdcPid) {
                        if (msrdc)
                            CloseHandle(msrdc);
                        msrdc = OpenProcess(SYNCHRONIZE, FALSE, pid);
                        msrdcPid = pid;
                        if (!msrdc)
                            logmsg("OpenProcess(msrdc %lu) failed: %lu; exiting 10 s after the window goes", pid, GetLastError());
                    }
                    if (!seen) {
                        logmsg("Plasma window found (msrdc pid %lu)", pid);
                        bringToFront(found);
                    } else if (!visible) {
                        logmsg("Plasma window back");
                    }
                    seen = visible = TRUE;
                    lastSeen = GetTickCount();
                } else {
                    if (visible)
                        logmsg("Plasma window gone, waiting for msrdc");
                    visible = FALSE;
                    // The helper may outlive this window now: don't let a
                    // reused handle pass isPlasmaWindow's shortcut.
                    g_plasma = NULL;
                    if (!seen ? GetTickCount() - started > 600000
                              : !msrdc && GetTickCount() - lastSeen > 10000) {
                        logmsg("no Plasma window, exiting");
                        done = TRUE;
                    }
                }
            }
        }
    }
    if (msrdc)
        CloseHandle(msrdc);
    UnhookWindowsHookEx(g_hook);
    if (g_mouseHook)
        UnhookWindowsHookEx(g_mouseHook);
    // Keys we took and still hold would stay pressed in Plasma: release
    // them (krdp also does on disconnect) and give the sender a moment.
    for (int vk = 0; vk < 256; vk++) {
        if (g_taken[vk] == TAKEN_FORWARDED)
            enqueue(g_takenScan[vk], g_takenFlags[vk] | KBD_FLAGS_RELEASE);
    }
    for (int i = 0; i < 25 && g_tail != g_head; i++)
        Sleep(20);
    ReleaseMutex(mutex);
    return 0;
}
