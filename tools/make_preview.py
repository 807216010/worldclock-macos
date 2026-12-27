#!/usr/bin/env python3
"""make_preview.py — compose a review sheet of the optimized icon sizes.

Usage: make_preview.py --src <optimized png dir> --out <preview.png>

Requires Pillow.  The sheet shows the 512px master plus the 256/128/64/32/16px
frames on a neutral light background.
"""
import argparse
import os

from PIL import Image, ImageDraw, ImageFont


def load_font(size, bold=False):
    candidates = [
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/SFNSDisplay.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/HelveticaNeue.ttc",
    ]
    for path in candidates:
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size)
            except Exception:
                continue
    return ImageFont.load_default()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--version", default="1.0.3")
    args = ap.parse_args()

    W, H = 1120, 950
    img = Image.new("RGB", (W, H), (241, 243, 247))
    d = ImageDraw.Draw(img)

    # Subtle vertical neutral gradient for a polished review sheet.
    for y in range(H):
        t = y / (H - 1)
        r = int(243 - 12 * t)
        g = int(245 - 12 * t)
        b = int(249 - 11 * t)
        d.line([(0, y), (W, y)], fill=(r, g, b))

    title_font = load_font(30)
    sub_font = load_font(18)
    label_font = load_font(16)
    small_font = load_font(15)

    def text_center(cx, y, s, font, fill):
        bb = d.textbbox((0, 0), s, font=font)
        d.text((cx - (bb[2] - bb[0]) / 2, y), s, font=font, fill=fill)

    # Header
    d.text((48, 34), "WorldClock.app  ·  AppIcon", font=title_font, fill=(28, 38, 66))
    d.text((48, 76), "v%s  ·  pure-code vector icon  ·  macOS universal" % args.version,
           font=sub_font, fill=(104, 114, 134))
    d.line([(48, 108), (W - 48, 108)], fill=(214, 219, 228), width=1)

    # 512px master centered
    im512 = Image.open(os.path.join(args.src, "icon_512.png")).convert("RGBA")
    img.paste(im512, ((W - 512) // 2, 136), im512)
    text_center(W // 2, 658, "512 px  (master)", label_font, (104, 114, 134))

    # Size row: 256, 128, 64, 32, 16 — bottom aligned
    sizes = [256, 128, 64, 32, 16]
    gap = 34
    total = sum(sizes) + gap * (len(sizes) - 1)
    x = (W - total) // 2
    baseline = 888
    for sz in sizes:
        icon = Image.open(os.path.join(args.src, "icon_%d.png" % sz)).convert("RGBA")
        y = baseline - sz
        img.paste(icon, (x, y), icon)
        text_center(x + sz // 2, baseline + 12, "%d px" % sz, label_font, (104, 114, 134))
        x += sz + gap

    d.text((48, H - 34), "AppIcon.icns · indexed PNG · 7 slots (16–512 px)",
           font=small_font, fill=(140, 148, 164))

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    img.save(args.out, format="PNG", optimize=True)
    print("saved", args.out, img.size)


if __name__ == "__main__":
    main()
