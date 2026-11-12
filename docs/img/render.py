#!/usr/bin/env python3
"""Renders each README figure (docs/img/<name>.html) to <name>-light.png and <name>-dark.png: headless Chrome at
2x, then trims the empty bottom of the window. Needs google-chrome and Pillow; fetches the fonts from Google Fonts.

  python3 docs/img/render.py
"""
import subprocess
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
WIDTH, HEIGHT = 920, 1400  # CSS pixels; HEIGHT is more than the figure needs and gets trimmed


def render(name: str, theme: str) -> Path:
    out = HERE / f"{name}-{theme}.png"
    subprocess.run([
        "google-chrome", "--headless=new", "--disable-gpu", "--hide-scrollbars", "--force-device-scale-factor=2",
        f"--window-size={WIDTH},{HEIGHT}", "--virtual-time-budget=8000", f"--screenshot={out}",
        f"{(HERE / f'{name}.html').as_uri()}?{theme}",
    ], check=True, capture_output=True)
    img = Image.open(out).convert("RGB")
    background = img.getpixel((2, img.height - 2))
    rows = [y for y in range(img.height) if any(img.getpixel((x, y)) != background for x in range(0, img.width, 4))]
    assert rows and rows[-1] < img.height - 20, "the figure fills the window: raise HEIGHT"
    img.crop((0, 0, img.width, rows[-1] + 56)).save(out, optimize=True)
    return out


if __name__ == "__main__":
    for name in ("loop", "how"):
        for theme in ("light", "dark"):
            path = render(name, theme)
            print(path.name, Image.open(path).size)
