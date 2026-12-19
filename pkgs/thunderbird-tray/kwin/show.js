// Bring Thunderbird to the front: windows kept out of the taskbar by
// start-hidden.js or toggle.js come back, and the main window (the most
// recently used one that isn't a compose window) is restored and gets the
// focus; under Wayland, Thunderbird can't tell that it's minimized. Other
// windows the user minimized stay minimized.
const ws = workspace.windowList().filter(
  (w) => w.resourceClass === "@CLASS@" && w.normalWindow
);
for (const w of ws) {
  if (w.skipTaskbar) {
    w.skipTaskbar = false;
    w.skipSwitcher = false;
    w.skipPager = false;
    w.minimized = false;
  }
}
const order = workspace.stackingOrder.filter((w) => ws.includes(w));
const main = order.filter((w) => !w.caption.startsWith("Write:")).pop() || order.pop();
if (main) {
  main.minimized = false;
  workspace.activeWindow = main;
}
