// thunderbird-tray is quitting: windows in the tray go back to the taskbar
// (still minimized), so they stay reachable.
for (const w of workspace.windowList()) {
  if (w.resourceClass === "@CLASS@" && w.normalWindow) {
    w.skipTaskbar = false;
    w.skipSwitcher = false;
    w.skipPager = false;
  }
}
