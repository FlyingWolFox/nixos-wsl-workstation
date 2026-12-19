// Loaded by thunderbird-tray for the first seconds after it starts
// Thunderbird: the first window goes to the tray and stays there, through
// Thunderbird's own raise on startup (it asks for attention).
function keepHidden(w) {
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
