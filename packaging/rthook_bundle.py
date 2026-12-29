# PyInstaller runtime hook: runs inside the frozen app, before app.py.
import os
import sys

# A windowed build has no console, so these are None and any stray print or
# library warning would crash.
for _name in ("stdout", "stderr"):
    if getattr(sys, _name) is None:
        setattr(sys, _name, open(os.devnull, "w", encoding="utf-8"))

# app.py and yt-dlp look for deno (and yt-dlp for ffmpeg) on PATH.
os.environ["PATH"] = sys._MEIPASS + os.pathsep + os.environ.get("PATH", "")


def _self_test(report: str) -> None:
    """Check the bundle without opening a window, then exit (used by CI)."""
    import shutil
    import subprocess
    import traceback

    lines = []
    status = 1
    try:
        import customtkinter  # noqa: F401  (loads its theme data)
        import tkinter  # noqa: F401
        import yt_dlp
        from yt_dlp_ejs.yt import solver

        assert solver.core() and solver.lib(), "yt_dlp_ejs scripts are empty"
        lines.append(f"yt-dlp {yt_dlp.version.__version__}")

        assert os.path.isfile(os.path.join(sys._MEIPASS, "assets", "icon.ico")), "no icon"
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        for tool, flag in (("ffmpeg", "-version"), ("ffprobe", "-version"), ("deno", "--version")):
            path = shutil.which(tool)
            root = os.path.normcase(os.path.realpath(sys._MEIPASS))
            inside = path and os.path.normcase(os.path.realpath(path)).startswith(root)
            assert inside, f"{tool} is not bundled (found: {path})"
            out = subprocess.run(
                [path, flag], capture_output=True, text=True, check=True, creationflags=flags
            ).stdout
            lines.append(out.splitlines()[0])

        encoders = subprocess.run(
            [shutil.which("ffmpeg"), "-hide_banner", "-encoders"],
            capture_output=True, text=True, check=True, creationflags=flags,
        ).stdout
        assert "libx264" in encoders, "ffmpeg has no libx264"
        lines.append("OK")
        status = 0
    except BaseException:
        lines.append(traceback.format_exc())
    with open(report, "w", encoding="utf-8") as out:
        out.write("\n".join(lines) + "\n")
    os._exit(status)


if os.environ.get("YT2P_SELFTEST"):
    _self_test(os.environ["YT2P_SELFTEST"])
