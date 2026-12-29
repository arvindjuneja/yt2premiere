// Talks to the desktop app and the browser. Shared by the popup and the background script.
import { describeResult, isSignedIn, netscapeCookies, videoUrl } from "./lib.js";

export const api = globalThis.browser ?? globalThis.chrome;

const APP = "http://127.0.0.1:47823";
const isFirefox = api.runtime.getURL("").startsWith("moz-extension:");

/** Firefox lets the user withhold this; without it every request to the app fails. */
export const APP_ACCESS = { origins: ["http://127.0.0.1/*"] };

/**
 * Asked for only when the sign-in option is switched on. http is included
 * because some sign-in cookies aren't marked Secure and are hidden without it.
 */
export const SIGN_IN_ACCESS = {
  permissions: ["cookies"],
  origins: ["*://*.youtube.com/*"],
  ...(isFirefox && { data_collection: ["authenticationInfo"] }),
};

/** An error whose message is meant for the user. */
class SendError extends Error {}

export async function loadSettings() {
  const { start, signIn } = await api.storage.local.get({ start: true, signIn: false });
  // The permission can be taken back in the browser's settings at any time.
  return { start, signIn: signIn && (await api.permissions.contains(SIGN_IN_ACCESS)) };
}

export function saveSettings(changes) {
  return api.storage.local.set(changes);
}

async function request(path, timeout, options = {}) {
  let response;
  try {
    response = await fetch(APP + path, {
      cache: "no-store",
      credentials: "omit",
      redirect: "error",
      signal: AbortSignal.timeout(timeout),
      ...options,
    });
  } catch (error) {
    throw new SendError(error.name === "TimeoutError"
      ? "The app isn't responding."
      : "The app isn't running. Open YT → Premiere and try again.");
  }
  const body = await response.json().catch(() => null);
  if (!response.ok) throw new SendError(`The app refused the request: ${body?.error ?? response.status}`);
  if (body?.ok !== true) throw new SendError(body?.error ?? "Another program is answering in place of the app.");
  return body;
}

/** "running", "stopped", or "blocked" when the browser withholds access. */
export async function appStatus() {
  if (!(await api.permissions.contains(APP_ACCESS))) return "blocked";
  try {
    await request("/ping", 2000);
    return "running";
  } catch {
    return "stopped";
  }
}

/** The cookie jar of this tab: its Firefox container, or the incognito one. */
async function cookieStoreId(tabId) {
  const tab = await api.tabs.get(tabId);
  if (tab.cookieStoreId) return tab.cookieStoreId;
  const stores = await api.cookies.getAllCookieStores();
  const store = stores.find(({ tabIds }) => tabIds.includes(tabId));
  // Never fall back to the default jar: that could be a different account.
  if (!store) throw new SendError("Couldn't find this tab's YouTube sign-in.");
  return store.id;
}

async function readSignIn(tabId) {
  let cookies;
  try {
    cookies = await api.cookies.getAll({ domain: "youtube.com", storeId: await cookieStoreId(tabId) });
  } catch (error) {
    if (error instanceof SendError) throw error;
    throw new SendError("Couldn't read your YouTube sign-in. Turn the option off to send without it.");
  }
  return isSignedIn(cookies) ? netscapeCookies(cookies) : null;
}

/** Send one video to the app. Always resolves to {kind, text} for the user. */
export async function sendVideo(id, tabId) {
  try {
    const status = await appStatus();
    if (status === "blocked") throw new SendError("Allow access to the app first: click the toolbar button.");
    if (status === "stopped") throw new SendError("The app isn't running. Open YT → Premiere and try again.");

    const settings = await loadSettings();
    const cookies = settings.signIn ? await readSignIn(tabId) : null;
    const result = await request("/add", 10000, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ urls: [videoUrl(id)], start: settings.start, ...(cookies && { cookies }) }),
    });
    return describeResult(result, {
      start: settings.start,
      signIn: !settings.signIn ? "off" : cookies ? "sent" : "missing",
      cookiesSaved: result.cookies,
    });
  } catch (error) {
    return { kind: "error", text: error instanceof SendError ? error.message : "Something went wrong. Please try again." };
  }
}
