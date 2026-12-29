#!/usr/bin/env python3
"""Download the tools the ready-made builds ship with: ffmpeg, ffprobe, deno.

    python packaging/fetch_binaries.py --platform windows --dest packaging/bin
    python packaging/fetch_binaries.py --platform macos --dest packaging/bin

Every archive is checked against the SHA-256 pinned below, which is the one its
publisher lists for it.
The macOS binaries are universal (arm64 + x86_64). Only needs the standard
library, plus `lipo` for macOS.
"""

import argparse
import hashlib
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

LICENSES = Path(__file__).resolve().parent / "licenses"

# Pinned so a release can be rebuilt. New versions need new checksums below.
FFMPEG_VERSION = "9.1"
DENO_VERSION = "2.9.10"

# GPL builds: the app encodes with libx264, which LGPL builds don't contain.
# gyan.dev itself drops old versions; its GitHub releases keep them.
GYAN_URL = (
    "https://github.com/GyanD/codexffmpeg/releases/download/"
    f"{FFMPEG_VERSION}/ffmpeg-{FFMPEG_VERSION}-essentials_build.zip"
)
RIEDL = "https://ffmpeg.martin-riedl.de/download/macos"
RIEDL_BUILDS = {
    "arm64": f"{RIEDL}/arm64/1795207104_{FFMPEG_VERSION}",
    "x86_64": f"{RIEDL}/amd64/1795212433_{FFMPEG_VERSION}",
}
DENO = f"https://github.com/denoland/deno/releases/download/v{DENO_VERSION}"
DENO_TARGETS = {
    "windows": "x86_64-pc-windows-msvc",
    "arm64": "aarch64-apple-darwin",
    "x86_64": "x86_64-apple-darwin",
}

# From <url>.sha256 (martin-riedl.de), <url>.sha256sum (deno) and
# https://www.gyan.dev/ffmpeg/builds/packages/<name>.sha256 (gyan.dev).
SHA256 = {
    GYAN_URL: "b9bbbb3acece000cbeec994f856649354e52c773807841e78908374b24d658fd",
    f"{RIEDL_BUILDS['arm64']}/ffmpeg.zip":
        "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1",
    f"{RIEDL_BUILDS['arm64']}/ffprobe.zip":
        "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd",
    f"{RIEDL_BUILDS['x86_64']}/ffmpeg.zip":
        "35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e",
    f"{RIEDL_BUILDS['x86_64']}/ffprobe.zip":
        "41ca7b7cba7992e33f1da3f1bf54db8ec103a4d387b1bfac3162062e8b1074ad",
    f"{DENO}/deno-x86_64-pc-windows-msvc.zip":
        "a450f28de01bcad49005eb4a1963883e871c19a0a1f642292882e5d079f3482d",
    f"{DENO}/deno-aarch64-apple-darwin.zip":
        "ca251cc3a3e5372d6e3e45fe897f618b85b810996d23397d5c07c2581e7d0b85",
    f"{DENO}/deno-x86_64-apple-darwin.zip":
        "23cf3f22b41bed39eb3b417f75420125241a6813f82d2e13c582b3d7da54f26c",
}


def _open(url: str):
    request = urllib.request.Request(url, headers={"User-Agent": "yt2premiere-build"})
    return urllib.request.urlopen(request, timeout=120)


def download(url: str, folder: Path) -> Path:
    """Fetch url into folder, refusing anything that fails its checksum."""
    print(f"Downloading {url}", flush=True)
    target = folder / url.rsplit("/", 1)[-1]
    digest = hashlib.sha256()
    with _open(url) as response, open(target, "wb") as out:
        while chunk := response.read(1 << 20):
            digest.update(chunk)
            out.write(chunk)
    if digest.hexdigest() != SHA256[url]:
        sys.exit(f"Checksum mismatch for {url}")
    return target


def extract(archive: Path, name: str, target: Path) -> None:
    """Copy the one member called `name` (at any depth) out of a zip."""
    with zipfile.ZipFile(archive) as bundle:
        members = [m for m in bundle.namelist() if m.rsplit("/", 1)[-1] == name]
        if len(members) != 1:
            sys.exit(f"Expected one {name} in {archive.name}, found {len(members)}")
        with bundle.open(members[0]) as source, open(target, "wb") as out:
            shutil.copyfileobj(source, out)
    target.chmod(0o755)


def fetch_windows(dest: Path, work: Path) -> None:
    ffmpeg = download(GYAN_URL, work)
    for name in ("ffmpeg.exe", "ffprobe.exe"):
        extract(ffmpeg, name, dest / name)
    # Lists every library in the build, with its version, and the exact source.
    (dest / "licenses").mkdir(exist_ok=True)
    extract(ffmpeg, "README.txt", dest / "licenses" / "FFmpeg-build.txt")

    url = f"{DENO}/deno-{DENO_TARGETS['windows']}.zip"
    extract(download(url, work), "deno.exe", dest / "deno.exe")


def fetch_macos(dest: Path, work: Path) -> None:
    slices: dict[str, list[Path]] = {"ffmpeg": [], "ffprobe": [], "deno": []}
    for arch, build in RIEDL_BUILDS.items():
        folder = work / arch
        folder.mkdir()
        for name in ("ffmpeg", "ffprobe"):
            url = f"{build}/{name}.zip"
            extract(download(url, folder), name, folder / name)
            slices[name].append(folder / name)

        url = f"{DENO}/deno-{DENO_TARGETS[arch]}.zip"
        extract(download(url, folder), "deno", folder / "deno")
        slices["deno"].append(folder / "deno")

    for name, parts in slices.items():
        subprocess.run(
            ["lipo", "-create", *map(str, parts), "-output", str(dest / name)], check=True
        )
        (dest / name).chmod(0o755)


def write_licenses(dest: Path, platform: str) -> None:
    """The licence texts and source links that have to travel with the binaries."""
    folder = dest / "licenses"
    folder.mkdir(exist_ok=True)
    for text in LICENSES.glob("*.txt"):
        shutil.copy2(text, folder / text.name)

    if platform == "windows":
        builder = GYAN_URL
        libraries = "FFmpeg-build.txt"
    else:
        builder = "\n          ".join(f"{build}/ffmpeg.zip" for build in RIEDL_BUILDS.values())
        libraries = (
            f"{RIEDL_BUILDS['arm64']}/versions.txt\n"
            "Build scripts (they fetch each library's source):\n"
            "          https://git.martin-riedl.de/ffmpeg/build-script"
        )
    (folder / "THIRD-PARTY.txt").write_text(
        f"""Programs shipped with YT → Premiere. They are run as separate processes.

FFmpeg {FFMPEG_VERSION} (ffmpeg, ffprobe), built with GPL components including x264 and x265.
Licence: GNU General Public License v3 (GPL-3.0.txt).
Binaries: {builder}
Source:   https://ffmpeg.org/releases/ffmpeg-{FFMPEG_VERSION}.tar.xz
          https://code.videolan.org/videolan/x264
          https://bitbucket.org/multicoreware/x265_git
Libraries in the build: {libraries}

Deno {DENO_VERSION}
Licence: MIT (deno-MIT.txt).
Source:  https://github.com/denoland/deno/tree/v{DENO_VERSION}
""",
        encoding="utf-8",
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", choices=("windows", "macos"), required=True)
    parser.add_argument("--dest", type=Path, required=True)
    args = parser.parse_args()

    args.dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as work:
        fetch = fetch_windows if args.platform == "windows" else fetch_macos
        fetch(args.dest, Path(work))
    write_licenses(args.dest, args.platform)
    print(f"Done: {args.dest}")


if __name__ == "__main__":
    main()
