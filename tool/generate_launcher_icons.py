#!/usr/bin/env python3
"""Regenerate launcher / notification assets from assets/branding/site-icon*.svg.

Android adaptive icons are a 108 dp canvas. The center 66 dp is the safe zone
that circular and squircle masks must not crop. The full-color site icon is
fitted into that zone for the foreground layer. The paper-airplane silhouette
is written only as the <monochrome> layer (mipmap-anydpi-v33) for themed icons.
"""

from __future__ import annotations

import io
import os
from pathlib import Path

import cairosvg
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
BRAND = ROOT / "assets" / "branding"
RES = ROOT / "android" / "app" / "src" / "main" / "res"

SITE_ICON = BRAND / "site-icon.svg"
SITE_FAVICON = SITE_ICON
MONO_SILHOUETTE = BRAND / "site-icon-silhouette.svg"
NOTIF_SILHOUETTE = BRAND / "site-icon-notification.svg"

# public/site.webmanifest theme_color
ADAPTIVE_BACKGROUND = "#152B52"
# Inner region of the 108 dp adaptive canvas that OEM masks must not clip.
SAFE_ZONE_FRACTION = 66 / 108

ANDROID_DENSITIES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}

# 108 dp foreground / monochrome layers.
FOREGROUND_DENSITIES = {
    "drawable-mdpi": 108,
    "drawable-hdpi": 162,
    "drawable-xhdpi": 216,
    "drawable-xxhdpi": 324,
    "drawable-xxxhdpi": 432,
}

NOTIFICATION_DENSITIES = {
    "drawable-mdpi": 24,
    "drawable-hdpi": 36,
    "drawable-xhdpi": 48,
    "drawable-xxhdpi": 72,
    "drawable-xxxhdpi": 96,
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

ADAPTIVE_XML_COLOR = """<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background"/>
    <foreground android:drawable="@drawable/ic_launcher_foreground"/>
</adaptive-icon>
"""

ADAPTIVE_XML_THEMED = """<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background"/>
    <foreground android:drawable="@drawable/ic_launcher_foreground"/>
    <monochrome android:drawable="@drawable/ic_launcher_monochrome"/>
</adaptive-icon>
"""


def svg_to_png(svg_path: Path, size: int) -> Image.Image:
    png_bytes = cairosvg.svg2png(
        url=str(svg_path),
        output_width=size,
        output_height=size,
    )
    return Image.open(io.BytesIO(png_bytes)).convert("RGBA")


def _hex_rgb(h: str) -> tuple[int, int, int]:
    h = h.lstrip("#")
    return tuple(int(h[i : i + 2], 16) for i in (0, 2, 4))


def fit_artwork(src: Image.Image, canvas: int, fraction: float = SAFE_ZONE_FRACTION) -> Image.Image:
    """Place src so its opaque bounds stay inside the center `fraction` of `canvas`.

    The limit is the safe-zone circle (diameter = fraction * canvas), not the
    square, because the paper airplane sits in the corner of the artwork.
    """
    bbox = src.getbbox()
    out = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    if bbox is None:
        return out
    bw = bbox[2] - bbox[0]
    bh = bbox[3] - bbox[1]
    diag = (bw * bw + bh * bh) ** 0.5
    if diag <= 0:
        return out
    target = fraction * canvas
    scale = target / diag
    new_w = max(1, int(round(src.width * scale)))
    new_h = max(1, int(round(src.height * scale)))
    resized = src.resize((new_w, new_h), Image.Resampling.LANCZOS)
    rb = resized.getbbox()
    if rb is None:
        return out
    cx = (rb[0] + rb[2]) / 2
    cy = (rb[1] + rb[3]) / 2
    left = int(round(canvas / 2 - cx))
    top = int(round(canvas / 2 - cy))
    layer = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    layer.paste(resized, (left, top))
    return Image.alpha_composite(out, layer)


def _flatten(icon: Image.Image, size: int) -> Image.Image:
    img = icon.resize((size, size), Image.Resampling.LANCZOS) if icon.size != (size, size) else icon
    flat = Image.new("RGBA", (size, size), _hex_rgb(ADAPTIVE_BACKGROUND) + (255,))
    flat.alpha_composite(img)
    return flat


def save_android_mipmaps(color_src: Image.Image) -> None:
    """Opaque legacy icons. Transparent corners were being read as a mask."""
    for folder, px in ANDROID_DENSITIES.items():
        out_dir = RES / folder
        out_dir.mkdir(parents=True, exist_ok=True)
        flat = _flatten(color_src, px)
        flat.save(out_dir / "ic_launcher.png", optimize=True)
        flat.save(out_dir / "ic_launcher_round.png", optimize=True)


def save_adaptive_layers(color_src: Image.Image, mono_src: Image.Image) -> None:
    # Unqualified drawable/ is mdpi. A 432 px bitmap there is scaled as 432 dp
    # and cropped by the 108 dp adaptive viewport.
    for name in ("ic_launcher_foreground.png", "ic_launcher_monochrome.png"):
        stale = RES / "drawable" / name
        if stale.exists():
            stale.unlink()

    for folder, px in FOREGROUND_DENSITIES.items():
        out_dir = RES / folder
        out_dir.mkdir(parents=True, exist_ok=True)
        fit_artwork(color_src, px).save(out_dir / "ic_launcher_foreground.png", optimize=True)
        fit_artwork(mono_src, px).save(out_dir / "ic_launcher_monochrome.png", optimize=True)

    v26 = RES / "mipmap-anydpi-v26"
    v33 = RES / "mipmap-anydpi-v33"
    v26.mkdir(parents=True, exist_ok=True)
    v33.mkdir(parents=True, exist_ok=True)
    for directory, xml in (
        (v26, ADAPTIVE_XML_COLOR),
        (v33, ADAPTIVE_XML_THEMED),
    ):
        (directory / "ic_launcher.xml").write_text(xml)
        (directory / "ic_launcher_round.xml").write_text(xml)


def save_notification_pngs() -> None:
    for folder, px in NOTIFICATION_DENSITIES.items():
        out_dir = RES / folder
        out_dir.mkdir(parents=True, exist_ok=True)
        img = svg_to_png(NOTIF_SILHOUETTE, px)
        img.save(out_dir / "ic_tracker_notification.png", optimize=True)


def save_ios_appicon() -> None:
    out_dir = ROOT / "ios" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
    for name, px in IOS_ICONS.items():
        img = svg_to_png(SITE_ICON, px)
        if name == "1024.png":
            flat = Image.new("RGB", (px, px), ADAPTIVE_BACKGROUND)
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
    mask = Image.new("L", (size, size), 0)
    cx = cy = (size - 1) / 2.0
    a = b = size / 2.0
    n = 5.0
    px = mask.load()
    for y in range(size):
        for x in range(size):
            nx = abs(x - cx) / a
            ny = abs(y - cy) / b
            if nx**n + ny**n <= 1.0:
                px[x, y] = 255
    return mask


def apply_mask(icon: Image.Image, mask: Image.Image) -> Image.Image:
    out = Image.new("RGBA", icon.size, (0, 0, 0, 0))
    out.paste(icon, (0, 0), mask)
    return out


def launcher_layer(color_src: Image.Image, size: int) -> Image.Image:
    """Full 108 dp adaptive layer: safe-zone foreground over the manifest background."""
    base = Image.new("RGBA", (size, size), _hex_rgb(ADAPTIVE_BACKGROUND) + (255,))
    base.alpha_composite(fit_artwork(color_src, size))
    return base


def android_visible(layer: Image.Image, mask_fn, viewport: float = 72 / 108) -> Image.Image:
    """Center viewport of the adaptive layer, then the launcher mask."""
    w, h = layer.size
    side = int(round(w * viewport))
    left = (w - side) // 2
    top = (h - side) // 2
    visible = layer.crop((left, top, left + side, top + side))
    return apply_mask(visible, mask_fn(side))


def themed_monochrome(mono_src: Image.Image, size: int, tint: tuple[int, int, int], wallpaper: tuple[int, int, int]) -> Image.Image:
    silhouette = fit_artwork(mono_src, size)
    alpha = silhouette.split()[3]
    base = Image.new("RGBA", (size, size), wallpaper + (255,))
    tinted = Image.new("RGBA", (size, size), tint + (255,))
    tinted.putalpha(alpha)
    base.alpha_composite(tinted)
    return base


def draw_label(draw: ImageDraw.ImageDraw, text: str, xy: tuple[int, int]) -> None:
    draw.text(xy, text, fill=(30, 30, 30, 255))


def _notification_on_status_bar(notif: Image.Image, cell: int) -> Image.Image:
    bar_h = cell // 3
    canvas = Image.new("RGBA", (cell, cell), (0, 0, 0, 0))
    bar = Image.new("RGBA", (cell, bar_h), (28, 32, 38, 255))
    canvas.paste(bar, (0, 0))
    icon = notif.resize((bar_h - 16, bar_h - 16), Image.Resampling.LANCZOS)
    canvas.paste(icon, (12, 8), icon)
    return canvas


def build_preview(color_src: Image.Image, mono_src: Image.Image) -> Path:
    pad = 16
    cell = 192
    cols = 4
    rows = 3
    labels = [
        "adaptive squircle",
        "adaptive circle",
        "legacy mdpi",
        "legacy xxxhdpi",
        "themed light (squircle)",
        "themed dark (circle)",
        "notification",
        "site favicon (48)",
    ]

    width = cols * cell + (cols + 1) * pad
    height = rows * cell + (rows + 1) * pad + 24
    sheet = Image.new("RGBA", (width, height), (245, 247, 250, 255))
    draw = ImageDraw.Draw(sheet)

    layer = launcher_layer(color_src, 432)
    legacy_mdpi = _flatten(color_src, 48)
    legacy_xxx = _flatten(color_src, 192)
    notif = svg_to_png(NOTIF_SILHOUETTE, 48)
    favicon = svg_to_png(SITE_FAVICON, 48)

    def tile(im: Image.Image) -> Image.Image:
        return im.resize((cell, cell), Image.Resampling.LANCZOS)

    variants = [
        tile(android_visible(layer, squircle_mask)),
        tile(android_visible(layer, circle_mask)),
        tile(legacy_mdpi),
        tile(legacy_xxx),
        tile(android_visible(themed_monochrome(mono_src, 432, (21, 43, 82), (250, 250, 252)), squircle_mask)),
        tile(android_visible(themed_monochrome(mono_src, 432, (160, 190, 235), (18, 20, 28)), circle_mask)),
        _notification_on_status_bar(notif, cell),
        tile(favicon),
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


def _assert_safe_zone(layer: Image.Image, name: str) -> None:
    """Opaque foreground pixels must stay inside the 66 dp safe circle."""
    bbox = layer.getbbox()
    if bbox is None:
        raise SystemExit(f"{name} is empty")
    w, h = layer.size
    cx = (w - 1) / 2
    cy = (h - 1) / 2
    radius = SAFE_ZONE_FRACTION * w / 2
    pixels = layer.load()
    outside = 0
    for y in range(h):
        for x in range(w):
            if pixels[x, y][3] < 200:
                continue
            if (x - cx) ** 2 + (y - cy) ** 2 > (radius + 1) ** 2:
                outside += 1
    if outside:
        raise SystemExit(f"{name}: {outside} opaque pixels outside the 66 dp safe zone")


def main() -> None:
    os.chdir(ROOT)
    color_src = svg_to_png(SITE_ICON, 1024)
    mono_src = svg_to_png(MONO_SILHOUETTE, 1024)
    save_android_mipmaps(color_src)
    save_adaptive_layers(color_src, mono_src)
    save_notification_pngs()
    save_ios_appicon()
    fg = Image.open(RES / "drawable-xxxhdpi" / "ic_launcher_foreground.png").convert("RGBA")
    mono = Image.open(RES / "drawable-xxxhdpi" / "ic_launcher_monochrome.png").convert("RGBA")
    _assert_safe_zone(fg, "foreground")
    _assert_safe_zone(mono, "monochrome")
    preview = build_preview(color_src, mono_src)
    print(f"Wrote launcher assets and {preview.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
