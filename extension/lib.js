// Pure helpers: no browser APIs here, so they run under node:test too.

const VIDEO_ID = /^[\w-]{11}$/;
// Player pages that sit where a video ID would, and happen to be 11 characters.
const NOT_IDS = new Set(["videoseries", "live_stream"]);
const YOUTUBE_HOST = /^(?:(?:www|m|music)\.)?youtube\.com$/;

/** The video ID in a YouTube link, or null when it isn't a single video. */
export function videoId(link) {
  let url;
  try {
    url = new URL(link);
  } catch {
    return null;
  }
  if (url.protocol !== "https:" && url.protocol !== "http:") return null;

  const path = url.pathname.split("/").filter(Boolean);
  let id = null;
  if (url.hostname === "youtu.be" || url.hostname === "www.youtu.be") {
    id = path[0];
  } else if (YOUTUBE_HOST.test(url.hostname)) {
    if (path[0] === "watch") id = url.searchParams.get("v");
    else if (["shorts", "live", "embed", "v"].includes(path[0])) id = path[1];
  } else if (url.hostname === "www.youtube-nocookie.com" && path[0] === "embed") {
    id = path[1];
  }
  return id && VIDEO_ID.test(id) && !NOT_IDS.has(id) ? id : null;
}

/** The one form of link both apps understand, without playlist or tracking parts. */
export function videoUrl(id) {
  return `https://www.youtube.com/watch?v=${id}`;
}

/** "(3) Some video - YouTube" → "Some video" */
export function videoTitle(tabTitle) {
  return (tabTitle ?? "").replace(/^\(\d+\+?\)\s+/, "").replace(/\s+-\s+YouTube(?: Music)?$/, "").trim();
}

const isYouTubeCookie = ({ domain }) => /^(?:.+\.|\.)?youtube\.com$/.test(domain);

/** The cookies yt-dlp needs to act as a signed-in user. */
export function isSignedIn(cookies) {
  const names = new Set(cookies.filter(isYouTubeCookie).map((cookie) => cookie.name));
  return names.has("LOGIN_INFO") &&
    ["SAPISID", "__Secure-1PAPISID", "__Secure-3PAPISID"].some((name) => names.has(name));
}

/**
 * Browser cookies as a Netscape cookie file, the format yt-dlp reads.
 * Tab-separated: domain, include subdomains, path, secure, expiry, name, value.
 */
export function netscapeCookies(cookies, now = Date.now() / 1000) {
  const lines = ["# Netscape HTTP Cookie File"];
  for (const cookie of cookies) {
    if (!isYouTubeCookie(cookie) || !cookie.name) continue;
    if (/[\t\r\n]/.test(cookie.name + cookie.value + cookie.path)) continue;

    // Chrome gives fractional seconds; the format wants whole ones, 0 = session.
    const session = cookie.session || cookie.expirationDate === undefined;
    const expiry = session ? 0 : Math.floor(cookie.expirationDate);
    if (!session && expiry <= now) continue;

    // Parsers insist that a leading dot and the subdomains flag agree.
    const host = cookie.domain.replace(/^\./, "");
    lines.push([
      (cookie.httpOnly ? "#HttpOnly_" : "") + (cookie.hostOnly ? host : `.${host}`),
      cookie.hostOnly ? "FALSE" : "TRUE",
      cookie.path,
      cookie.secure ? "TRUE" : "FALSE",
      expiry,
      cookie.name,
      cookie.value,
    ].join("\t"));
  }
  return lines.join("\n") + "\n";
}

/** What to tell the user after the app answered. */
export function describeResult({ added, downloading }, { start = false, signIn = "off", cookiesSaved = true } = {}) {
  let text;
  if (added > 0) {
    if (downloading) text = "Added. The app is downloading.";
    else if (start) text = "Added, but not started. Check the app.";
    else text = "Added to the list.";
  } else {
    text = "Already in the list.";
  }

  if (signIn === "missing") {
    return { kind: "warning", text: `${text} No sign-in was sent: you're not signed in to YouTube here.` };
  }
  if (signIn === "sent" && !cookiesSaved) {
    return { kind: "warning", text: `${text} The app couldn't keep your sign-in.` };
  }
  return { kind: added > 0 ? "success" : "info", text };
}
