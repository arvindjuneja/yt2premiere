"""Offline tests for app.py. Run from the repo root:

    venv/bin/python -m unittest discover tests

Settings, cookies and downloads are redirected to a temporary folder. The
window is created withdrawn; those tests are skipped where Tk can't start.
"""

import datetime
import gc
import http.client
import http.server
import json
import os
import socket
import stat
import sys
import tempfile
import threading
import time
import tkinter
import unittest
from pathlib import Path
from unittest import mock

# Pythons installed by uv can't find their own Tcl/Tk from a venv.
_lib = Path(sys.base_prefix) / "lib"
if (_lib / f"tk{tkinter.TkVersion}" / "tk.tcl").is_file():
    os.environ.setdefault("TCL_LIBRARY", str(_lib / f"tcl{tkinter.TclVersion}"))
    os.environ.setdefault("TK_LIBRARY", str(_lib / f"tk{tkinter.TkVersion}"))

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import yt_dlp  # noqa: E402
from yt_dlp.extractor.common import InfoExtractor  # noqa: E402

import app  # noqa: E402

COOKIES = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tDUMMY\tvalue\n"
RealYoutubeDL = yt_dlp.YoutubeDL  # some tests swap it out
A, B, C = (f"https://www.youtube.com/watch?v={c * 11}" for c in "abc")


class TempDirTest(unittest.TestCase):
    """Keeps settings, history and cookies away from the real ones."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.out = self.dir / "out"
        self.out.mkdir()
        self.patch(app, "_settings_path", lambda: self.dir / "config" / "settings.json")

    def patch(self, *args, **kwargs):
        patcher = mock.patch.object(*args, **kwargs)
        self.addCleanup(patcher.stop)
        return patcher.start()


def request(port, method, path, body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
        conn.request(method, path, body, headers or {})
        response = conn.getresponse()
        return response.status, json.loads(response.read())
    finally:
        conn.close()


class ServerTest(unittest.TestCase):
    def setUp(self):
        self.server = app.ExtensionServer(0)
        self.server.start()
        self.addCleanup(self.server.stop)
        self.port = self.server.server_port

    def answer_next(self, reply):
        def run():
            submission = self.server.submissions.get(timeout=5)
            self.received = submission
            if submission.claim():
                submission.answer(reply)
        threading.Thread(target=run, daemon=True).start()

    def test_ping(self):
        self.assertEqual(self.server.server_address[0], "127.0.0.1")
        self.assertEqual(request(self.port, "GET", "/ping"),
                         (200, {"ok": True, "app": "YT2Premiere-Python"}))

    def test_add_passes_the_submission_on(self):
        reply = {"ok": True, "added": 1, "total": 1, "downloading": True, "cookies": True}
        self.answer_next(reply)
        body = {"urls": [A], "cookies": COOKIES, "start": True}
        origin = {"Origin": "moz-extension://1234"}
        self.assertEqual(request(self.port, "POST", "/add", body, origin), (200, reply))
        self.assertEqual(self.received.urls, [A])
        self.assertEqual(self.received.cookies, COOKIES)
        self.assertIs(self.received.start, True)

    def test_cookies_and_start_are_optional(self):
        self.answer_next({"ok": True})
        request(self.port, "POST", "/add", {"urls": [A]})
        self.assertIsNone(self.received.cookies)
        self.assertIs(self.received.start, False)

    def test_web_pages_are_refused(self):
        for origin in ("https://www.youtube.com", "null", "http://127.0.0.1:47823"):
            for method, path in (("GET", "/ping"), ("POST", "/add")):
                status, data = request(self.port, method, path, {"urls": [A]}, {"Origin": origin})
                self.assertEqual(status, 403)
                self.assertIn("error", data)
        self.assertTrue(self.server.submissions.empty())

    def test_other_host_names_are_refused(self):
        for host in ("evil.example", f"evil.example:{self.port}", "127.0.0.1.evil.example"):
            status, _ = request(self.port, "GET", "/ping", headers={"Host": host})
            self.assertEqual(status, 403, host)
        for host in ("localhost", f"LOCALHOST:{self.port}", "[::1]:1"):
            status, _ = request(self.port, "GET", "/ping", headers={"Host": host})
            self.assertEqual(status, 200, host)

    def test_recognises_another_copy(self):
        self.assertTrue(app._another_copy_answers(self.port))
        with socket.create_server(("127.0.0.1", 0)) as silent:
            self.assertFalse(app._another_copy_answers(silent.getsockname()[1]))

    def test_bad_requests(self):
        for body in ("nonsense", "[" * 100_000, [], {}, {"urls": []}, {"urls": "x"}, {"urls": [1]}):
            status, data = request(self.port, "POST", "/add", body)
            self.assertEqual(status, 400)
            self.assertIn("error", data)
        for length in ("-1", "abc"):
            self.assertEqual(
                request(self.port, "POST", "/add", headers={"Content-Length": length})[0], 400)
        self.assertEqual(request(self.port, "GET", "/nope")[0], 404)
        self.assertEqual(request(self.port, "POST", "/ping", {"urls": [A]})[0], 404)
        self.assertIn("error", request(self.port, "DELETE", "/add")[1])

    def test_oversized_body(self):
        status, data = request(self.port, "POST", "/add", "x" * (app.MAX_REQUEST_BYTES + 1))
        self.assertEqual((status, data), (413, {"error": "too large"}))

    def test_unanswered_submission_is_withdrawn(self):
        self.server.reply_timeout = 0.1
        self.assertEqual(request(self.port, "POST", "/add", {"urls": [A]})[0], 503)
        # The client was told it failed, so the app must not act on it later.
        self.assertFalse(self.server.submissions.get_nowait().claim())

    def test_port_in_use(self):
        with self.assertRaises(OSError):
            app.ExtensionServer(self.port)

    def test_port_override(self):
        for value, port in (("5000", 5000), ("", 47823), ("x", 47823), ("99999", 47823)):
            with mock.patch.dict(os.environ, {"YT2P_PORT": value}):
                self.assertEqual(app._extension_port(), port)


class CookieFileTest(TempDirTest):
    def test_round_trip(self):
        cookies = app.ExtensionCookies
        self.assertIsNone(cookies.read())
        self.assertTrue(cookies.save("old"))
        self.assertTrue(cookies.save(COOKIES))
        self.assertEqual(cookies.read(), COOKIES)
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(cookies.path().stat().st_mode), 0o600)
        cookies.forget()
        self.assertEqual(list(cookies.path().parent.iterdir()), [])

    def test_unwritable_text_is_reported(self):
        self.assertFalse(app.ExtensionCookies.save("\ud800"))
        self.assertIsNone(app.ExtensionCookies.read())


class VersionTest(TempDirTest):
    def test_is_stale(self):
        today = datetime.date(2026, 12, 29)
        for version, stale in (
            ("2026.12.12", False), ("2026.10.30", False), ("2026.10.29", True),
            ("2026.10.29.232901", True), ("2027.01.01", False),
            ("unknown", False), ("2026.10", False), ("2026.13.45", False),
        ):
            self.assertIs(app.is_stale(version, today), stale, version)

    def test_update_command(self):
        with mock.patch.object(app.importlib.util, "find_spec", return_value=object()):
            self.assertEqual(app._update_command()[:3], [sys.executable, "-m", "pip"])
        with mock.patch.object(app.importlib.util, "find_spec", return_value=None):
            with mock.patch.object(app.shutil, "which", return_value="/bin/uv"):
                command = app._update_command()
                self.assertEqual(command[0], "/bin/uv")
                self.assertIn(sys.executable, command)
            with mock.patch.object(app.shutil, "which", return_value=None):
                self.assertIsNone(app._update_command())
                self.assertIn("no pip", app.update_ytdlp())

    def test_update_messages(self):
        self.patch(app, "_update_command", return_value=["pip"])
        run = self.patch(app.subprocess, "run")
        run.return_value = mock.Mock(returncode=1, stdout="", stderr="noise\nno network")
        self.assertEqual(app.update_ytdlp(), "Couldn't update yt-dlp: no network")
        run.return_value = mock.Mock(returncode=0)
        with mock.patch.object(app.importlib.metadata, "version", side_effect=["1", "2"]):
            self.assertIn("Restart the app", app.update_ytdlp())
        with mock.patch.object(app.importlib.metadata, "version", return_value="1"):
            self.assertIn("newest", app.update_ytdlp())
        run.side_effect = OSError("gone")
        self.assertIn("gone", app.update_ytdlp())


class FileNameTest(TempDirTest):
    def claim(self, name, video_id, content):
        path = self.out / name
        path.write_text(content)
        return Path(app._claim_final_name(str(path), video_id))

    def test_second_video_keeps_its_id(self):
        first = self.claim("Same [aaa].mp4", "aaa", "first")
        second = self.claim("Same [bbb].mp4", "bbb", "second")
        self.assertEqual(first.name, "Same.mp4")
        self.assertEqual(second.name, "Same [bbb].mp4")
        self.assertEqual((first.read_text(), second.read_text()), ("first", "second"))

    def test_audio_names(self):
        names = [self.claim(f"Same [{i}].audio.mp3", i, i).name for i in ("aaa", "bbb")]
        self.assertEqual(names, ["Same.mp3", "Same [bbb].mp3"])

    def test_windows_device_names_keep_the_id(self):
        with mock.patch.object(app, "IS_WINDOWS", True):
            self.assertEqual(app._final_names("nul [aaa].mp4", "aaa"), ["nul [aaa].mp4"])
            self.assertEqual(app._final_names("Null [aaa].mp4", "aaa")[0], "Null.mp4")

    def test_failed_rename_leaves_no_empty_file(self):
        with mock.patch.object(app.os, "replace", side_effect=PermissionError):
            path = self.claim("Same [aaa].mp4", "aaa", "first")
        self.assertEqual([p.name for p in self.out.iterdir()], [path.name])

    def test_history_knows_only_the_same_video(self):
        path = self.out / "Same.mp4"
        path.write_text("first")
        self.assertFalse(app._already_downloaded(str(path), "aaa"))
        app._remember_download(str(path), "aaa")
        self.assertTrue(app._already_downloaded(str(path), "aaa"))
        self.assertFalse(app._already_downloaded(str(path), "bbb"))
        path.write_text("replaced by something else")
        self.assertFalse(app._already_downloaded(str(path), "aaa"))
        path.unlink()
        self.assertFalse(app._already_downloaded(str(path), "aaa"))


class MediaHandler(http.server.BaseHTTPRequestHandler):
    """Serves each video as its own id; not media, but yt-dlp doesn't mind."""

    hits: list = []

    def do_GET(self):
        self.hits.append(self.path)
        body = self.path.encode() * 10
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


class FakeYoutubeIE(InfoExtractor):
    _VALID_URL = r"https?://www\.youtube\.com/watch\?v=(?P<id>[\w-]{11})"
    port = 0

    def _real_extract(self, url):
        video_id = self._match_id(url)
        return {"id": video_id, "title": "Same title", "ext": "mp4",
                "url": f"http://127.0.0.1:{self.port}/{video_id}"}


class OfflineYoutubeDL(yt_dlp.YoutubeDL):
    """The real yt-dlp, with YouTube swapped for a local server."""

    created: list = []

    def __init__(self, params):
        self.created.append(params)
        super().__init__(params, auto_init=False)
        self.add_info_extractor(FakeYoutubeIE())


def destroy(window):
    """Close a window without the timers CustomTkinter leaves running."""
    for timer in window.tk.splitlist(window.tk.call("after", "info")):
        window.tk.call("after", "cancel", timer)
    window.destroy()


class AppTest(TempDirTest):
    """Drives the real window class, never shown on screen."""

    def setUp(self):
        super().setUp()
        self.patch(app, "messagebox")
        app.messagebox.askyesno.return_value = False
        environ = mock.patch.dict(os.environ, {"YT2P_PORT": "0"})
        environ.start()
        self.addCleanup(environ.stop)
        self.patch(app.atexit, "register")
        app.ExtensionCookies.save("left over by a crash")
        try:
            self.app = app.App()
        except tkinter.TclError as exc:
            self.skipTest(f"Tk is not available: {exc}")
        self.app.withdraw()
        self.addCleanup(self.close)
        self.app.output_dir = str(self.out)
        self.port = self.app.extension_server.server_port

    def close(self):
        if self.app.extension_server:
            destroy(self.app)
        # Tk objects must be freed on this thread. Left as garbage, they could
        # be collected by the next test's worker and hang it.
        del self.app
        gc.collect()

    def pump(self, until, timeout=10):
        """Run the main loop until the condition holds."""
        deadline = time.time() + timeout

        def check():
            if until() or time.time() > deadline:
                self.app.quit()
            else:
                self.app.after(20, check)
        self.app.after(0, check)
        self.app.mainloop()
        self.assertTrue(until(), "timed out")

    def send(self, urls, start=False, cookies=None):
        replies = []
        body = {"urls": urls, "start": start}
        if cookies:
            body["cookies"] = cookies
        threading.Thread(
            target=lambda: replies.append(request(self.port, "POST", "/add", body)), daemon=True,
        ).start()
        self.pump(lambda: replies)
        self.assertEqual(replies[0][0], 200)
        return replies[0][1]

    def stub_downloads(self, action=lambda url: None):
        """Replace the downloads; each waits until `self.gate` is open."""
        self.gate = threading.Event()
        self.gate.set()
        self.ran = []

        def download(url, *_args):
            self.ran.append(url)
            self.gate.wait(10)
            action(url)
        self.app._download_one = download

    def idle(self):
        return not self.app.downloading

    def test_cookies_are_dropped_at_launch_and_on_exit(self):
        self.assertIsNone(app.ExtensionCookies.read())
        reply = self.send([A], cookies=COOKIES)
        self.assertIs(reply["cookies"], True)
        self.assertEqual(app.ExtensionCookies.read(), COOKIES)
        destroy(self.app)
        self.assertFalse(app.ExtensionCookies.path().exists())

    def test_links_land_in_the_box(self):
        reply = self.send([A, "not a link", A, B])
        self.assertEqual(reply, {"ok": True, "added": 2, "total": 2,
                                 "downloading": False, "cookies": False})
        self.assertEqual(self.send([B, C])["added"], 1)
        self.assertEqual(self.app._collect_urls(), [A, B, C])

    def test_links_sent_during_a_run_follow_on(self):
        self.stub_downloads()
        self.gate.clear()
        self.assertIs(self.send([A], start=True)["downloading"], True)
        self.assertEqual(self.send([A, B], start=True)["added"], 1)
        self.assertEqual(self.send([C])["total"], 3)  # listed, but not started
        self.gate.set()
        self.pump(self.idle)
        self.assertEqual(self.ran, [A, B])
        self.assertEqual(self.app._collect_urls(), [A, B, C])
        # The next submission doesn't repeat what is already saved.
        self.send([C], start=True)
        self.pump(self.idle)
        self.assertEqual(self.ran, [A, B, C])

    def test_link_arriving_as_the_worker_finishes(self):
        self.stub_downloads()
        done = self.app._on_queue_done

        def late(jobs, *args):
            if len(jobs) == 1:
                jobs.extend(self.app._make_jobs([B]))
            done(jobs, *args)
        self.app._on_queue_done = late
        self.send([A], start=True)
        self.pump(self.idle)
        self.assertEqual(self.ran, [A, B])

    def test_cancel_keeps_the_links(self):
        self.stub_downloads()
        self.gate.clear()
        self.send([A, B], start=True)
        self.app._cancel()
        self.assertIs(self.send([C], start=True)["downloading"], False)
        self.gate.set()
        self.pump(self.idle)
        self.assertEqual(self.ran, [A])
        self.assertEqual(self.app._collect_urls(), [A, B, C])

    def test_sign_in_delivered_during_the_run_resumes_it(self):
        def action(_url):
            if app.ExtensionCookies.read() is None or len(self.ran) == 1:
                raise RuntimeError("Sign in to confirm you're not a bot")
        self.stub_downloads(action)
        self.gate.clear()
        self.send([A, B], start=True)
        self.send([C], start=True, cookies=COOKIES)
        self.gate.set()
        self.pump(lambda: self.idle() and len(self.ran) == 4)
        self.assertEqual(self.ran, [A, A, B, C])

    def test_sign_in_block_keeps_every_waiting_link(self):
        def action(_url):
            raise RuntimeError("Sign in to confirm you're not a bot")
        self.stub_downloads(action)
        self.gate.clear()
        self.send([A], start=True)
        self.send([B], start=True)
        self.send([C])
        self.gate.set()
        self.pump(self.idle)
        self.assertEqual(self.app._collect_urls(), [A, B, C])

    def test_no_download_while_updating(self):
        self.stub_downloads()
        self.app.updating = True
        reply = self.send([A], start=True)
        self.assertEqual((reply["added"], reply["downloading"]), (1, False))
        self.assertEqual(self.ran, [])

    def test_update_button_only_when_outdated(self):
        self.assertIn("yt-dlp 20", self.app.footer_label.cget("text"))
        for version, frozen, shown, label in (
            ("2099.01.01", False, False, "Update yt-dlp"),
            ("2020.01.01", False, True, "Update yt-dlp"),
            ("2020.01.01", True, True, "Get new version"),
        ):
            self.app.update_btn.grid_forget()
            with mock.patch.object(yt_dlp.version, "__version__", version), \
                    mock.patch.object(sys, "frozen", frozen, create=True):
                self.app._show_ytdlp_version()
            self.assertEqual(bool(self.app.update_btn.grid_info()), shown)
            self.assertEqual(self.app.update_btn.cget("text"), label)

    def test_update_runs_in_the_background(self):
        self.patch(app, "update_ytdlp", return_value="updated, restart")
        self.app._update_ytdlp()
        self.assertTrue(self.app.updating)
        self.pump(lambda: not self.app.updating)
        self.assertEqual(self.app.footer_label.cget("text"), "updated, restart")

    def test_taken_port_is_mentioned(self):
        with socket.create_server(("127.0.0.1", 0)) as taken, \
                mock.patch.dict(os.environ, {"YT2P_PORT": str(taken.getsockname()[1])}):
            second = app.App()
            second.withdraw()
            try:
                self.assertIsNone(second.extension_server)
                self.assertIn("in use", second.footer_label.cget("text"))
            finally:
                destroy(second)

    def test_second_copy_leaves_the_cookies_alone(self):
        app.ExtensionCookies.save(COOKIES)
        with mock.patch.dict(os.environ, {"YT2P_PORT": str(self.port)}):
            # The first copy answers from its server thread.
            second = app.App()
            second.withdraw()
            destroy(second)
        self.assertEqual(app.ExtensionCookies.read(), COOKIES)

    def test_folder_name_is_not_a_template(self):
        seen = self.patch(app.yt_dlp, "YoutubeDL", side_effect=RuntimeError)
        self.app.output_dir = str(self.dir / "100% %(id)s")
        with self.assertRaises(RuntimeError):
            self.app._download_one(A, "best", False)
        template = seen.call_args[0][0]["outtmpl"]
        with RealYoutubeDL({"outtmpl": template, "quiet": True}) as real:
            name = real.prepare_filename({"id": "x", "title": "漢" * 100, "ext": "mp4"})
        self.assertEqual(Path(name).parent.name, "100% %(id)s")
        self.assertLessEqual(len(Path(name).name.encode()), 200)

    def test_downloads_with_the_same_title(self):
        media = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MediaHandler)
        threading.Thread(target=media.serve_forever, args=(0.05,), daemon=True).start()
        self.addCleanup(media.server_close)
        self.addCleanup(media.shutdown)
        self.patch(FakeYoutubeIE, "port", media.server_port)
        self.patch(app.yt_dlp, "YoutubeDL", OfflineYoutubeDL)
        self.patch(MediaHandler, "hits", [])
        self.patch(OfflineYoutubeDL, "created", [])
        app.ExtensionCookies.save(COOKIES)

        def files():
            return {p.name: p.read_text()[1:12] for p in self.out.glob("*[!o].mp4")}

        expected = {"Same title.mp4": "a" * 11, f"Same title [{'b' * 11}].mp4": "b" * 11}
        self.send([A, B], start=True)
        self.pump(self.idle)
        self.assertEqual(files(), expected)

        # Asking again finds both files instead of fetching or renaming them.
        hits = len(MediaHandler.hits)
        self.send([B, A], start=True)
        self.pump(self.idle)
        self.assertEqual(files(), expected)
        self.assertEqual(len(MediaHandler.hits), hits)
        self.assertIn("Done — 2 files", self.app.status_label.cget("text"))

        # Audio extraction deletes its source, which must not be a saved video.
        if app.shutil.which("ffmpeg"):
            self.app.quality_var.set(app.AUDIO_ONLY)
            self.send([A, B], start=True)
            self.pump(self.idle)
            self.assertEqual(files(), expected)

        # Extension cookies are used, and yt-dlp never writes to their file.
        self.assertIn("cookiefile", OfflineYoutubeDL.created[0])
        self.assertEqual(app.ExtensionCookies.read(), COOKIES)

    def test_browser_cookies_take_precedence(self):
        app.ExtensionCookies.save(COOKIES)
        seen = self.patch(app.yt_dlp, "YoutubeDL", side_effect=RuntimeError)
        with self.assertRaises(RuntimeError):
            self.app._download_one(A, "best", False, "Firefox")
        self.assertNotIn("cookiefile", seen.call_args[0][0])
        self.assertIn("cookiesfrombrowser", seen.call_args[0][0])


if __name__ == "__main__":
    unittest.main()
