// Loaded for the whole session by thunderbird-tray. A minimized Thunderbird
// window is "in the tray": out of the taskbar, the task switcher and the
// pager. Unminimized (from the tray icon, or Thunderbird raising it), it's
// a normal window again.
function track(w) {
  if (w.resourceClass !== "@CLASS@" || !w.normalWindow) return;
  function sync() {
    const inTray = w.minimized;
    w.skipTaskbar = inTray;
    w.skipSwitcher = inTray;
    w.skipPager = inTray;
  }
  w.minimizedChanged.connect(sync);
  sync();
}
workspace.windowList().forEach(track);
workspace.windowAdded.connect(track);
