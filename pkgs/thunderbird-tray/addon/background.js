// Talks to the thunderbird-tray icon through its native-messaging host:
// - sends the number of new messages (Thunderbird's "new" flag, which the
//   new-mail alert uses; not unread), recounted a moment after any folder
//   change;
// - carries out the icon's commands (toggle, show, hide) on the main
//   windows, and replies with what it did.
let port = null;
let timer = null;

function connect() {
  port = messenger.runtime.connectNative("thunderbird_tray");
  port.onMessage.addListener(onCommand);
  port.onDisconnect.addListener(() => {
    port = null;
    setTimeout(connect, 30000);
  });
  recount();
}

async function onCommand(message) {
  const cmd = message && message.cmd;
  if (!["toggle", "show", "hide"].includes(cmd)) {
    return;
  }
  const result = await messenger.trayWindows[cmd]();
  if (port) {
    port.postMessage({ reply: cmd, result: result || cmd });
  }
}

async function recount() {
  const folders = await messenger.folders.query({
    hasNewMessages: true,
    isUnified: false,
    isVirtual: false,
    isTag: false,
  });
  let count = 0;
  for (const folder of folders) {
    const info = await messenger.folders.getFolderInfo(folder.id);
    count += info.newMessageCount || 0;
  }
  if (port) port.postMessage({ new: count });
}

function schedule() {
  clearTimeout(timer);
  timer = setTimeout(recount, 500);
}

// New mail changes a folder's newMessageCount, which fires this too.
messenger.folders.onFolderInfoChanged.addListener(schedule);
messenger.trayWindows.install().then(connect);
