#!/usr/bin/env python3
"""Draw the app icon as a Windows .ico: python make_icon.py <output.ico>

The same picture as mac/scripts/make_icon.swift (which needs AppKit), redrawn
with Pillow so the Windows build can make it too.
"""

import sys

from PIL import Image, ImageChops, ImageDraw

SIDE = 1024
STOPS = [(92, 61, 240), (41, 120, 255), (51, 204, 250)]  # indigo to cyan


def _gradient() -> Image.Image:
    """Diagonal three-colour gradient, top left to bottom right."""
    small = 256
    image = Image.new("RGB", (small, small))
    pixels = image.load()
    for y in range(small):
        for x in range(small):
            t = (x + y) / (2 * (small - 1)) * (len(STOPS) - 1)
            i = min(int(t), len(STOPS) - 2)
            f = t - i
            pixels[x, y] = tuple(
                round(a + (b - a) * f) for a, b in zip(STOPS[i], STOPS[i + 1])
            )
    return image.resize((SIDE, SIDE), Image.BICUBIC).convert("RGBA")


def draw() -> Image.Image:
    # Windows icons use more of the canvas than macOS ones: a smaller margin.
    mask = Image.new("L", (SIDE, SIDE), 0)
    ImageDraw.Draw(mask).rounded_rectangle((48, 48, 976, 976), radius=200, fill=255)

    icon = _gradient()

    # Soft highlight across the top half.
    fade = Image.new("L", (1, SIDE), 0)
    for y in range(SIDE // 2):
        fade.putpixel((0, y), round(72 * (1 - y / (SIDE / 2))))
    shine = Image.new("RGBA", (SIDE, SIDE), "white")
    shine.putalpha(fade.resize((SIDE, SIDE)))
    icon.alpha_composite(shine)

    # "Download to line" glyph, with round caps.
    pen = ImageDraw.Draw(icon)
    width = 76
    for line in (
        [(512, 270), (512, 590)],
        [(362, 450), (512, 600), (662, 450)],
        [(330, 750), (694, 750)],
    ):
        pen.line(line, fill="white", width=width, joint="curve")
        for x, y in (line[0], line[-1]):
            pen.ellipse(
                (x - width / 2, y - width / 2, x + width / 2, y + width / 2), fill="white"
            )

    icon.putalpha(ImageChops.multiply(icon.getchannel("A"), mask))
    return icon


def write(path: str) -> None:
    draw().save(path, sizes=[(s, s) for s in (16, 24, 32, 48, 64, 128, 256)])


if __name__ == "__main__":
    write(sys.argv[1])
