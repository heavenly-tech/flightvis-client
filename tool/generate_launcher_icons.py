#!/usr/bin/env python3
"""Regenerate Android mipmap PNGs, iOS AppIcon PNGs, and docs launcher preview from assets/branding SVGs."""

from __future__ import annotations

import io
import os
from pathlib import Path

import cairosvg
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
BRAND = ROOT / "assets" / "branding"
COMPOSITE = BRAND / "flightvis-launcher-icon.svg"
NOTIF = BRAND / "flightvis-notification-icon.svg"
MONO_FORE = BRAND / "flightvis-launcher-foreground.svg"

ANDROID_DENSITIES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}

IOS_ICONS = {
    "1024.png": 1024,
    "180.png": 180,
    "120.png": 120,
    "114.png": 114,
    "87.png": 87,
    "80.png": 80,
    "76.png": 76,
    "72.png": 72,
    "60.png": 60,
    "58.png": 58,
    "57.png": 57,
    "50.png": 50,
    "40.png": 40,
    "29.png": 29,
    "20.png": 20,
    "167.png": 167,
    "152.png": 152,
    "144.png": 144,
    "100.png": 100,
}


def svg_to_png(svg_path: Path, size: int) -> Image.Image:
    png_bytes = cairosvg.svg2png(
        url=str(svg_path),
        output_width=size,
        output_height=size,
    )
    return Image.open(io.BytesIO(png_bytes)).convert("RGBA")


def save_android_mipmaps() -> None:
    for folder, px in ANDROID_DENSITIES.items():
        out_dir = ROOT / "android" / "app" / "src" / "main" / "res" / folder
        out_dir.mkdir(parents=True, exist_ok=True)
        img = svg_to_png(COMPOSITE, px)
        img.save(out_dir / "ic_launcher.png", optimize=True)


def save_ios_appicon() -> None:
    out_dir = ROOT / "ios" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
    for name, px in IOS_ICONS.items():
        img = svg_to_png(COMPOSITE, px)
        # iOS marketing icon must not use alpha for App Store in some configs; flatten on brand blue.
        if name == "1024.png":
            flat = Image.new("RGB", (px, px), "#1B4D89")
            flat.paste(img, mask=img.split()[3])
            flat.save(out_dir / name, optimize=True)
        else:
            img.save(out_dir / name, optimize=True)


def circle_mask(size: int) -> Image.Image:
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    draw.ellipse((0, 0, size - 1, size - 1), fill=255)
    return mask


def squircle_mask(size: int) -> Image.Image:
    """Approximate Android adaptive squircle with a superellipse."""
    mask = Image.new("L", (size, size), 0)
    cx = cy = (size - 1) / 2.0
    a = b = size / 2.0
    n = 5.0
    for y in range(size):
        for x in range(size):
            nx = abs(x - cx) / a
            ny = abs(y - cy) / b
            if nx**n + ny**n <= 1.0:
                mask.putpixel((x, y), 255)
    return mask


def apply_mask(icon: Image.Image, mask: Image.Image) -> Image.Image:
    out = Image.new("RGBA", icon.size, (0, 0, 0, 0))
    out.paste(icon, (0, 0), mask)
    return out


def themed_monochrome(size: int, tint: tuple[int, int, int], wallpaper: tuple[int, int, int]) -> Image.Image:
    silhouette = svg_to_png(MONO_FORE, size)
    alpha = silhouette.split()[3]
    base = Image.new("RGBA", (size, size), wallpaper + (255,))
    tinted = Image.new("RGBA", (size, size), tint + (255,))
    tinted.putalpha(alpha)
    base.alpha_composite(tinted)
    return base


def draw_label(draw: ImageDraw.ImageDraw, text: str, xy: tuple[int, int]) -> None:
    draw.text(xy, text, fill=(30, 30, 30, 255))


def build_preview() -> Path:
    pad = 16
    cell = 192
    cols = 4
    rows = 3
    labels = [
        "mdpi squircle",
        "mdpi circle",
        "xxxhdpi squircle",
        "xxxhdpi circle",
        "themed light (squircle)",
        "themed dark (circle)",
        "notification",
        "source SVG",
    ]

    width = cols * cell + (cols + 1) * pad
    height = rows * cell + (rows + 1) * pad + 24
    sheet = Image.new("RGBA", (width, height), (245, 247, 250, 255))
    draw = ImageDraw.Draw(sheet)

    mdpi = svg_to_png(COMPOSITE, 48)
    xxx = svg_to_png(COMPOSITE, 192)
    notif = svg_to_png(NOTIF, 48)

    variants = [
        apply_mask(mdpi.resize((cell, cell), Image.Resampling.LANCZOS), squircle_mask(cell)),
        apply_mask(mdpi.resize((cell, cell), Image.Resampling.LANCZOS), circle_mask(cell)),
        apply_mask(xxx.resize((cell, cell), Image.Resampling.LANCZOS), squircle_mask(cell)),
        apply_mask(xxx.resize((cell, cell), Image.Resampling.LANCZOS), circle_mask(cell)),
        apply_mask(
            themed_monochrome(cell, (27, 77, 137), (250, 250, 252)),
            squircle_mask(cell),
        ),
        apply_mask(
            themed_monochrome(cell, (200, 220, 255), (18, 20, 28)),
            circle_mask(cell),
        ),
        _notification_on_status_bar(notif, cell),
        apply_mask(
            svg_to_png(COMPOSITE, 48).resize((cell, cell), Image.Resampling.LANCZOS),
            circle_mask(cell),
        ),
    ]

    for i, img in enumerate(variants):
        col = i % cols
        row = i // cols
        x = pad + col * (cell + pad)
        y = pad + row * (cell + pad)
        sheet.paste(img, (x, y), img if img.mode == "RGBA" else None)
        draw_label(draw, labels[i], (x, y + cell + 4))

    out = ROOT / "docs" / "launcher-icon-preview.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    sheet.convert("RGB").save(out, optimize=True)
    return out


def _notification_on_status_bar(notif: Image.Image, cell: int) -> Image.Image:
    bar_h = cell // 3
    canvas = Image.new("RGBA", (cell, cell), (0, 0, 0, 0))
    bar = Image.new("RGBA", (cell, bar_h), (28, 32, 38, 255))
    canvas.paste(bar, (0, 0))
    icon = notif.resize((bar_h - 16, bar_h - 16), Image.Resampling.LANCZOS)
    canvas.paste(icon, (12, 8), icon)
    return canvas


def main() -> None:
    os.chdir(ROOT)
    save_android_mipmaps()
    save_ios_appicon()
    preview = build_preview()
    print(f"Wrote Android mipmaps, iOS AppIcon PNGs, and {preview.relative_to(ROOT)}")


if __name__ == "__main__":
    main()