// Loaded by thunderbird-tray when it starts Thunderbird in the tray, until
// the add-on hides the window natively: the first window is kept out of
// sight (minimized, and out of the taskbar, task switcher and pager),
// through Thunderbird's own raise on startup (it asks for attention).
function keepHidden(w) {
  w.skipTaskbar = true;
  w.skipSwitcher = true;
  w.skipPager = true;
  w.minimized = true;
  w.demandsAttention = false;
}
function onAdded(w) {
  if (w.resourceClass !== "@CLASS@" || !w.normalWindow) return;
  workspace.windowAdded.disconnect(onAdded);
  keepHidden(w);
  w.minimizedChanged.connect(function () { if (!w.minimized) keepHidden(w); });
  w.demandsAttentionChanged.connect(function () { if (w.demandsAttention) keepHidden(w); });
}
workspace.windowAdded.connect(onAdded);
