// Reports raw tab/window focus events to the UberTabber app over a local
// WebSocket, and performs "activate tab" commands sent back by the app.
// No history logic lives here; the app owns that.

const PORT = 47821;
let ws = null;

// Each Chrome profile runs its own copy of this extension. A random ID saved in
// the profile's storage tells them apart for good; the signed-in email lets the
// app find the profile's avatar.
let profileId = null;
let profileEmail = "";

async function loadProfile() {
  const stored = await chrome.storage.local.get("profileId");
  profileId = stored.profileId || crypto.randomUUID();
  if (!stored.profileId) await chrome.storage.local.set({ profileId });
  const info = await chrome.identity.getProfileUserInfo({ accountStatus: "ANY" }).catch(() => null);
  profileEmail = (info && info.email) || "";
}

function connect() {
  if (!profileId) return;
  if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) return;
  ws = new WebSocket(`ws://127.0.0.1:${PORT}`);
  ws.onopen = sendSnapshot;
  ws.onmessage = (e) => handleCommand(JSON.parse(e.data));
  ws.onclose = () => { ws = null; };
}

function send(msg) {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify(msg));
  } else {
    connect();
  }
}

function tabInfo(tab) {
  return {
    id: tab.id,
    windowId: tab.windowId,
    index: tab.index,
    title: tab.title,
    url: tab.url,
    favIconUrl: tab.favIconUrl,
    active: tab.active,
    profile: profileId,
  };
}

// Full state on every (re)connect, so the app never depends on events missed
// while it wasn't running.
async function sendSnapshot() {
  const tabs = await chrome.tabs.query({});
  const win = await chrome.windows.getLastFocused().catch(() => null);
  send({
    type: "snapshot",
    profile: profileId,
    email: profileEmail,
    tabs: tabs.map(tabInfo),
    focusedWindowId: win && win.focused ? win.id : null,
    lastFocusedWindowId: win ? win.id : null,
  });
  // The app may have restarted, so report icons again.
  iconKeys.clear();
  tabs.forEach(findIcon);
}

// --- Large site icons ---
// Chrome's favicon is usually 16-32px. Look for the bigger icons sites publish
// for phones (apple-touch-icon, web app manifest) and report the largest.
// Keyed by the tab's favicon, not its origin: Google Maps and Search share
// www.google.com but have different favicons (and different large icons).

const iconKeys = new Set();  // favicons already looked up since the worker started

// Sites that publish no large icon at all, by favicon URL. Hand-made; add more
// as you notice them.
const KNOWN_ICONS = {
  // Google Search: only a 32px favicon, no touch icon or manifest.
  "https://www.gstatic.com/images/branding/searchlogo/ico/favicon.ico":
    "https://www.gstatic.com/images/branding/productlogos/googleg/v6/web-512dp/logo_googleg_color_1x_web_512dp.png",
};

function collectIconLinks() {  // runs inside the page
  const links = [...document.querySelectorAll(
    'link[rel~="icon"], link[rel="apple-touch-icon"], link[rel="apple-touch-icon-precomposed"]')];
  return {
    icons: links.map((l) => ({
      href: l.href,
      size: parseInt(l.sizes?.value) || (l.rel.includes("apple-touch-icon") ? 180 : 0),
      type: l.type,
    })),
    manifest: document.querySelector('link[rel="manifest"]')?.href,
  };
}

const isRaster = (icon) => !/svg/.test(icon.type || "") && !/\.svg(\?|$)/.test(icon.href);

async function findIcon(tab) {
  if (!/^https?:/.test(tab.url || "")) return;
  const key = tab.favIconUrl;  // not known yet while loading; onUpdated retries
  if (!key || iconKeys.has(key)) return;
  iconKeys.add(key);
  const origin = new URL(tab.url).origin;

  let candidates = [];
  try {
    const [{ result }] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: collectIconLinks });
    candidates = result.icons;
    if (result.manifest) {
      const manifest = await (await fetch(result.manifest)).json();
      for (const icon of manifest.icons || []) {
        candidates.push({
          href: new URL(icon.src, result.manifest).href,
          size: parseInt(icon.sizes) || 0,
          type: icon.type,
        });
      }
    }
  } catch {
    // Discarded tabs, Chrome Web Store pages, bad manifests: fall through.
  }

  let best = candidates.filter(isRaster).sort((a, b) => b.size - a.size)[0];
  if ((!best || best.size < 64) && KNOWN_ICONS[key]) best = { href: KNOWN_ICONS[key], size: 512 };
  if (!best || best.size < 64) {
    const guess = `${origin}/apple-touch-icon.png`;
    const res = await fetch(guess, { method: "HEAD" }).catch(() => null);
    if (res && res.ok && (res.headers.get("content-type") || "").startsWith("image/")) {
      best = { href: guess, size: 180 };
    }
  }
  if (best && best.size >= 64) send({ type: "siteIcon", favIconUrl: key, origin, iconUrl: best.href, size: best.size });
}

async function handleCommand(cmd) {
  // Commands go to every profile; act only on our own tabs.
  if (cmd.profile && cmd.profile !== profileId) return;
  if (cmd.cmd === "activate") activate(cmd);
  if (cmd.cmd === "close") chrome.tabs.remove(cmd.tabId).catch(() => {});
  if (cmd.cmd === "newTab") newTab(cmd);
}

// A new tab in the window the app names (the most recent tab's), or the last
// focused one if that window is gone, or a new window if there are none.
async function newTab({ windowId }) {
  let win = windowId != null ? await chrome.windows.get(windowId).catch(() => null) : null;
  if (!win) win = await chrome.windows.getLastFocused({ windowTypes: ["normal"] }).catch(() => null);
  if (!win) {
    await chrome.windows.create({ focused: true }).catch(() => {});
    return;
  }
  await chrome.tabs.create({ windowId: win.id }).catch(() => {});
  await chrome.windows.update(win.id, { focused: true }).catch(() => {});
}

// Switch to a tab. Tabs left alone for a while can be unloaded by Chrome and
// come back with a new ID, so if the ID is gone, look for the same page by URL
// and tell the app the new ID. If it's really gone, say so and resync.
async function activate({ tabId, url }) {
  let tab = await chrome.tabs.get(tabId).catch(() => null);
  if (!tab && url) {
    tab = (await chrome.tabs.query({})).find((t) => t.url === url) || null;
    if (tab) send({ type: "tabReplaced", oldTabId: tabId, tab: tabInfo(tab) });
  }
  if (!tab) {
    send({ type: "activateFailed", tabId, url });
    sendSnapshot();
    return;
  }
  await chrome.tabs.update(tab.id, { active: true }).catch(() => {});
  await chrome.windows.update(tab.windowId, { focused: true }).catch(() => {});
}

// Chrome swaps in a new tab ID when it unloads or reloads a tab in the background.
chrome.tabs.onReplaced.addListener(async (addedTabId, removedTabId) => {
  const tab = await chrome.tabs.get(addedTabId).catch(() => null);
  if (tab) send({ type: "tabReplaced", oldTabId: removedTabId, tab: tabInfo(tab) });
});

chrome.tabs.onActivated.addListener(async ({ tabId }) => {
  const tab = await chrome.tabs.get(tabId);
  send({ type: "tabActivated", tab: tabInfo(tab) });
  findIcon(tab);
});

chrome.windows.onFocusChanged.addListener(async (windowId) => {
  if (windowId === chrome.windows.WINDOW_ID_NONE) {
    send({ type: "chromeBlurred" });
    return;
  }
  const [tab] = await chrome.tabs.query({ active: true, windowId });
  if (tab) send({ type: "windowFocused", windowId, tab: tabInfo(tab) });
});

chrome.tabs.onUpdated.addListener((tabId, change, tab) => {
  if (change.title || change.url || change.favIconUrl) {
    send({ type: "tabUpdated", tab: tabInfo(tab) });
  }
  if (change.status === "complete" || change.favIconUrl) findIcon(tab);
});

chrome.tabs.onRemoved.addListener((tabId, { windowId }) => {
  send({ type: "tabRemoved", tabId, windowId });
});

// The alarm wakes the service worker to retry when the app wasn't running.
// The ping keeps an open socket (and so the worker) alive.
chrome.alarms.create("reconnect", { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(connect);
setInterval(() => send({ type: "ping" }), 20000);

loadProfile().then(connect);
