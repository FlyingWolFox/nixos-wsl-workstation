// Fallback for a click on the tray icon while the add-on isn't connected:
// if a Thunderbird window has the focus, minimize them all out of the
// taskbar; otherwise bring them back and focus the main window.
const ws = workspace.windowList().filter(
  (w) => w.resourceClass === "@CLASS@" && w.normalWindow
);
function inTray(w, yes) {
  w.skipTaskbar = yes;
  w.skipSwitcher = yes;
  w.skipPager = yes;
  w.minimized = yes;
}
if (ws.length) {
  if (ws.some((w) => w.active)) {
    for (const w of ws) inTray(w, true);
  } else {
    for (const w of ws) inTray(w, false);
    const order = workspace.stackingOrder.filter((w) => ws.includes(w));
    const main = order.filter((w) => !w.caption.startsWith("Write:")).pop() || order.pop();
    if (main) workspace.activeWindow = main;
  }
}
