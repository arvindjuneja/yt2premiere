# YT → Premiere browser extension

Sends the YouTube video you're looking at to the YT → Premiere app running on the same computer. Click the toolbar button, or right-click a video page or a YouTube link.

## Install

**Firefox** (140 or newer)

1. Open `about:debugging#/runtime/this-firefox`.
2. Choose **Load Temporary Add-on…** and pick `extension/manifest.json`.

Firefox removes temporary add-ons when it quits, so load it again next time.

**Chrome** (121 or newer), Edge, Brave

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Choose **Load unpacked** and pick the `extension` folder.

Then open the YT → Premiere app. The popup shows "App is running" once it finds it.

## Options

- **Start right away** (on by default): downloads as soon as the video arrives. Off only adds it to the list.
- **Send my YouTube sign-in** (off by default): passes your YouTube cookies to the app, for videos that need an account or when YouTube asks to confirm you're not a bot. The browser asks for permission first. Only `youtube.com` cookies are read, from the current tab's container or incognito session, and they go only to `127.0.0.1`. The app keeps them until it quits and uses them when its "Browser cookies" setting is Off.

YouTube replaces these cookies from time to time while you browse. If downloads start failing with a sign-in error, send a video again: every send passes the current ones.

To use the extension in private windows, allow it there first: **Run in Private Windows** in Firefox's `about:addons`, **Allow in Incognito** in Chrome's `chrome://extensions`.

Right-click sends use the same options. The result appears on the toolbar button: a check mark, or `!` when something went wrong; click it to read why.

## Development

```sh
npm test          # unit tests, no dependencies to install
npm run lint      # web-ext lint
npm run build     # zip in dist/
npm run icons     # redraw icons/ (macOS, needs Swift)
```
