#!/usr/bin/env python3
"""YT → Premiere — Download YouTube clips as Premiere Pro-ready MP4s."""

import atexit
import datetime
import http.client
import importlib.metadata
import importlib.util
import io
import json
import os
import platform
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import TCPServer
from typing import NamedTuple

import customtkinter as ctk
import tkinter as tk
from tkinter import filedialog, messagebox

import yt_dlp

ctk.set_appearance_mode("dark")
ctk.set_default_color_theme("blue")

IS_WINDOWS = platform.system() == "Windows"
IS_MAC = platform.system() == "Darwin"
MONO_FONT = "Consolas" if IS_WINDOWS else "Menlo"

# Hide console windows when spawning ffmpeg/ffprobe on Windows
_SP_KWARGS: dict = {}
if IS_WINDOWS:
    _SP_KWARGS["creationflags"] = subprocess.CREATE_NO_WINDOW

# Secondary/label text colours (light, dark) — dark side brightened for contrast
MUTED = ("gray45", "gray70")


class _Cancelled(Exception):
    """Raised internally to abort an in-flight download/conversion."""


def _resource_dir() -> str:
    """Where bundled binaries live (PyInstaller temp dir when frozen)."""
    if getattr(sys, "frozen", False):
        return getattr(sys, "_MEIPASS", os.path.dirname(sys.executable))
    return os.path.dirname(os.path.abspath(__file__))


def _find_binary(name: str) -> str:
    """Prefer a bundled ffmpeg/ffprobe; fall back to one on PATH."""
    exe = name + ".exe" if IS_WINDOWS else name
    bundled = os.path.join(_resource_dir(), exe)
    if os.path.isfile(bundled):
        return bundled
    return shutil.which(name) or name


FFMPEG = _find_binary("ffmpeg")
FFPROBE = _find_binary("ffprobe")
FFMPEG_DIR = os.path.dirname(FFMPEG)

DEFAULT_OUTPUT_DIR = str(Path.home() / "Downloads")

QUALITY_OPTIONS = [
    "Best available (up to 4K)",
    "1080p Full HD",
    "720p HD",
    "480p SD",
    "Audio only (MP3)",
]

AUDIO_ONLY = "Audio only (MP3)"

QUALITY_HEIGHTS = {
    "Best available (up to 4K)": None,
    "1080p Full HD": 1080,
    "720p HD": 720,
    "480p SD": 480,
}

URL_RE = re.compile(
    r"(?:https?://)?(?:www\.|m\.|music\.)?(?:youtube\.com|youtu\.be)/\S+",
    re.IGNORECASE,
)


def extract_urls(text: str) -> list[str]:
    """Every YouTube link in the text, in order, without duplicates."""
    return list(dict.fromkeys(m.rstrip(".,;)]}\"'") for m in URL_RE.findall(text)))


# YouTube needs a JS runtime to hand out working stream URLs. Without one yt-dlp
# falls back to a client that 403s on some videos and throttles the rest.
JS_RUNTIMES = ("deno", "node", "bun", "quickjs")


def detect_js_runtimes() -> dict:
    return {name: {} for name in JS_RUNTIMES if shutil.which(name)}


# "Browser cookies" option: lets yt-dlp reuse the user's YouTube sign-in when
# YouTube answers with "Sign in to confirm you're not a bot".
COOKIES_OFF = "Off"
COOKIE_BROWSERS = ["Firefox", "Chrome", "Edge", "Brave"] + (["Safari"] if IS_MAC else [])


def _browser_profile_dirs() -> dict[str, str]:
    """Where each browser keeps its profile on this OS (used to detect it)."""
    home = Path.home()
    if IS_MAC:
        base = home / "Library" / "Application Support"
        return {
            "Firefox": str(base / "Firefox" / "Profiles"),
            "Chrome": str(base / "Google" / "Chrome"),
            "Edge": str(base / "Microsoft Edge"),
            "Brave": str(base / "BraveSoftware" / "Brave-Browser"),
        }
    if IS_WINDOWS:
        roaming = Path(os.environ.get("APPDATA", home / "AppData" / "Roaming"))
        local = Path(os.environ.get("LOCALAPPDATA", home / "AppData" / "Local"))
        return {
            "Firefox": str(roaming / "Mozilla" / "Firefox" / "Profiles"),
            "Chrome": str(local / "Google" / "Chrome" / "User Data"),
            "Edge": str(local / "Microsoft" / "Edge" / "User Data"),
            "Brave": str(local / "BraveSoftware" / "Brave-Browser" / "User Data"),
        }
    return {
        "Firefox": str(home / ".mozilla" / "firefox"),
        "Chrome": str(home / ".config" / "google-chrome"),
        "Edge": str(home / ".config" / "microsoft-edge"),
        "Brave": str(home / ".config" / "BraveSoftware" / "Brave-Browser"),
    }


def _detect_browsers() -> list[str]:
    """Browsers found on this machine, most reliable for cookie reading first.

    Firefox leads because its cookie store is readable everywhere; Chromium
    browsers on Windows often refuse. Safari is never auto-suggested: it needs
    Full Disk Access, so it stays a manual choice.
    """
    dirs = _browser_profile_dirs()
    return [b for b in COOKIE_BROWSERS if b in dirs and os.path.isdir(dirs[b])]


def _settings_path() -> Path:
    """Per-user settings file, in the OS's usual place for app data."""
    home = Path.home()
    if IS_MAC:
        base = home / "Library" / "Application Support" / "YT2Premiere"
    elif IS_WINDOWS:
        base = Path(os.environ.get("APPDATA", home / "AppData" / "Roaming")) / "YT2Premiere"
    else:
        base = Path(os.environ.get("XDG_CONFIG_HOME", home / ".config")) / "yt2premiere"
    return base / "settings.json"


def _load_settings() -> dict:
    try:
        data = json.loads(_settings_path().read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_settings(data: dict) -> None:
    """Best effort: a read-only or missing config dir must never break the app."""
    try:
        path = _settings_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=2), encoding="utf-8")
    except OSError:
        pass


# ── File names ───────────────────────────────────────────────────────────────
#
# Videos are downloaded as "Title [id].mp4", so clips sharing a title can never
# touch each other's files (partial ones included), and get the clean
# "Title.mp4" once finished if that name is still free. Audio is worked on as
# "Title [id].audio.*": extracting it deletes the source file, which must never
# be a video saved earlier.

AUDIO_MARK = ".audio"

# Cut to 180 bytes, as the native app does: long titles in multi-byte scripts
# would otherwise exceed the file name limit.
NAME_TEMPLATE = "%(title).180B [%(id)s]"

# Windows treats these as devices, with or without an extension.
RESERVED_NAMES = {"CON", "PRN", "AUX", "NUL",
                  *(f"{port}{n}" for port in ("COM", "LPT") for n in range(1, 10))}

HISTORY_LIMIT = 2000


def _history_path() -> Path:
    return _settings_path().with_name("downloads.json")


def _load_history() -> dict:
    try:
        data = json.loads(_history_path().read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _history_key(path: str) -> str:
    return os.path.normcase(os.path.abspath(path))


def _remember_download(path: str, video_id: str) -> None:
    """Note which video a file holds, so the same link isn't fetched twice."""
    try:
        history = _load_history()
        key = _history_key(path)
        history.pop(key, None)  # re-insert as the newest entry
        history[key] = [video_id, os.path.getsize(path)]
        target = _history_path()
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(json.dumps(dict(list(history.items())[-HISTORY_LIMIT:])),
                          encoding="utf-8")
    except OSError:
        pass


def _already_downloaded(path: str, video_id: str) -> bool:
    """True only if this very video is known to be the file at `path`."""
    try:
        return _load_history().get(_history_key(path)) == [video_id, os.path.getsize(path)]
    except OSError:
        return False


def _final_names(path: str, video_id: str) -> list[str]:
    """Names for a finished file, best first: "Title.mp4", "Title [id].mp4"."""
    root, ext = os.path.splitext(path)
    with_id = root.removesuffix(AUDIO_MARK)
    clean = with_id.removesuffix(f" [{video_id}]")
    name = os.path.basename(clean)
    reserved = IS_WINDOWS and name.split(".")[0].rstrip().upper() in RESERVED_NAMES
    if clean == with_id or not name or reserved:
        return [path]
    return [clean + ext, with_id + ext]


def _claim_final_name(path: str, video_id: str) -> str:
    """Give a finished file the best name that isn't taken."""
    for target in _final_names(path, video_id):
        if target == path:
            break
        try:
            # Reserving the name first means an existing file is never replaced.
            os.close(os.open(target, os.O_CREAT | os.O_EXCL | os.O_WRONLY))
        except OSError:
            continue
        try:
            os.replace(path, target)
            return target
        except OSError:
            os.remove(target)
            break
    return path


# ── yt-dlp version ───────────────────────────────────────────────────────────

STALE_AFTER_DAYS = 60
RELEASES_URL = "https://github.com/arvindjuneja/yt2premiere/releases/latest"


def is_stale(version: str, today: datetime.date | None = None) -> bool:
    """yt-dlp versions are dates; YouTube breaks builds older than two months."""
    try:
        year, month, day = (int(part) for part in version.split(".")[:3])
        built = datetime.date(year, month, day)
    except ValueError:
        return False
    return ((today or datetime.date.today()) - built).days > STALE_AFTER_DAYS


def _update_command() -> list[str] | None:
    """How to upgrade yt-dlp in this interpreter; None if there is no way to.

    Environments made by uv have no pip module, but uv itself can do the job.
    """
    package = "yt-dlp[default]"
    if importlib.util.find_spec("pip"):
        return [sys.executable, "-m", "pip", "install", "--upgrade", package]
    uv = shutil.which("uv")
    if uv:
        return [uv, "pip", "install", "--python", sys.executable, "--upgrade", package]
    return None


def update_ytdlp() -> str:
    """Upgrade yt-dlp and return a line for the user. Runs off the main thread."""
    cmd = _update_command()
    if cmd is None:
        return ("Can't update from here: this Python has no pip. "
                "Reinstall the requirements, then restart the app.")
    try:
        before = importlib.metadata.version("yt-dlp")
        result = subprocess.run(
            cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True,
            encoding="utf-8", errors="replace", timeout=600, **_SP_KWARGS,
        )
        if result.returncode != 0:
            lines = (result.stderr or result.stdout).strip().splitlines()
            return "Couldn't update yt-dlp: " + (lines[-1][:160] if lines else "unknown error")
        importlib.invalidate_caches()
        after = importlib.metadata.version("yt-dlp")
    except (OSError, subprocess.SubprocessError, importlib.metadata.PackageNotFoundError) as exc:
        return f"Couldn't update yt-dlp: {str(exc)[:160]}"
    if after == before:
        return f"yt-dlp {after} is the newest version available for this Python."
    return f"yt-dlp updated to {after}. Restart the app to use it."


# ── Browser extension ────────────────────────────────────────────────────────

EXTENSION_PORT = 47823
SERVER_NAME = "YT2Premiere-Python"
MAX_REQUEST_BYTES = 4 * 1024 * 1024


def _extension_port() -> int:
    """The fixed port; YT2P_PORT overrides it for tests."""
    try:
        port = int(os.environ.get("YT2P_PORT", ""))
        return port if 0 <= port <= 65535 else EXTENSION_PORT
    except ValueError:
        return EXTENSION_PORT


def _another_copy_answers(port: int) -> bool:
    """True if the program holding the port is another copy of this app."""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=0.5)
    try:
        conn.request("GET", "/ping")
        return json.loads(conn.getresponse().read(1024)).get("app") == SERVER_NAME
    except (OSError, ValueError, AttributeError, http.client.HTTPException):
        return False
    finally:
        conn.close()


class ExtensionCookies:
    """YouTube cookies sent by the extension, kept only while the app runs."""

    @staticmethod
    def path() -> Path:
        # Next to the settings, i.e. private to this user, unlike a shared temp
        # dir. The native app uses the same folder, hence the distinct name.
        return _settings_path().with_name("python-extension-cookies.txt")

    @classmethod
    def save(cls, text: str) -> bool:
        path = cls.path()
        partial = path.with_name(path.name + ".new")
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            partial.unlink(missing_ok=True)
            # Created private from the start: these are session cookies.
            fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with open(fd, "w", encoding="utf-8", newline="") as f:
                f.write(text)
            os.replace(partial, path)
            return True
        except (OSError, ValueError):
            return False

    @classmethod
    def read(cls) -> str | None:
        try:
            return cls.path().read_text(encoding="utf-8") or None
        except (OSError, ValueError):
            return None

    @classmethod
    def forget(cls) -> None:
        path = cls.path()
        for leftover in (path, path.with_name(path.name + ".new")):
            try:
                leftover.unlink(missing_ok=True)
            except OSError:
                pass


class Submission:
    """Links from the extension, on their way to the Tk main thread."""

    def __init__(self, urls: list[str], cookies: str | None, start: bool):
        self.urls, self.cookies, self.start = urls, cookies, start
        self._claim = threading.Lock()
        self._reply: queue.Queue = queue.Queue(maxsize=1)

    def claim(self) -> bool:
        """Won by whichever side comes first: the app, or the timeout."""
        return self._claim.acquire(blocking=False)

    def answer(self, reply: dict) -> None:
        self._reply.put(reply)

    def wait(self, timeout: float) -> dict | None:
        try:
            return self._reply.get(timeout=timeout)
        except queue.Empty:
            if self.claim():
                return None  # never picked up, and now never will be
        try:
            return self._reply.get(timeout=timeout)
        except queue.Empty:
            return None


class ExtensionServer(ThreadingHTTPServer):
    """A tiny HTTP endpoint on 127.0.0.1 for the browser extension.

      GET  /ping  → is the app running?
      POST /add   → {"urls": [...], "cookies": "<Netscape cookie file>", "start": true}

    Any request carrying a web page's Origin is refused, so a site open in the
    browser cannot queue downloads or plant cookies. So is one addressed to
    another host name (a page using DNS rebinding).
    """

    daemon_threads = True
    # On Windows this flag would let two apps share the port.
    allow_reuse_address = not IS_WINDOWS
    # The extension gives up after 10 s; it has to hear the answer before that.
    reply_timeout = 8.0

    def __init__(self, port: int):
        self.submissions: queue.Queue[Submission] = queue.Queue()
        super().__init__(("127.0.0.1", port), _ExtensionHandler)

    def server_bind(self):
        # HTTPServer would look up the host name here, which can stall startup.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def handle_error(self, request, client_address):
        pass  # a client that hung up is not worth reporting

    def start(self):
        threading.Thread(target=self.serve_forever, args=(0.1,), daemon=True).start()

    def stop(self):
        self.shutdown()
        self.server_close()


class _ExtensionHandler(BaseHTTPRequestHandler):
    server: ExtensionServer
    protocol_version = "HTTP/1.1"
    timeout = 10  # seconds a stalled client may hold its thread

    def log_message(self, *_args):
        pass  # there may be no console (stderr is None in a windowed build)

    def _respond(self, status: int, data: dict):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_error(self, code, message=None, explain=None):
        # Used by the base class for malformed requests and unknown methods.
        self._respond(code, {"error": message or "bad request"})

    def _read_body(self) -> bytes | None:
        """The request body, or None once an error has been sent."""
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length < 0:
            self._respond(400, {"error": "bad Content-Length"})
            return None
        if length > MAX_REQUEST_BYTES:
            # Swallow a moderate excess: closing with unread data resets the
            # connection, and the client would miss the explanation.
            left = min(length, 4 * MAX_REQUEST_BYTES)
            while left > 0 and (chunk := self.rfile.read(min(left, 65536))):
                left -= len(chunk)
            self._respond(413, {"error": "too large"})
            return None
        return self.rfile.read(length)

    def _allowed(self) -> bool:
        origin = self.headers.get("Origin")
        if origin is not None and not origin.startswith(("moz-extension://",
                                                         "chrome-extension://")):
            self._respond(403, {"error": "origin not allowed"})
            return False
        host = self.headers.get("Host")
        if host is not None and re.sub(r":\d*$", "", host.lower()) not in (
                "127.0.0.1", "localhost", "[::1]"):
            self._respond(403, {"error": "host not allowed"})
            return False
        return True

    def do_GET(self):
        if not self._allowed():
            return
        if self.path == "/ping":
            self._respond(200, {"ok": True, "app": SERVER_NAME})
        else:
            self._respond(404, {"error": "unknown endpoint"})

    def do_POST(self):
        body = self._read_body()
        if body is None or not self._allowed():
            return
        if self.path != "/add":
            self._respond(404, {"error": "unknown endpoint"})
            return
        try:
            data = json.loads(body)
        except (ValueError, RecursionError):
            data = None
        urls = data.get("urls") if isinstance(data, dict) else None
        if not (isinstance(urls, list) and urls and all(isinstance(u, str) for u in urls)):
            self._respond(400, {"error": 'expected {"urls": [...]}'})
            return

        cookies = data.get("cookies")
        submission = Submission(
            urls, cookies if isinstance(cookies, str) and cookies else None,
            data.get("start") is True,
        )
        self.server.submissions.put(submission)
        reply = submission.wait(self.server.reply_timeout)
        if reply is None:
            self._respond(503, {"error": "the app is busy, close any open dialog and try again"})
        else:
            self._respond(200 if reply.get("ok") else 500, reply)


class Job(NamedTuple):
    """One link and the options that were set when it was queued."""

    url: str
    quality: str
    prefer_h264: bool
    browser: str


class _Tooltip:
    """Lightweight hover tooltip (used for the full output path)."""

    def __init__(self, widget, text_func):
        self.widget = widget
        self.text_func = text_func
        self.tip = None
        widget.bind("<Enter>", self._show, add="+")
        widget.bind("<Leave>", self._hide, add="+")

    def _show(self, _event=None):
        text = self.text_func()
        if self.tip or not text:
            return
        x = self.widget.winfo_rootx()
        y = self.widget.winfo_rooty() + self.widget.winfo_height() + 4
        self.tip = tw = tk.Toplevel(self.widget)
        tw.wm_overrideredirect(True)
        tw.wm_geometry(f"+{x}+{y}")
        tk.Label(
            tw, text=text, justify="left",
            bg="#2b2b2b", fg="#dddddd", relief="solid", borderwidth=1,
            font=(MONO_FONT, 9), padx=6, pady=3,
        ).pack()

    def _hide(self, _event=None):
        if self.tip:
            self.tip.destroy()
            self.tip = None


class App(ctk.CTk):
    IDLE_COLOR = ("#3a7ebf", "#1f538d")
    IDLE_HOVER = ("#325882", "#14375e")
    CANCEL_COLOR = ("#d9534f", "#a93226")
    CANCEL_HOVER = ("#c9302c", "#922b21")

    def __init__(self):
        super().__init__()

        self.title("YT → Premiere")
        self.geometry("720x890")
        self.minsize(640, 820)

        icon_path = os.path.join(_resource_dir(), "assets", "icon.ico")
        if IS_WINDOWS and os.path.isfile(icon_path):
            try:
                self.iconbitmap(icon_path)
            except Exception:
                pass

        self.settings = _load_settings()
        saved_dir = self.settings.get("output_dir")
        self.output_dir = (
            saved_dir if isinstance(saved_dir, str) and os.path.isdir(saved_dir)
            else DEFAULT_OUTPUT_DIR
        )
        self.downloading = False
        self.cancel_requested = False
        self._proc = None  # currently running ffmpeg process, if any
        self.queue_index = 0
        self.queue_total = 0
        self.current_title = ""
        self.js_runtimes = detect_js_runtimes()
        self.jobs: list[Job] = []  # the running queue; grows while it runs
        self.finished_urls: set[str] = set()  # saved, but still listed in the box
        self.updating = False
        self.new_cookies = False  # extension cookies arrived during this queue

        self._build_ui()
        self._restore_settings()
        self._start_extension_server()
        self._show_ytdlp_version()

        # Start ready to type; Cmd/Ctrl+Enter starts the queue.
        self.after(100, self.url_box.focus_set)

        if not self.js_runtimes:
            self._set_status(
                "No JavaScript runtime found — downloads may fail or crawl. "
                f"Install one with: {'winget install DenoLand.Deno' if IS_WINDOWS else 'brew install deno'}"
            )

    def _build_ui(self):
        self.grid_columnconfigure(0, weight=1)
        self.grid_rowconfigure(1, weight=1)

        ghost = dict(
            corner_radius=8, fg_color="transparent",
            border_width=1, border_color=("gray70", "gray30"),
            hover_color=("gray85", "gray25"),
            text_color=("gray30", "gray70"),
        )

        # ── Header ───────────────────────────────────────────────────────
        header = ctk.CTkFrame(self, fg_color="transparent")
        header.grid(row=0, column=0, sticky="ew", padx=32, pady=(28, 0))

        ctk.CTkLabel(
            header, text="YT  →  Premiere",
            font=ctk.CTkFont(size=32, weight="bold"),
        ).pack(anchor="w")

        ctk.CTkLabel(
            header,
            text="Paste one or many YouTube links, pick quality, and get Premiere Pro-ready MP4s (H.264 + AAC).",
            font=ctk.CTkFont(size=13),
            text_color=MUTED,
            wraplength=620, justify="left",
        ).pack(anchor="w", pady=(4, 0))

        # ── URLs ─────────────────────────────────────────────────────────
        url_frame = ctk.CTkFrame(self, corner_radius=12)
        url_frame.grid(row=1, column=0, sticky="nsew", padx=32, pady=(20, 0))
        url_frame.grid_columnconfigure(0, weight=1)
        url_frame.grid_rowconfigure(1, weight=1)

        url_head = ctk.CTkFrame(url_frame, fg_color="transparent")
        url_head.grid(row=0, column=0, sticky="ew", padx=16, pady=(12, 4))
        url_head.grid_columnconfigure(0, weight=1)

        ctk.CTkLabel(
            url_head, text="YOUTUBE URLS  ·  ONE PER LINE",
            font=ctk.CTkFont(size=11, weight="bold"),
            text_color=MUTED,
        ).grid(row=0, column=0, sticky="w")

        self.count_label = ctk.CTkLabel(
            url_head, text="no links yet",
            font=ctk.CTkFont(size=11), text_color=MUTED,
        )
        self.count_label.grid(row=0, column=1, sticky="e")

        self.url_box = ctk.CTkTextbox(
            url_frame, height=140, wrap="none",
            font=ctk.CTkFont(family=MONO_FONT, size=12),
            corner_radius=8,
        )
        self.url_box.grid(row=1, column=0, sticky="nsew", padx=16, pady=(0, 10))
        self.url_box.bind("<KeyRelease>", lambda _e: self._refresh_count())
        for seq in ("<Command-Return>", "<Control-Return>"):
            self.url_box.bind(seq, lambda _e: (self._start_download(), "break")[1])

        btn_row = ctk.CTkFrame(url_frame, fg_color="transparent")
        btn_row.grid(row=2, column=0, sticky="w", padx=16, pady=(0, 14))

        ctk.CTkButton(
            btn_row, text="Paste", width=80, height=34,
            command=self._paste_urls, **ghost,
        ).pack(side="left", padx=(0, 8))

        ctk.CTkButton(
            btn_row, text="Clear", width=80, height=34,
            command=self._clear_urls, **ghost,
        ).pack(side="left")

        # ── Options ──────────────────────────────────────────────────────
        opt_frame = ctk.CTkFrame(self, corner_radius=12)
        opt_frame.grid(row=2, column=0, sticky="ew", padx=32, pady=(14, 0))
        opt_frame.grid_columnconfigure(1, weight=1)

        ctk.CTkLabel(
            opt_frame, text="OPTIONS",
            font=ctk.CTkFont(size=11, weight="bold"),
            text_color=MUTED,
        ).grid(row=0, column=0, columnspan=2, sticky="w", padx=16, pady=(12, 8))

        ctk.CTkLabel(
            opt_frame, text="Quality",
            font=ctk.CTkFont(size=13),
        ).grid(row=1, column=0, sticky="w", padx=16, pady=(0, 10))

        self.quality_var = ctk.StringVar(value="1080p Full HD")
        self.quality_menu = ctk.CTkOptionMenu(
            opt_frame, variable=self.quality_var, values=QUALITY_OPTIONS,
            width=240, height=36, corner_radius=8,
            font=ctk.CTkFont(size=13),
            dropdown_font=ctk.CTkFont(size=13),
        )
        self.quality_menu.grid(row=1, column=1, sticky="e", padx=16, pady=(0, 10))

        self.prefer_h264_var = ctk.BooleanVar(value=True)
        ctk.CTkCheckBox(
            opt_frame,
            text="Prefer YouTube's H.264 streams — no re-encoding, far faster (max 1080p)",
            variable=self.prefer_h264_var,
            font=ctk.CTkFont(size=12),
            checkbox_width=20, checkbox_height=20, corner_radius=5,
        ).grid(row=2, column=0, columnspan=2, sticky="w", padx=16, pady=(0, 12))

        ctk.CTkLabel(
            opt_frame, text="Save to",
            font=ctk.CTkFont(size=13),
        ).grid(row=3, column=0, sticky="w", padx=16, pady=(0, 10))

        dir_inner = ctk.CTkFrame(opt_frame, fg_color="transparent")
        dir_inner.grid(row=3, column=1, sticky="e", padx=16, pady=(0, 10))

        self.dir_label = ctk.CTkLabel(
            dir_inner, text=self._short_path(self.output_dir),
            font=ctk.CTkFont(family=MONO_FONT, size=12),
            text_color=("gray30", "gray70"),
        )
        self.dir_label.pack(side="left", padx=(0, 10))
        _Tooltip(self.dir_label, lambda: self.output_dir)

        ctk.CTkButton(
            dir_inner, text="Browse…", width=80, height=32,
            command=self._browse_dir, **ghost,
        ).pack(side="left")

        cookies_label = ctk.CTkLabel(
            opt_frame, text="Browser cookies",
            font=ctk.CTkFont(size=13),
        )
        cookies_label.grid(row=4, column=0, sticky="w", padx=16, pady=(0, 10))

        self.cookies_var = ctk.StringVar(value=COOKIES_OFF)
        self.cookies_menu = ctk.CTkOptionMenu(
            opt_frame, variable=self.cookies_var,
            values=[COOKIES_OFF] + COOKIE_BROWSERS,
            width=240, height=36, corner_radius=8,
            font=ctk.CTkFont(size=13),
            dropdown_font=ctk.CTkFont(size=13),
        )
        self.cookies_menu.grid(row=4, column=1, sticky="e", padx=16, pady=(0, 10))
        cookies_hint = (
            "Use your YouTube sign-in from this browser.\n"
            "Turn it on if YouTube asks to confirm you're not a bot."
        )
        _Tooltip(cookies_label, lambda: cookies_hint)
        _Tooltip(self.cookies_menu, lambda: cookies_hint)

        ctk.CTkLabel(
            opt_frame, text="Appearance",
            font=ctk.CTkFont(size=13),
        ).grid(row=5, column=0, sticky="w", padx=16, pady=(0, 14))

        self.appearance_seg = ctk.CTkSegmentedButton(
            opt_frame, values=["Light", "Dark"],
            command=self._set_appearance,
            font=ctk.CTkFont(size=12),
        )
        self.appearance_seg.set("Dark")
        self.appearance_seg.grid(row=5, column=1, sticky="e", padx=16, pady=(0, 14))

        # ── Progress ─────────────────────────────────────────────────────
        prog_frame = ctk.CTkFrame(self, corner_radius=12)
        prog_frame.grid(row=3, column=0, sticky="ew", padx=32, pady=(14, 0))
        prog_frame.grid_columnconfigure(0, weight=1)

        ctk.CTkLabel(
            prog_frame, text="PROGRESS",
            font=ctk.CTkFont(size=11, weight="bold"),
            text_color=MUTED,
        ).grid(row=0, column=0, sticky="w", padx=16, pady=(12, 6))

        self.queue_bar = ctk.CTkProgressBar(prog_frame, height=10, corner_radius=5)
        self.queue_bar.grid(row=1, column=0, sticky="ew", padx=16, pady=(0, 6))
        self.queue_bar.set(0)

        self.queue_label = ctk.CTkLabel(
            prog_frame, text="Ready",
            font=ctk.CTkFont(size=12, weight="bold"),
        )
        self.queue_label.grid(row=2, column=0, sticky="w", padx=16, pady=(0, 10))

        self.progress_bar = ctk.CTkProgressBar(prog_frame, height=6, corner_radius=3)
        self.progress_bar.grid(row=3, column=0, sticky="ew", padx=16, pady=(0, 4))
        self.progress_bar.set(0)

        self.status_label = ctk.CTkLabel(
            prog_frame, text="Paste your links above to begin",
            font=ctk.CTkFont(size=12), text_color=MUTED,
            wraplength=620, justify="left",
        )
        self.status_label.grid(row=4, column=0, sticky="w", padx=16, pady=(0, 14))

        # ── Download button ──────────────────────────────────────────────
        self.download_btn = ctk.CTkButton(
            self, text="Download & Convert for Premiere",
            height=48, corner_radius=10,
            font=ctk.CTkFont(size=15, weight="bold"),
            command=self._start_download,
        )
        self.download_btn.grid(row=4, column=0, sticky="ew", padx=32, pady=(20, 8))

        # ── Footer ───────────────────────────────────────────────────────
        footer = ctk.CTkFrame(self, fg_color="transparent")
        footer.grid(row=5, column=0, sticky="ew", padx=32, pady=(0, 10))
        footer.grid_columnconfigure(0, weight=1)

        self.footer_label = ctk.CTkLabel(
            footer, text="", font=ctk.CTkFont(size=11), text_color=MUTED,
            wraplength=440, justify="left",
        )
        self.footer_label.grid(row=0, column=0, sticky="w")

        self.update_btn = ctk.CTkButton(
            footer, text="Update yt-dlp", width=120, height=26,
            font=ctk.CTkFont(size=12), command=self._update_ytdlp, **ghost,
        )  # placed by _show_ytdlp_version when it is needed

    # ── Helpers ───────────────────────────────────────────────────────────

    @staticmethod
    def _short_path(p: str) -> str:
        home = str(Path.home())
        disp = "~" + p[len(home):] if p.startswith(home) else p
        if len(disp) > 40:
            disp = disp[:18] + "…" + disp[-19:]
        return disp

    def _ui(self, fn, *args):
        """Schedule a UI update on the Tk main thread."""
        self.after(0, fn, *args)

    def _set_status(self, text: str):
        self.status_label.configure(text=text)

    def _set_queue_label(self, text: str):
        self.queue_label.configure(text=text)

    def _set_appearance(self, choice: str):
        ctk.set_appearance_mode(choice.lower())
        self.appearance_seg.set(choice)
        self._persist_settings()

    def _restore_settings(self):
        """Apply the choices saved by the previous session, then keep saving."""
        saved = self.settings
        if saved.get("quality") in QUALITY_OPTIONS:
            self.quality_var.set(saved["quality"])
        if isinstance(saved.get("prefer_h264"), bool):
            self.prefer_h264_var.set(saved["prefer_h264"])
        if saved.get("cookies") in [COOKIES_OFF] + COOKIE_BROWSERS:
            self.cookies_var.set(saved["cookies"])
        if saved.get("appearance") in ("Light", "Dark"):
            self.appearance_seg.set(saved["appearance"])
            ctk.set_appearance_mode(saved["appearance"].lower())

        for var in (self.quality_var, self.prefer_h264_var, self.cookies_var):
            var.trace_add("write", lambda *_: self._persist_settings())

    def _persist_settings(self):
        _save_settings({
            "quality": self.quality_var.get(),
            "prefer_h264": bool(self.prefer_h264_var.get()),
            "cookies": self.cookies_var.get(),
            "appearance": self.appearance_seg.get(),
            "output_dir": self.output_dir,
        })

    def _open_folder(self, path: str):
        try:
            if IS_WINDOWS:
                os.startfile(path)  # noqa: S606
            elif IS_MAC:
                subprocess.Popen(["open", path])
            else:
                subprocess.Popen(["xdg-open", path])
        except Exception:
            pass

    def _progress_indeterminate(self, on: bool):
        if on:
            self.progress_bar.configure(mode="indeterminate")
            self.progress_bar.start()
        else:
            self.progress_bar.stop()
            self.progress_bar.configure(mode="determinate")

    def _set_button_busy(self):
        self.download_btn.configure(
            text="Cancel", command=self._cancel, state="normal",
            fg_color=self.CANCEL_COLOR, hover_color=self.CANCEL_HOVER,
        )

    def _set_button_idle(self):
        self.download_btn.configure(
            text="Download & Convert for Premiere",
            command=self._start_download, state="normal",
            fg_color=self.IDLE_COLOR, hover_color=self.IDLE_HOVER,
        )

    @staticmethod
    def _needs_sign_in(msg: str) -> bool:
        """True when YouTube refused the request until the user signs in."""
        low = msg.lower().replace("’", "'")
        return ("sign in to confirm" in low or "not a bot" in low
                or "--cookies-from-browser" in low)

    @staticmethod
    def _humanize_error(msg: str) -> str:
        low = msg.lower()
        if "unavailable" in low or "not available" in low:
            return ("This video is unavailable — it may be private, deleted, "
                    "age-restricted, or blocked in your region.")
        if App._needs_sign_in(msg):
            return ("YouTube is asking to confirm you're not a bot. Choose your "
                    "browser under Options → Browser cookies and try again.")
        if "private video" in low:
            return "This is a private video and can't be downloaded."
        if "unsupported url" in low or "is not a valid url" in low:
            return "That link isn't a supported YouTube URL."
        if "ffmpeg" in low and ("not found" in low or "no such" in low):
            return "ffmpeg was not found. Please install ffmpeg and try again."
        if "http error 429" in low or "too many requests" in low:
            return "Too many requests to YouTube. Please wait a bit and try again."
        if "http error 403" in low or "forbidden" in low:
            return ("YouTube refused the download. This usually means no JavaScript "
                    "runtime is installed (install deno) or yt-dlp is out of date "
                    "(pip install --upgrade yt-dlp).")
        if ("getaddrinfo" in low or "failed to resolve" in low
                or "connection" in low or "timed out" in low or "urlopen" in low):
            return "Network problem — check your internet connection and try again."
        # Fallback: keep it short, drop the noisy "ERROR:" prefix.
        clean = msg.replace("ERROR:", "").strip()
        if len(clean) > 200:
            clean = clean[:200] + "…"
        return clean or "Something went wrong. Please try again."

    def _collect_urls(self) -> list[str]:
        """Pull every YouTube link out of the box, in order, without duplicates."""
        return extract_urls(self.url_box.get("1.0", "end"))

    def _refresh_count(self):
        n = len(self._collect_urls())
        self.count_label.configure(
            text="no links yet" if n == 0 else f"{n} link{'s' if n != 1 else ''} detected"
        )

    def _label(self) -> str:
        title = self.current_title or "…"
        if len(title) > 70:
            title = title[:67] + "…"
        return f"[{self.queue_index}/{self.queue_total}] {title}"

    # ── Browser extension ─────────────────────────────────────────────────

    def _start_extension_server(self):
        if IS_MAC:
            # Cmd-Q would otherwise end the process without any Python cleanup.
            self.createcommand("::tk::mac::Quit", self.destroy)

        port = _extension_port()
        self.extension_server = None
        try:
            self.extension_server = ExtensionServer(port)
        except OSError:
            # Most likely the native app; the footer mentions it. The cookie
            # file may be in use only if the port belongs to another copy.
            if not _another_copy_answers(port):
                ExtensionCookies.forget()
            return
        ExtensionCookies.forget()  # never carry a sign-in over from a crashed session
        atexit.register(ExtensionCookies.forget)
        self.extension_server.start()
        self._extension_poll = self.after(150, self._poll_extension)

    def _poll_extension(self):
        """Tk isn't thread safe, so links are picked up here, on its own thread."""
        self._extension_poll = self.after(150, self._poll_extension)
        while True:
            try:
                submission = self.extension_server.submissions.get_nowait()
            except queue.Empty:
                return
            if not submission.claim():
                continue  # the extension was already told it didn't work
            try:
                submission.answer(self._receive(submission))
            except Exception as exc:
                submission.answer({"error": str(exc) or "internal error"})

    def _receive(self, submission: Submission) -> dict:
        cookies_saved = bool(submission.cookies) and ExtensionCookies.save(submission.cookies)
        if cookies_saved:
            self.new_cookies = True

        if not self.downloading and self.finished_urls:
            # Don't run through clips that are already saved once more.
            self._set_urls([u for u in self._collect_urls() if u not in self.finished_urls])
            self.finished_urls.clear()

        urls = extract_urls("\n".join(submission.urls))
        listed = set(self._collect_urls())
        new = [u for u in urls if u not in listed]
        self._append_urls(new)
        added = len(new)

        if submission.start and self.downloading and not self.cancel_requested:
            # Follow on after the running queue, unless already waiting in it.
            waiting = {job.url for job in self.jobs[max(self.queue_index - 1, 0):]}
            jobs = self._make_jobs([u for u in urls if u not in waiting])
            self.jobs.extend(jobs)
            self.queue_total = len(self.jobs)
            added = len(jobs)
        elif submission.start and not self.downloading and urls:
            self._start_download()

        return {
            "ok": True,
            "added": added,
            "total": len(self._collect_urls()),
            "downloading": self.downloading and not self.cancel_requested,
            "cookies": cookies_saved,
        }

    def destroy(self):
        if self.extension_server:
            self.after_cancel(self._extension_poll)
            self.extension_server.stop()
            self.extension_server = None
            ExtensionCookies.forget()  # only the copy that received them
        super().destroy()

    # ── yt-dlp version ────────────────────────────────────────────────────

    def _show_ytdlp_version(self):
        version = yt_dlp.version.__version__
        stale = is_stale(version)
        text = f"yt-dlp {version}"
        if stale:
            text += " is outdated, so downloads may fail"
            if getattr(sys, "frozen", False):
                # yt-dlp is baked into the packaged app; only a new build helps.
                self.update_btn.configure(
                    text="Get new version", command=lambda: webbrowser.open(RELEASES_URL))
            self.update_btn.grid(row=0, column=1, sticky="e", padx=(12, 0))
        if self.extension_server is None:
            text += (f"  ·  Browser extension: port {_extension_port()} is in use, "
                     "probably by the menu bar app" if IS_MAC else
                     f"  ·  Browser extension: port {_extension_port()} is in use")
        self.footer_label.configure(text=text)

    def _update_ytdlp(self):
        if self.updating:
            return
        if self.downloading:
            self.footer_label.configure(text="Update yt-dlp once the downloads have finished.")
            return
        self.updating = True
        self.update_btn.configure(state="disabled")
        self.download_btn.configure(state="disabled")
        self.footer_label.configure(text="Updating yt-dlp…")
        threading.Thread(
            target=lambda: self._ui(self._on_ytdlp_updated, update_ytdlp()), daemon=True,
        ).start()

    def _on_ytdlp_updated(self, message: str):
        self.updating = False
        self.update_btn.configure(state="normal")
        self.download_btn.configure(state="normal")
        self.footer_label.configure(text=message)

    # ── Actions ───────────────────────────────────────────────────────────

    def _browse_dir(self):
        chosen = filedialog.askdirectory(initialdir=self.output_dir)
        if chosen:
            self.output_dir = chosen
            self.dir_label.configure(text=self._short_path(chosen))
            self._persist_settings()

    def _paste_urls(self):
        try:
            clipboard = self.clipboard_get()
        except Exception:
            return
        if not clipboard.strip():
            return
        existing = self.url_box.get("1.0", "end").strip()
        self.url_box.insert("end", ("\n" if existing else "") + clipboard.strip())
        self._refresh_count()

    def _clear_urls(self):
        self.url_box.delete("1.0", "end")
        self._refresh_count()

    def _make_jobs(self, urls: list) -> list[Job]:
        # Tk variables must be read on the main thread, so resolve the options
        # here and hand the worker plain values.
        return [Job(url, self.quality_var.get(), self.prefer_h264_var.get(),
                    self.cookies_var.get()) for url in urls]

    def _start_download(self):
        if self.downloading or self.updating:
            return

        urls = self._collect_urls()
        if not urls:
            messagebox.showwarning(
                "No URLs", "Paste at least one YouTube link — one per line.",
            )
            return

        self.downloading = True
        self.cancel_requested = False
        self.new_cookies = False
        self.finished_urls.clear()
        self.jobs = self._make_jobs(urls)
        self.queue_total = len(urls)
        self.queue_index = 0

        self._set_button_busy()
        self.url_box.configure(state="disabled")
        self._progress_indeterminate(False)
        self.progress_bar.set(0)
        self.queue_bar.set(0)
        self._set_queue_label(f"0 / {len(urls)} done")
        self._set_status("Starting…")

        threading.Thread(target=self._run_queue, args=(self.jobs,), daemon=True).start()

    def _cancel(self):
        if not self.downloading or self.cancel_requested:
            return
        self.cancel_requested = True
        self._set_status("Cancelling…")
        self.download_btn.configure(state="disabled")
        proc = self._proc
        if proc and proc.poll() is None:
            try:
                proc.terminate()
            except Exception:
                pass

    def _progress_hook(self, d: dict):
        if self.cancel_requested:
            raise _Cancelled()

        title = (d.get("info_dict") or {}).get("title")
        if title:
            self.current_title = title

        if d["status"] == "downloading":
            total = d.get("total_bytes") or d.get("total_bytes_estimate") or 0
            downloaded = d.get("downloaded_bytes", 0)
            if total:
                self._ui(self.progress_bar.set, downloaded / total)
            speed = (d.get("_speed_str") or "").strip()
            eta = (d.get("_eta_str") or "").strip()
            self._ui(self._set_status, f"{self._label()}  ·  {speed}  ETA {eta}")
        elif d["status"] == "finished":
            # Download done; what follows (merge / audio extract / re-encode)
            # has no byte-level progress, so switch to an animated bar.
            self._ui(self._set_status, f"{self._label()}  ·  merging & preparing…")
            self._ui(self._progress_indeterminate, True)

    # ── Format selection ─────────────────────────────────────────────────

    def _build_format(self, quality: str, prefer_h264: bool) -> str:
        if quality == AUDIO_ONLY:
            return "bestaudio[acodec^=mp4a]/bestaudio/best"

        height = QUALITY_HEIGHTS.get(quality)
        cap = f"[height<={height}]" if height else ""

        chains = []
        if prefer_h264:
            # YouTube ships avc1 + mp4a next to its AV1/Opus streams; picking
            # those turns the conversion step into a remux instead of a
            # CPU-bound re-encode of every file.
            chains.append(f"bestvideo[vcodec^=avc1]{cap}+bestaudio[acodec^=mp4a]")
            chains.append(f"best[vcodec^=avc1][acodec^=mp4a]{cap}")
        chains.append(f"bestvideo{cap}+bestaudio")
        chains.append(f"best{cap}")
        chains.append("best")
        return "/".join(chains)

    # ── Codec detection & conversion ─────────────────────────────────────

    def _get_codecs(self, filepath: str) -> tuple[str, str]:
        try:
            vr = subprocess.run(
                [FFPROBE, "-v", "error", "-select_streams", "v:0",
                 "-show_entries", "stream=codec_name",
                 "-of", "default=noprint_wrappers=1:nokey=1", filepath],
                capture_output=True, text=True, timeout=30, **_SP_KWARGS,
            )
            ar = subprocess.run(
                [FFPROBE, "-v", "error", "-select_streams", "a:0",
                 "-show_entries", "stream=codec_name",
                 "-of", "default=noprint_wrappers=1:nokey=1", filepath],
                capture_output=True, text=True, timeout=30, **_SP_KWARGS,
            )
            return (vr.stdout.strip().lower(), ar.stdout.strip().lower())
        except Exception:
            return ("", "")

    def _ensure_compatible(self, filepath: str, duration: float) -> str:
        vcodec, acodec = self._get_codecs(filepath)
        video_ok = vcodec in ("h264", "")
        audio_ok = acodec in ("aac", "")

        if video_ok and audio_ok:
            return filepath

        base, _ = os.path.splitext(filepath)
        out_path = base + "_compat.mp4"

        parts = ["video" if not video_ok else "", "audio" if not audio_ok else ""]
        label = " & ".join(p for p in parts if p)
        self._ui(self._set_status, f"{self._label()}  ·  converting {label} for Premiere Pro…")

        cmd = [FFMPEG, "-y", "-i", filepath]
        if video_ok:
            cmd += ["-c:v", "copy"]
        else:
            cmd += ["-c:v", "libx264", "-preset", "medium", "-crf", "20",
                    "-pix_fmt", "yuv420p"]
        cmd += ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", out_path]

        # Re-encoding runs slower than real time, so scale the limit with the
        # clip length rather than using a ceiling long videos always blow past.
        timeout = max(900, int(duration * 10)) if duration else 3600

        try:
            self._run_cancellable(cmd, timeout=timeout)
        except Exception:
            if os.path.isfile(out_path):
                os.remove(out_path)
            raise

        if not os.path.isfile(out_path) or os.path.getsize(out_path) == 0:
            raise RuntimeError("ffmpeg produced no output")

        os.remove(filepath)
        os.rename(out_path, filepath)
        return filepath

    def _run_cancellable(self, cmd: list, timeout: int = 600):
        """Run a subprocess so it can be killed when the user hits Cancel."""
        # stderr goes to a file rather than a pipe: ffmpeg is chatty enough to
        # fill a pipe buffer and deadlock while we poll.
        with tempfile.TemporaryFile() as errfile:
            self._proc = subprocess.Popen(
                cmd, stdout=subprocess.DEVNULL, stderr=errfile, **_SP_KWARGS,
            )
            deadline = time.time() + timeout
            try:
                while self._proc.poll() is None:
                    if self.cancel_requested:
                        self._proc.terminate()
                        raise _Cancelled()
                    if time.time() > deadline:
                        self._proc.terminate()
                        raise TimeoutError("Conversion timed out.")
                    time.sleep(0.2)
                if self._proc.returncode != 0:
                    errfile.seek(0)
                    lines = errfile.read().decode("utf-8", "replace").strip().splitlines()
                    raise RuntimeError(
                        "ffmpeg failed: " + (lines[-1] if lines else "unknown error")
                    )
            finally:
                self._proc = None

    # ── Download ─────────────────────────────────────────────────────────

    def _run_queue(self, jobs: list[Job], start: int = 0, done: int = 0,
                   failures: list | None = None):
        """Work through the jobs; the extension may append more meanwhile."""
        failures = failures if failures is not None else []
        cancelled = False
        # Set when a problem would hit every remaining link, so they are left
        # untouched: YouTube's bot check ("sign_in") or unreadable cookies ("cookies").
        block_reason = None

        idx = start
        while idx < len(jobs):
            if self.cancel_requested:
                cancelled = True
                break

            url, quality, prefer_h264, browser = jobs[idx]
            idx += 1
            self.queue_index = idx
            self.current_title = ""
            self._ui(self._progress_indeterminate, False)
            self._ui(self.progress_bar.set, 0)
            self._ui(self._set_status, f"[{idx}/{len(jobs)}] fetching video info…")

            try:
                self._download_one(url, self._build_format(quality, prefer_h264),
                                   quality == AUDIO_ONLY, browser)
                done += 1
                self.finished_urls.add(url)
            except _Cancelled:
                cancelled = True
                break
            except Exception as exc:
                # A cancel during the download surfaces wrapped in DownloadError.
                if self.cancel_requested:
                    cancelled = True
                    break
                msg = str(exc)
                sign_in = self._needs_sign_in(msg)
                if sign_in and browser == COOKIES_OFF:
                    block_reason = "sign_in"
                    break
                if not sign_in and browser != COOKIES_OFF and "cookie" in msg.lower():
                    block_reason = "cookies"
                    break
                if sign_in:
                    failures.append((url, (
                        f"YouTube refused the request even with your {browser} "
                        f"cookies. Make sure you're signed in to YouTube in "
                        f"{browser}, or pick another browser under Browser cookies."
                    )))
                else:
                    failures.append((url, self._humanize_error(msg)))

            self._ui(self.queue_bar.set, idx / len(jobs))
            self._ui(self._set_queue_label, f"{done} / {len(jobs)} done")

        self._ui(self._on_queue_done, jobs, idx, done, failures, cancelled, block_reason)

    def _download_one(self, url: str, fmt: str, is_audio: bool,
                      browser: str = COOKIES_OFF):
        final_ext = ".mp3" if is_audio else ".mp4"
        skipped = False

        def skip_if_saved(info, *, incomplete):
            nonlocal skipped
            if incomplete:
                return None
            path = os.path.splitext(ydl.prepare_filename(info))[0] + final_ext
            if not any(_already_downloaded(p, info["id"])
                       for p in _final_names(path, info["id"])):
                return None
            skipped = True
            return "already downloaded"

        ydl_opts: dict = {
            "format": fmt,
            # A "%" in the folder name is not part of the template.
            "outtmpl": os.path.join(self.output_dir.replace("%", "%%"), NAME_TEMPLATE
                                    + (AUDIO_MARK if is_audio else "") + ".%(ext)s"),
            "match_filter": skip_if_saved,
            "progress_hooks": [self._progress_hook],
            "quiet": True,
            "no_warnings": True,
            "noprogress": True,
            "noplaylist": True,
            "retries": 5,
            "fragment_retries": 5,
            "extractor_retries": 3,
        }

        if self.js_runtimes:
            ydl_opts["js_runtimes"] = self.js_runtimes

        if os.path.isdir(FFMPEG_DIR):
            ydl_opts["ffmpeg_location"] = FFMPEG_DIR

        if browser != COOKIES_OFF:
            # (browser, profile, keyring, container) — defaults for the rest.
            ydl_opts["cookiesfrombrowser"] = (browser.lower(), None, None, None)
        elif cookies := ExtensionCookies.read():
            # Handed over as a stream: yt-dlp writes its cookies back when it
            # closes, which could undo newer ones or outlive the app's cleanup.
            ydl_opts["cookiefile"] = io.StringIO(cookies)

        if is_audio:
            ydl_opts["postprocessors"] = [
                {
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "mp3",
                    "preferredquality": "192",
                }
            ]
        else:
            ydl_opts["merge_output_format"] = "mp4"

        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            info = ydl.extract_info(url, download=True)

            if not info:
                raise RuntimeError("no video information returned")
            if "entries" in info:
                entries = [e for e in (info.get("entries") or []) if e]
                if not entries:
                    raise RuntimeError("nothing to download at this URL")
            else:
                entries = [info]

        saved = False
        for entry in entries:
            if entry.get("title"):
                self.current_title = entry["title"]
            for download in entry.get("requested_downloads") or []:
                path = download.get("filepath")
                if not path or not os.path.isfile(path):
                    continue
                if not is_audio:
                    path = self._ensure_compatible(path, entry.get("duration") or 0)
                path = _claim_final_name(path, entry["id"])
                _remember_download(path, entry["id"])
                saved = True
        if not saved and not skipped:
            raise RuntimeError("the download produced no file")

    def _on_queue_done(self, jobs: list[Job], processed: int, done: int,
                       failures: list, cancelled: bool, block_reason: str | None):
        # The job that hit the problem and everything queued behind it so far.
        blocked = jobs[processed - 1:] if block_reason else []
        if not cancelled and not blocked and processed < len(jobs):
            # More links came in just as the worker was finishing.
            threading.Thread(
                target=self._run_queue, args=(jobs, processed, done, failures), daemon=True,
            ).start()
            return

        total = len(jobs)
        self.downloading = False
        self.cancel_requested = False
        self._progress_indeterminate(False)
        self._set_button_idle()
        self.url_box.configure(state="normal")
        self.progress_bar.set(0)
        self._set_queue_label(f"{done} / {total} done")

        if blocked:
            # Leave only the links that still need downloading in the box, so
            # a retry (automatic or manual) doesn't redo the finished ones.
            # Before any dialog: the extension can add links while one is open.
            queued = {job.url for job in jobs}
            pending = [job.url for job in blocked]
            self._set_urls(pending + [u for u in self._collect_urls() if u not in queued])

        formats = {job.quality == AUDIO_ONLY for job in jobs}
        kind = ("media" if len(formats) > 1
                else "MP3" if formats == {True} else "Premiere Pro-ready MP4")

        if cancelled:
            self._set_status(f"Cancelled — {done} of {total} finished")
            messagebox.showinfo("Cancelled", f"Stopped after {done} of {total} downloads.")
            return

        if failures:
            self._set_status(f"{done} of {total} succeeded · {len(failures)} failed")
            preview = "\n\n".join(f"{u}\n{err}" for u, err in failures[:5])
            if len(failures) > 5:
                preview += f"\n\n…and {len(failures) - 5} more."
            messagebox.showwarning(
                "Finished with errors",
                f"Saved {done} of {total} to:\n{self.output_dir}\n\n"
                f"Failed ({len(failures)}):\n\n{preview}",
            )

        if blocked:
            if self.downloading:
                return  # the extension restarted the queue behind the dialog
            if block_reason == "sign_in" and self.new_cookies:
                # The extension has just delivered the sign-in that was missing.
                self._start_download()
            elif block_reason == "sign_in":
                self._on_sign_in_required(len(blocked))
            else:
                self._on_cookie_read_failed(blocked[0].browser, len(blocked))
            return

        if failures:
            return

        self.queue_bar.set(1.0)
        self._set_status(f"Done — {done} file{'s' if done != 1 else ''} ready!")
        body = (f"{done} {kind} file{'s' if done != 1 else ''} saved to:\n"
                f"{self.output_dir}")
        if messagebox.askyesno("Complete", body + "\n\nOpen the folder now?"):
            self._open_folder(self.output_dir)

    def _set_urls(self, urls: list):
        self.url_box.delete("1.0", "end")
        self.url_box.insert("1.0", "\n".join(urls))
        self._refresh_count()

    def _append_urls(self, urls: list):
        """Add links to the box, which is read-only while a queue runs."""
        if not urls:
            return
        existing = self.url_box.get("1.0", "end").strip()
        self.url_box.configure(state="normal")
        self.url_box.insert("end", ("\n" if existing else "") + "\n".join(urls))
        if self.downloading:
            self.url_box.configure(state="disabled")
        self._refresh_count()

    def _on_sign_in_required(self, pending: int):
        """YouTube's bot check: offer to retry with the user's browser cookies."""
        links = "1 link" if pending == 1 else f"{pending} links"
        intro = (
            "YouTube is asking to confirm you're not a bot. That's common and "
            f"isn't a problem with your links — {links} still to download.\n\n"
        )

        found = _detect_browsers()
        if not found:
            self._set_status("YouTube wants a sign-in — choose a browser under Browser cookies")
            messagebox.showinfo(
                "YouTube wants a sign-in",
                intro + "Sign in to YouTube in your browser, choose that browser "
                "under Options → Browser cookies, and download again.",
            )
            return

        pick = found[0]
        self._set_status("YouTube wants a sign-in — use browser cookies to continue")
        if messagebox.askyesno(
            "YouTube wants a sign-in",
            intro + f"Retry using your YouTube sign-in from {pick}?\n\n"
            "Cookies are read on this computer and sent only to YouTube. "
            "Signed in with a different browser? Click No and choose it under "
            "Options → Browser cookies.",
        ):
            self.cookies_var.set(pick)
            self._start_download()

    def _on_cookie_read_failed(self, browser: str, pending: int):
        self._set_status(f"Couldn't read cookies from {browser}")
        links = "1 link was" if pending == 1 else f"{pending} links were"
        tips = [f"• Check that {browser} is installed and signed in to YouTube."]
        if IS_WINDOWS and browser != "Firefox":
            tips.append(f"• Close {browser} completely and try again — on Windows, "
                        "Chrome-based browsers often block this. Firefox is the "
                        "most reliable choice.")
        if browser == "Safari":
            tips.append("• Safari needs Full Disk Access for this app "
                        "(System Settings → Privacy & Security).")
        tips.append("• Or pick another browser under Options → Browser cookies.")
        messagebox.showerror(
            "Couldn't read browser cookies",
            f"The cookies from {browser} couldn't be read, so {links} not "
            "downloaded.\n\n" + "\n".join(tips),
        )


if __name__ == "__main__":
    App().mainloop()
