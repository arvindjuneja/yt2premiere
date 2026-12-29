# PyInstaller spec for app.py: one folder, no console window.
#
#   python packaging/fetch_binaries.py --platform windows --dest packaging/bin
#   pyinstaller --noconfirm packaging/yt2premiere.spec
#
# YT2P_BINARIES points at another folder holding ffmpeg, ffprobe and deno.
# The Windows build is the one that ships; on macOS this is only a check of the
# spec (the Mac download is built by mac/build.sh).
import os
import sys
import sysconfig
from importlib.metadata import distribution

from PyInstaller.utils.hooks import collect_all, collect_data_files

ROOT = os.path.dirname(SPECPATH)
BIN = os.path.abspath(os.environ.get("YT2P_BINARIES", os.path.join(SPECPATH, "bin")))
EXE_SUFFIX = ".exe" if sys.platform == "win32" else ""

# app.py's _resource_dir() is sys._MEIPASS, so the tools go to the bundle root.
binaries = []
for tool in ("ffmpeg", "ffprobe", "deno"):
    path = os.path.join(BIN, tool + EXE_SUFFIX)
    if not os.path.isfile(path):
        raise SystemExit(f"Missing {path}: run packaging/fetch_binaries.py first")
    binaries.append((path, "."))

sys.path.insert(0, SPECPATH)
import make_icon  # noqa: E402

os.makedirs(workpath, exist_ok=True)
icon = os.path.join(workpath, "icon.ico")
make_icon.write(icon)

datas = [(icon, "assets")] + collect_data_files("customtkinter")
licenses = os.path.join(BIN, "licenses")
if os.path.isdir(licenses):
    datas.append((licenses, "licenses"))

# The Python packages in the bundle want their licence texts shipped as well.
for name in (
    "yt-dlp", "yt-dlp-ejs", "customtkinter", "darkdetect", "packaging", "brotli",
    "certifi", "charset-normalizer", "idna", "pycryptodomex", "requests",
    "setuptools", "urllib3", "websockets",
):
    package = distribution(name)
    texts = [f for f in package.files or [] if ".dist-info" in f.parts[0]
             and f.name.upper().startswith(("LICEN", "COPYING", "NOTICE"))]
    if not texts:
        raise SystemExit(f"No licence text found for {name}")
    datas += [(str(package.locate_file(f)), f"licenses/python/{name}") for f in texts]
# Windows keeps Python's own licence (with Tcl/Tk and OpenSSL) next to python.exe.
for folder in (sys.base_prefix, sysconfig.get_path("stdlib")):
    if os.path.isfile(os.path.join(folder, "LICENSE.txt")):
        datas.append((os.path.join(folder, "LICENSE.txt"), "licenses/python"))
        break
else:
    raise SystemExit("No licence text found for Python")

# yt-dlp loads its extractors and the challenge solver scripts dynamically.
hiddenimports = []
for package in ("yt_dlp", "yt_dlp_ejs"):
    package_datas, package_binaries, package_imports = collect_all(package)
    datas += package_datas
    binaries += package_binaries
    hiddenimports += package_imports

a = Analysis(
    [os.path.join(ROOT, "app.py")],
    pathex=[ROOT],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    # Not used by app.py. mutagen and PyInstaller are GPL: yt-dlp only needs the
    # first to embed thumbnails, and the second just for its own PyInstaller hook.
    # Pillow is only here to draw the icon.
    excludes=["mutagen", "PyInstaller", "PIL"],
    runtime_hooks=[os.path.join(SPECPATH, "rthook_bundle.py")],
)
pyz = PYZ(a.pure)
exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="YT2Premiere",
    console=False,
    upx=False,
    icon=icon if sys.platform == "win32" else None,
)
coll = COLLECT(exe, a.binaries, a.datas, upx=False, name="YT2Premiere")
