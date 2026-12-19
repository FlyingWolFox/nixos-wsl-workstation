// Sends the number of new messages (Thunderbird's "new" flag, which the
// new-mail alert uses; not unread) to the thunderbird-tray native host,
// which passes it to the tray icon. Recounted on every folder change, a
// moment after the last one.
let port = null;
let timer = null;

function connect() {
  port = messenger.runtime.connectNative("thunderbird_tray");
  port.onDisconnect.addListener(() => {
    port = null;
    setTimeout(connect, 30000);
  });
  recount();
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
connect();
