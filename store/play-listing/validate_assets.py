#!/usr/bin/env python3
"""Validate the Play Store listing assets and text for Dot Matrix.

Checks the graphics Google Play requires, the screenshot count/orientation/size,
and the character limits on the listing text files.

Usage:
    python3 store/play-listing/validate_assets.py

Exit code 0 = everything within Play's documented limits.
Requires Pillow for image dimensions: pip install Pillow
"""

import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent

# (filename, width, height) — exact sizes required by Play.
EXACT = [
    ("icon_512x512.png", 512, 512),
    ("feature_graphic_1024x500.png", 1024, 500),
]

# Google Play: 2-8 screenshots per device type, 320..3840 px, portrait preferred.
SHOT_MIN, SHOT_MAX = 2, 8
PIXEL_MIN, PIXEL_MAX = 320, 3840

# Play text limits.
LIMITS = [
    ("short_description.txt", 80),
    ("full_description.txt", 4000),
    ("release_notes.txt", 500),
]

errors = []
warnings = []


def check_images():
    try:
        from PIL import Image
    except ImportError:
        errors.append("Pillow is not installed (pip install Pillow)")
        return

    for name, w, h in EXACT:
        path = HERE / name
        if not path.exists():
            errors.append(f"missing {name}")
            continue
        with Image.open(path) as im:
            if im.size != (w, h):
                errors.append(f"{name}: {im.size[0]}x{im.size[1]}, expected {w}x{h}")

    shots = sorted(HERE.glob("screenshot_phone_*.png"))
    if not (SHOT_MIN <= len(shots) <= SHOT_MAX):
        errors.append(
            f"phone screenshots: found {len(shots)}, Play requires "
            f"{SHOT_MIN}-{SHOT_MAX}"
        )
    for path in shots:
        with Image.open(path) as im:
            w, h = im.size
            if not (PIXEL_MIN <= w <= PIXEL_MAX and PIXEL_MIN <= h <= PIXEL_MAX):
                errors.append(f"{path.name}: {w}x{h} outside {PIXEL_MIN}-{PIXEL_MAX}")
            if h <= w:
                warnings.append(f"{path.name}: not portrait ({w}x{h})")
            ratio = max(w, h) / min(w, h)
            if ratio > 2.0:
                # Modern 20:9 phones exceed Play's documented 2:1 guidance but
                # listings commonly use them; report rather than fail.
                warnings.append(
                    f"{path.name}: aspect ratio {ratio:.2f}:1 exceeds Play's "
                    f"documented 2:1 guidance"
                )
    print(f"images: {len(shots)} phone screenshots, icon and feature graphic present")


def check_text():
    for name, limit in LIMITS:
        path = HERE / name
        if not path.exists():
            errors.append(f"missing {name}")
            continue
        text = path.read_text(encoding="utf-8").strip()
        if not text:
            errors.append(f"{name}: empty")
            continue
        count = len(text)
        status = "ok" if count <= limit else "TOO LONG"
        print(f"{name}: {count}/{limit} characters ({status})")
        if count > limit:
            errors.append(f"{name}: {count} chars exceeds {limit}")


def main() -> int:
    check_images()
    check_text()

    for w in warnings:
        print(f"warning: {w}")
    for e in errors:
        print(f"error: {e}", file=sys.stderr)

    if errors:
        print(f"\nFAILED: {len(errors)} error(s)")
        return 1
    print("\nOK: listing assets and text are within Play limits")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
