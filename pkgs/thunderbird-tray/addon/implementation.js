/* Experiment API (privileged): close-to-tray for Thunderbird on Linux,
 * where Thunderbird has none. Closing the last visible main window
 * (mail:3pane) hides it natively instead (the window is unmapped: no
 * taskbar entry, not minimized); the tray icon shows it again. File > Quit
 * still quits: it doesn't go through the window's close event. */

var { ExtensionCommon } = ChromeUtils.importESModule(
  "resource://gre/modules/ExtensionCommon.sys.mjs"
);
var { ExtensionSupport } = ChromeUtils.importESModule(
  "resource:///modules/ExtensionSupport.sys.mjs"
);

const LISTENER = "thunderbird-tray";

function baseWindow(win) {
  return win.docShell.treeOwner.QueryInterface(Ci.nsIBaseWindow);
}

function mainWindows() {
  return [...Services.wm.getEnumerator("mail:3pane")].filter((w) => !w.closed);
}

function isShown(win) {
  return baseWindow(win).visibility && win.windowState != win.STATE_MINIMIZED;
}

function hide(win) {
  baseWindow(win).visibility = false;
}

function show(win) {
  baseWindow(win).visibility = true;
  if (win.windowState == win.STATE_MINIMIZED) {
    win.restore();
  }
  win.focus();
}

function onClose(event) {
  const win = event.currentTarget;
  // Another visible main window: this one may close as usual.
  if (mainWindows().some((w) => w != win && baseWindow(w).visibility)) {
    return;
  }
  event.preventDefault();
  hide(win);
}

this.trayWindows = class extends ExtensionCommon.ExtensionAPI {
  onShutdown(isAppShutdown) {
    if (isAppShutdown) {
      return;
    }
    ExtensionSupport.unregisterWindowListener(LISTENER);
    // Disabled, removed or updated: leave no window hidden.
    for (const win of mainWindows()) {
      win.removeEventListener("close", onClose);
      if (!baseWindow(win).visibility) {
        show(win);
      }
    }
  }

  getAPI(context) {
    return {
      trayWindows: {
        async install() {
          ExtensionSupport.registerWindowListener(LISTENER, {
            chromeURLs: ["chrome://messenger/content/messenger.xhtml"],
            onLoadWindow(win) {
              win.addEventListener("close", onClose);
            },
            onUnloadWindow(win) {
              win.removeEventListener("close", onClose);
            },
          });
        },
        async hide() {
          mainWindows().forEach(hide);
        },
        async show() {
          mainWindows().forEach(show);
        },
        async toggle() {
          const wins = mainWindows();
          const focused = Services.focus.activeWindow;
          if (wins.some((w) => w == focused && isShown(w))) {
            wins.forEach(hide);
            return "hidden";
          }
          wins.forEach(show);
          return "shown";
        },
      },
    };
  }
};
