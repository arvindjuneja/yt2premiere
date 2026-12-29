import { api, APP_ACCESS, SIGN_IN_ACCESS, appStatus, loadSettings, saveSettings, sendVideo } from "./app.js";
import { videoId, videoTitle } from "./lib.js";

const $ = (id) => document.getElementById(id);
const STATUS_TEXT = { running: "App is running", stopped: "App isn't running", blocked: "Access needed" };

let tab, video, status;
let sending = false;

function show({ kind, text }) {
  $("message").className = kind;
  $("message").textContent = text;
}

function render() {
  $("status").className = status;
  $("status").textContent = STATUS_TEXT[status];
  $("send").textContent = status === "blocked" ? "Allow access to the app" : "Send to YT → Premiere";
  $("send").disabled = sending || (status !== "blocked" && !(status === "running" && video));
  if (video) {
    $("detail").textContent = status === "stopped" ? "Open YT → Premiere on this computer to send it." : "Ready to send";
  }
}

async function refresh() {
  const before = status;
  status = await appStatus();
  // Don't leave "The app isn't running" under a status that says it is.
  if (before === "stopped" && status === "running") show({ kind: "", text: "" });
  render();
}

$("send").addEventListener("click", async () => {
  if (status === "blocked") {
    await api.permissions.request(APP_ACCESS);
    return refresh();
  }
  sending = true;
  render();
  show(await sendVideo(video, tab.id));
  sending = false;
  await refresh();
});

$("start").addEventListener("change", (event) => saveSettings({ start: event.target.checked }));

$("sign-in").addEventListener("change", async (event) => {
  const toggle = event.target;
  if (!toggle.checked) {
    saveSettings({ signIn: false });
    await api.permissions.remove(SIGN_IN_ACCESS);
    return;
  }
  // Ask first, while this still counts as a click. The choice is saved without
  // waiting for the answer because the prompt can close this popup; it has no
  // effect unless the permission is really given.
  const answer = api.permissions.request(SIGN_IN_ACCESS);
  saveSettings({ signIn: true });
  if (!(await answer.catch(() => false))) {
    toggle.checked = false;
    saveSettings({ signIn: false });
    show({ kind: "info", text: "Your sign-in stays private: the permission wasn't given." });
  }
});

const [settings, [activeTab], { notice }] = await Promise.all([
  loadSettings(),
  api.tabs.query({ active: true, currentWindow: true }),
  api.storage.session.get("notice"),
]);
tab = activeTab;
video = videoId(tab?.url);
$("start").checked = settings.start;
$("sign-in").checked = settings.signIn;
$("title").textContent = video ? videoTitle(tab.title) || "YouTube video" : "No video on this page";
$("detail").textContent = video ? "" : "Open a YouTube video, then click this button again.";

// A right-click send that went wrong left its message here.
if (notice) {
  show(notice);
  api.storage.session.remove("notice");
}
api.action.setBadgeText({ text: "" });

await refresh();
setInterval(() => sending || refresh(), 2000);
