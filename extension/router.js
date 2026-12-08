// Routes new tabs to the profile that the user's link-routing rules name, and serves the options page's rule editing
// and profile identification. The service worker loads this file after background.js defines NATIVE_HOST. See
// docs/link-routing-design.md for the design and its safeguards.
const FRESH_TAB_MS = 5000;
const MAX_FRESH_URL_CHANGES = 3;
// A client redirect follows its page within moments, but a person needs longer to read the page and click a link.
// ponytail: a timing heuristic, track navigation transitions if a slow redirect page needs routing.
const REDIRECT_WINDOW_MS = 1000;
// Chrome restores tabs while the extension starts, and a profile that receives URLs before Chrome restores it
// loses its restored tabs. So nothing is routed or sent to ProfileBar during this period.
const STARTUP_MS = 3000;
const UPDATE_REQUIRED = { ok: false, error: "update-required", message: "Update ProfileBar to use link routing." };
const routerStartedAt = Date.now();

// status is "connecting", "connected", "update-required" (an older ProfileBar), or "unavailable".
// ruleError says that Chrome rejected the request-blocking rules, which leaves the previous ones in place.
const routing = { status: "connecting", profileDirectory: null, settings: null, settingsError: null, ruleError: null };
let routingPort = null;
let reconnectDelay = 1000;
let nextRouteRequest = 1;
const routeRequests = new Map(); // request ID -> { tabId, url }
// A fresh tab may still be routed. source is "otherApps", "webPages", or null until Chrome says which. phase is
// "watching", "deciding" while its window type is checked, or "routing" while ProfileBar opens it elsewhere.
const freshTabs = new Map(); // tab ID -> { source, urlChanges, phase, blocked, committed }
const settledTabs = new Set(); // tabs that are no longer fresh, which request blocking skips
const reloadedTabs = new Set(); // tabs reloaded after a block, which are never reloaded again
let ruleUpdate = Promise.resolve();

const routerReady = (async () => {
  ({ profileDirectory: routing.profileDirectory = null } = await chrome.storage.local.get("profileDirectory"));
  for (const tab of await chrome.tabs.query({})) settledTabs.add(tab.id);
  connectRouting();
})();

chrome.tabs.onCreated.addListener((tab) => {
  const fresh = trackNewTab(tab.id);
  const url = tab.pendingUrl || tab.url;
  if (!fresh || !url || url === "about:blank") return;
  // A new tab has only a pending URL. A tab that already shows a page was reopened or duplicated, so it stays.
  if (tab.url || !RoutingRules.isWebUrl(url)) {
    settle(tab.id); // also the new-tab page and other browser pages
    return;
  }
  fresh.source ??= "otherApps";
  void considerTab(tab.id, url);
});

chrome.webNavigation.onCreatedNavigationTarget.addListener(({ tabId, url }) => {
  const fresh = trackNewTab(tabId);
  if (!fresh) return;
  fresh.source = "webPages";
  void considerTab(tabId, url);
});

chrome.tabs.onUpdated.addListener((tabId, { url }) => {
  const fresh = url && freshTabs.get(tabId);
  if (!fresh) return;
  fresh.urlChanges += 1;
  if (fresh.urlChanges > MAX_FRESH_URL_CHANGES) {
    if (fresh.phase !== "routing") settle(tabId);
    return;
  }
  void considerTab(tabId, url);
});

// Once a fresh tab shows a page, later navigation is the user's own unless it follows at once, as a redirect does.
chrome.webNavigation.onCommitted.addListener(({ tabId, frameId }) => {
  const fresh = frameId === 0 && freshTabs.get(tabId);
  if (!fresh || fresh.committed) return;
  fresh.committed = true;
  setTimeout(() => {
    if (freshTabs.get(tabId) === fresh && fresh.phase !== "routing") settle(tabId);
  }, REDIRECT_WINDOW_MS);
});

// Request blocking can stop a tab that is then not routed, so it reloads once blocking skips it.
chrome.webNavigation.onErrorOccurred.addListener(({ tabId, frameId, error }) => {
  if (frameId !== 0 || !error.includes("ERR_BLOCKED_BY_CLIENT")) return;
  const fresh = freshTabs.get(tabId);
  if (fresh && fresh.phase !== "watching") {
    fresh.blocked = true;
    return;
  }
  settle(tabId);
  reloadAfterRuleUpdate(tabId);
});

chrome.tabs.onRemoved.addListener((tabId) => {
  freshTabs.delete(tabId);
  settledTabs.delete(tabId);
  reloadedTabs.delete(tabId);
});

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const handlers = {
    "get-link-routing": async () => ({ ...routing }),
    "save-link-routing": () => saveLinkRouting(message.settings),
    "identify-profiles": () => identifyProfiles(sender.tab),
    "profile-identified": () => rememberProfile(message.profileDirectory),
    "keep-tabs": () => keepTabs(message.tabIds ?? []).then(() => ({ ok: true }), () => ({ ok: false })),
    "open-in-profile": () => openInChosenProfile(sender.tab, message),
  };
  const handler = handlers[message?.type];
  if (!handler) return false;
  void handler().then(sendResponse);
  return true;
});

function trackNewTab(tabId) {
  if (freshTabs.has(tabId)) return freshTabs.get(tabId);
  if (settledTabs.has(tabId)) return null;
  if (Date.now() < routerStartedAt + STARTUP_MS) {
    settle(tabId);
    return null;
  }
  const fresh = { source: null, urlChanges: 0, phase: "watching", blocked: false, committed: false };
  freshTabs.set(tabId, fresh);
  setTimeout(() => {
    if (freshTabs.get(tabId) === fresh && fresh.phase !== "routing") settle(tabId);
  }, FRESH_TAB_MS);
  return fresh;
}

async function considerTab(tabId, url) {
  await routerReady;
  const fresh = freshTabs.get(tabId);
  if (fresh?.phase !== "watching" || !RoutingRules.isWebUrl(url)) return;
  const { source } = fresh;
  if (!source) return; // Chrome may still name the source
  const destination = routeDestination(url, source);
  if (!destination) return; // a redirect may still match
  if (!routing.settings.routeFrom[source]) {
    settle(tabId);
    return;
  }

  fresh.phase = "deciding";
  const canLeave = await canLeaveWhereOpened(tabId);
  fresh.phase = "watching";
  if (freshTabs.get(tabId) !== fresh) return;
  if (fresh.source !== source) {
    void considerTab(tabId, url); // Chrome reported that a page opened the tab while it was checked
    return;
  }
  if (!canLeave || !routingPort) {
    settle(tabId);
    return;
  }
  if (destination === RoutingRules.ASK) {
    void askWhereToOpen(tabId, url);
    return;
  }
  fresh.phase = "routing";
  const requestId = nextRouteRequest++;
  routeRequests.set(requestId, { tabId, url });
  routingPort.postMessage({ type: "route", requestId, url, profileDirectory: destination });
}

// Links from other apps that match no rule go to the fallback profile, if one is set. Links that pages open stay, so
// browsing in a profile isn't pulled into another one.
function routeDestination(url, source) {
  const { settings } = routing;
  if (routing.status !== "connected" || !routing.profileDirectory || !settings) return null;
  if (!RoutingRules.isRoutable(url)) return null; // sign-in sites, which the fallback profile must not take either
  const rule = RoutingRules.winningRule(settings.rules, url);
  const destination = rule ? rule.profileDirectory : source === "otherApps" && settings.fallbackProfileDirectory;
  return destination && destination !== routing.profileDirectory ? destination : null;
}

// The chooser page replaces the tab's page and stays in this profile. A request block from before must not reload it.
// The chooser replaces only a blank tab or the link itself, which a blocked tab still shows. A tab that started
// loading another page while its window was checked keeps that page.
async function askWhereToOpen(tabId, url) {
  reloadedTabs.add(tabId);
  settle(tabId);
  const tab = await chrome.tabs.get(tabId).catch(() => null); // the user may have closed the tab
  const shown = tab?.pendingUrl || tab?.url;
  if (!tab || ![undefined, "", "about:blank", url].includes(shown)) return;
  const chooser = chrome.runtime.getURL(`choose-profile.html#${encodeURIComponent(url)}`);
  await chrome.tabs.update(tabId, { url: chooser }).catch(() => {});
}

// The chooser page in this tab sends the user's choice. Remembering it adds a site rule first, as the Always open
// this site in menu does. The tab changes only while it still shows the chooser, because the user may have gone
// elsewhere in it while ProfileBar opened the link.
async function openInChosenProfile(tab, { url, profileDirectory, remember }) {
  if (!tab || !RoutingRules.isWebUrl(url) || typeof profileDirectory !== "string") return { ok: false };
  try {
    await routerStartupSettled(); // Chrome may have restored the chooser along with the profiles it can open in
    if (remember) {
      const saved = await addSiteRule(url, profileDirectory);
      if (!saved.ok) return saved;
    }
    if (profileDirectory === routing.profileDirectory) {
      await keepTabs([tab.id]); // so an ask rule's request block skips the tab
      if (await stillShows(tab)) await chrome.tabs.update(tab.id, { url });
      return { ok: true };
    }
    const response = await chrome.runtime.sendNativeMessage(NATIVE_HOST, { type: "openURL", profileDirectory, url });
    if (!response?.ok) return { ok: false, message: "ProfileBar could not open the link in that profile. Try again." };
    if (await stillShows(tab)) await chrome.tabs.remove(tab.id).catch(() => {});
    return { ok: true };
  } catch (error) {
    console.debug("Could not open the link in the chosen profile:", error);
    return { ok: false, message: "Open ProfileBar, then try again." };
  }
}

async function stillShows(tab) {
  const current = await chrome.tabs.get(tab.id).catch(() => null);
  return current?.url === tab.url && !current.pendingUrl;
}

// Popups, such as sign-in windows, and links opened into a split view stay where they are.
async function canLeaveWhereOpened(tabId) {
  try {
    const tab = await chrome.tabs.get(tabId);
    if (TabSplits.isSplit(tab)) return false;
    return (await chrome.windows.get(tab.windowId)).type === "normal";
  } catch {
    return false;
  }
}

// The source tab closes only after the destination has opened the URL.
function finishRoute({ requestId, ok }) {
  const route = routeRequests.get(requestId);
  if (!route) return;
  routeRequests.delete(requestId);
  if (ok) {
    void closeRoutedTab(route);
    return;
  }
  settle(route.tabId);
}

// A blocked tab shows its routed URL until someone navigates it, so another URL means the user went elsewhere and
// the tab stays. A tab that loaded, as one sent to the fallback profile does, may have been redirected, so it closes.
async function closeRoutedTab({ tabId, url }) {
  const fresh = freshTabs.get(tabId);
  const tab = await chrome.tabs.get(tabId).catch(() => null);
  if (!tab) return;
  if (fresh?.blocked && (tab.pendingUrl || tab.url) !== url) {
    fresh.blocked = false; // the blocked page is no longer showing, so the tab must not reload
    settle(tabId);
    return;
  }
  await chrome.tabs.remove(tabId).catch(() => {});
}

function settle(tabId) {
  const fresh = freshTabs.get(tabId);
  freshTabs.delete(tabId);
  settledTabs.add(tabId);
  updateBlockRules();
  if (fresh?.blocked) reloadAfterRuleUpdate(tabId);
}

// Request blocking skips the tab once the rule update finishes. The blocked request never reached the server, so the
// page still loads once. Another extension may also block the page, so a tab is reloaded at most once.
function reloadAfterRuleUpdate(tabId) {
  if (reloadedTabs.has(tabId)) return;
  reloadedTabs.add(tabId);
  void ruleUpdate.then(() => chrome.tabs.reload(tabId)).catch(() => {});
}

// Returns a promise that rejects if Chrome refuses the rules. Callers that ignore it still get the error logged.
function updateBlockRules() {
  const update = ruleUpdate.then(async () => {
    const { settings } = routing;
    const active = routing.status === "connected" && routing.profileDirectory && settings
      && (settings.routeFrom.otherApps || settings.routeFrom.webPages);
    const rules = active
      ? RoutingRules.sessionRules(settings.rules, routing.profileDirectory, [chrome.tabs.TAB_ID_NONE, ...settledTabs])
      : [];
    // Session rules outlive the service worker, so the rules to replace come from Chrome.
    const installed = await chrome.declarativeNetRequest.getSessionRules();
    await chrome.declarativeNetRequest.updateSessionRules({ removeRuleIds: installed.map(({ id }) => id), addRules: rules });
    routing.ruleError = null;
  });
  ruleUpdate = update.catch((error) => {
    console.error("Could not update the link-routing rules:", error);
    routing.ruleError = "Chrome could not apply the link-routing rules. Check the rules, then try again.";
  });
  return update;
}

// Another profile routed these URLs here, or a manual move is arriving. A single URL that a tab here already shows
// brings that tab forward. Otherwise the URLs open in this profile's last window. started tells ProfileBar whether
// any tab opened or came forward, because opening the URLs another way would then duplicate them.
async function openArrivals({ requestId, urls, splits }) {
  let ok = false;
  let started = false;
  try {
    if (Array.isArray(urls) && urls.length > 0 && urls.every(RoutingRules.isWebUrl)) {
      if (urls.length === 1 && await bringForwardTabShowing(urls[0])) {
        started = true;
        ok = true;
      } else {
        const window = await chrome.windows.getLastFocused({ windowTypes: ["normal"] });
        const tabIds = [];
        for (const [index, url] of urls.entries()) {
          const tab = await chrome.tabs.create({ windowId: window.id, url: "about:blank", active: index === 0 });
          tabIds.push(tab.id);
          started = true;
          // An old rule could still block the page, so the arrival fails rather than load it.
          await keepTabs([tab.id]).catch(async (error) => {
            await chrome.tabs.remove(tab.id).catch(() => {});
            throw error;
          });
          await chrome.tabs.update(tab.id, { url });
        }
        ok = true;
        await TabSplits.rebuild(tabIds, splits);
        await focusWindow(window);
      }
    }
  } catch (error) {
    console.debug("Could not open the routed tabs in this profile:", error);
  }
  routingPort?.postMessage({ type: "opened", requestId, ok, started });
}

// Brings forward a tab in a normal window that shows or is loading the URL. It reports false when no tab does, or
// when the tab closed or navigated elsewhere before it came forward, so the URL then opens in a new tab. Chrome
// normalises tab URLs, so the URL is too. A fresh tab may still be routed away and closed, so it is never reused.
async function bringForwardTabShowing(url) {
  const { href } = new URL(url);
  const shows = (tab) => (tab?.pendingUrl || tab?.url) === href;
  const tabs = await chrome.tabs.query({ windowType: "normal" });
  const candidate = tabs.find((tab) => !freshTabs.has(tab.id) && shows(tab));
  if (!candidate) return false;
  try {
    await chrome.tabs.update(candidate.id, { active: true });
    await focusWindow(await chrome.windows.get(candidate.windowId));
    return shows(await chrome.tabs.get(candidate.id)); // checked last, just before ProfileBar hears it opened
  } catch {
    return false;
  }
}

function focusWindow(window) {
  return chrome.windows.update(window.id, window.state === "minimized"
    ? { focused: true, state: "normal" }
    : { focused: true }).catch(() => {}); // the tabs are open even if Chrome declines to focus the window
}

// ProfileBar opened these tabs here, so they stay even if a rule names another profile. Request blocking skips
// them once this resolves, so callers open them blank and load their URLs afterwards.
function keepTabs(tabIds) {
  for (const tabId of tabIds) {
    freshTabs.delete(tabId);
    settledTabs.add(tabId);
  }
  return updateBlockRules();
}

function connectRouting() {
  const port = chrome.runtime.connectNative(NATIVE_HOST);
  routingPort = port;
  port.onMessage.addListener((message) => {
    if (message?.type === "settings") {
      routing.status = "connected";
      routing.settings = message.settings ?? null;
      routing.settingsError = message.error ?? null;
      reconnectDelay = 1000;
      void updateBlockRules();
    } else if (message?.type === "routed") {
      finishRoute(message);
    } else if (message?.type === "open") {
      void openArrivals(message);
    } else if (message?.ok === false) {
      routing.status = "update-required"; // an older ProfileBar answered hello as a one-off request
    }
  });
  port.onDisconnect.addListener(() => {
    // Chrome logs the reason as an unchecked error unless it is read. A missing or exited ProfileBar is expected here.
    void chrome.runtime.lastError;
    if (routingPort !== port) return;
    routingPort = null;
    if (routing.status !== "update-required") routing.status = "unavailable";
    failPendingRoutes();
    setTimeout(connectRouting, reconnectDelay);
    reconnectDelay = Math.min(reconnectDelay * 2, 60_000);
  });
  port.postMessage({ type: "hello", profileDirectory: routing.profileDirectory });
}

function failPendingRoutes() {
  for (const requestId of [...routeRequests.keys()]) finishRoute({ requestId, ok: false });
  void updateBlockRules();
}

async function rememberProfile(profileDirectory) {
  if (typeof profileDirectory !== "string" || !profileDirectory) return { ok: false };
  await chrome.storage.local.set({ profileDirectory });
  routing.profileDirectory = profileDirectory;
  const port = routingPort;
  routingPort = null;
  port?.disconnect();
  routing.status = "connecting";
  failPendingRoutes();
  connectRouting();
  return { ok: true };
}

function routerStartupSettled() {
  const remaining = routerStartedAt + STARTUP_MS - Date.now();
  return remaining > 0 ? new Promise((resolve) => setTimeout(resolve, remaining)) : Promise.resolve();
}

// Settings that ask are version 2, as ProfileBar saves them. An older ProfileBar rejects that version, because its
// helper would route a link to a profile directory named ask, and Chrome would create that profile.
async function saveLinkRouting(settings) {
  const asks = settings.fallbackProfileDirectory === RoutingRules.ASK
    || settings.rules.some(({ profileDirectory }) => profileDirectory === RoutingRules.ASK);
  try {
    const response = await chrome.runtime.sendNativeMessage(NATIVE_HOST, {
      type: "saveLinkRouting", settings: { ...settings, version: asks ? 2 : 1 },
    });
    if (response?.ok) return { ok: true };
    if (response?.error === "invalid_request" && routing.status !== "connected") return UPDATE_REQUIRED;
    if (response?.error === "unsupported_version" && asks) {
      return { ok: false, error: "update-required", message: "Update ProfileBar to use Ask each time." };
    }
    return {
      ok: false, error: response?.error ?? "failed", ruleIndex: response?.ruleIndex,
      message: response?.message ?? "ProfileBar could not save the rules.",
    };
  } catch (error) {
    console.debug("ProfileBar could not save the link-routing rules:", error);
    return { ok: false, error: "unavailable", message: "Open ProfileBar, then try again." };
  }
}

// Adds an exact-host rule for the page, replacing any rule for the same host without a path. A rule with a path for
// the page still wins over it, so then nothing is saved.
function addSiteRule(url, profileDirectory) {
  if (!routing.settings) return Promise.resolve(UPDATE_REQUIRED);
  const host = new URL(url).hostname;
  const siteRule = { id: crypto.randomUUID(), kind: "host", host, pathPrefix: "", profileDirectory };
  const rules = routing.settings.rules.filter((rule) => !(rule.kind === "host" && rule.host === host && !rule.pathPrefix));
  rules.push(siteRule);
  // ProfileBar rejects rules for sign-in sites itself, which match no rule here.
  if (RoutingRules.isRoutable(url) && RoutingRules.winningRule(rules, url)?.id !== siteRule.id) {
    return Promise.resolve({
      ok: false, error: "rule-overridden",
      message: "A more specific rule for this page wins, so ProfileBar can’t remember this choice. Change that rule "
        + "in the ProfileBar for Chrome options.",
    });
  }
  return saveLinkRouting({ ...routing.settings, rules });
}

// Each profile's identify page brings that profile's window forward, so the asking tab is brought back afterwards.
async function identifyProfiles(askingTab) {
  try {
    const response = await chrome.runtime.sendNativeMessage(NATIVE_HOST, { type: "identifyProfiles" });
    if (askingTab) {
      await chrome.windows.update(askingTab.windowId, { focused: true }).catch(() => {});
      await chrome.tabs.update(askingTab.id, { active: true }).catch(() => {});
    }
    if (response?.ok) return { ok: true, identified: response.identified, unreachable: response.unreachable };
    return { ok: false, error: response?.error === "invalid_request" ? "update-required" : "failed" };
  } catch (error) {
    console.debug("ProfileBar could not identify the profiles:", error);
    return { ok: false, error: "unavailable" };
  }
}
