// One click on the tray icon: if a Thunderbird window has the focus, send
// them all to the tray; otherwise bring them all back and focus the main
// window (the most recently used one that isn't a compose window).
const ws = workspace.windowList().filter(
  (w) => w.resourceClass === "@CLASS@" && w.normalWindow
);
if (ws.length) {
  if (ws.some((w) => w.active)) {
    for (const w of ws) w.minimized = true;
  } else {
    for (const w of ws) w.minimized = false;
    const order = workspace.stackingOrder.filter((w) => ws.includes(w));
    const main = order.filter((w) => !w.caption.startsWith("Write:")).pop() || order.pop();
    if (main) workspace.activeWindow = main;
  }
}
