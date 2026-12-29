import { api, sendVideo } from "./app.js";
import { videoId } from "./lib.js";

const HOSTS = ["*://*.youtube.com", "*://www.youtube-nocookie.com"];
const VIDEO_PATTERNS = [
  ...HOSTS.flatMap((host) => ["/watch?*", "/shorts/*", "/live/*", "/embed/*"].map((path) => host + path)),
  "*://youtu.be/*",
];

api.runtime.onInstalled.addListener(async () => {
  await api.contextMenus.removeAll();
  api.contextMenus.create({
    id: "send-link",
    title: "Send link to YT → Premiere",
    contexts: ["link"],
    targetUrlPatterns: VIDEO_PATTERNS,
  });
  api.contextMenus.create({
    id: "send-page",
    title: "Send video to YT → Premiere",
    contexts: ["page", "video"],
    documentUrlPatterns: VIDEO_PATTERNS,
  });
});

api.contextMenus.onClicked.addListener(async (info, tab) => {
  const link = info.menuItemId === "send-link" ? [info.linkUrl] : [info.frameUrl, info.pageUrl];
  const id = link.map(videoId).find(Boolean);
  const result = id
    ? await sendVideo(id, tab?.id) // no tab when the link was in a sidebar or panel
    : { kind: "error", text: "That link isn't a YouTube video." };
  await showOnButton(result);
});

/** There's no popup to answer in, so the toolbar button carries the result. */
async function showOnButton({ kind, text }) {
  const failed = kind === "error" || kind === "warning";
  await api.action.setBadgeBackgroundColor({ color: failed ? "#C93B2B" : "#0560F0" });
  await api.action.setBadgeTextColor({ color: "#FFFFFF" });
  await api.action.setBadgeText({ text: failed ? "!" : "✓" });
  if (failed) {
    // Stays until the popup is opened, which shows the message.
    await api.storage.session.set({ notice: { kind, text } });
  } else {
    await api.storage.session.remove("notice");
    setTimeout(async () => {
      const { notice } = await api.storage.session.get("notice");
      if (!notice) api.action.setBadgeText({ text: "" });
    }, 4000);
  }
}
