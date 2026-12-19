// Bring Thunderbird's windows back from the tray (or forward) and focus the
// main window (the most recently used one that isn't a compose window).
const ws = workspace.windowList().filter(
  (w) => w.resourceClass === "@CLASS@" && w.normalWindow
);
for (const w of ws) w.minimized = false;
const order = workspace.stackingOrder.filter((w) => ws.includes(w));
const main = order.filter((w) => !w.caption.startsWith("Write:")).pop() || order.pop();
if (main) workspace.activeWindow = main;
