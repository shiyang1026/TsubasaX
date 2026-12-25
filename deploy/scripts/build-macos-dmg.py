#!/usr/bin/env python3
"""Build a minimalist Retina macOS DMG installer for TsubasaX.app via dmgbuild and Pillow.

Visual layout matches the approved design spec:
- 620x340 pt Finder window, zero-text Glacier Blue minimal drag-arrow canvas
- @1x (620x340) + @2x (1240x680 @ 144 DPI) Retina background via Pillow
- TsubasaX.app at (168, 170) -> Applications symlink at (452, 170), icon size 112 pt
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

WINDOW_WIDTH = 620
WINDOW_HEIGHT = 340
ICON_SIZE = 112
APP_POS = (168, 170)
APPS_POS = (452, 170)


def render_dmg_background(output_png: Path, scale: int) -> None:
    """Render a zero-text Glacier Blue minimal arrow background using Pillow (2x supersampled)."""
    try:
        from PIL import Image, ImageDraw
    except ImportError as exc:
        raise RuntimeError(
            "Pillow is required to render the DMG background; install it via `pip install Pillow`."
        ) from exc

    width = WINDOW_WIDTH * scale
    height = WINDOW_HEIGHT * scale
    ss = scale * 2
    hi_w = WINDOW_WIDTH * ss
    hi_h = WINDOW_HEIGHT * ss

    # Subtle vertical frost gradient (#F7F9FC -> #EEF2F8)
    grad_col = Image.new("RGBA", (1, hi_h))
    grad_pixels = [
        (
            round(247 + (238 - 247) * (y / max(1, hi_h - 1))),
            round(249 + (242 - 249) * (y / max(1, hi_h - 1))),
            round(252 + (248 - 252) * (y / max(1, hi_h - 1))),
            255,
        )
        for y in range(hi_h)
    ]
    grad_col.putdata(grad_pixels)
    canvas = grad_col.resize((hi_w, hi_h), resample=Image.Resampling.BILINEAR)

    overlay = Image.new("RGBA", (hi_w, hi_h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)

    # Minimal Glacier Blue (#006BD9) directional cue centered at (310, 170) pt
    cx = 310.0 * ss
    cy = 170.0 * ss
    r = 2.4 * ss

    for dx_pt, alpha in ((-22.0, round(255 * 0.30)), (-12.0, round(255 * 0.52))):
        px = cx + dx_pt * ss
        draw.ellipse((px - r, cy - r, px + r, cy + r), fill=(0, 107, 217, alpha))

    arrow_color = (0, 107, 217, round(255 * 0.88))
    stroke = max(1, round(2.6 * ss))
    shaft_x1 = cx - 2.0 * ss
    shaft_x2 = cx + 18.0 * ss
    draw.line([(shaft_x1, cy), (shaft_x2, cy)], fill=arrow_color, width=stroke)
    draw.line(
        [
            (shaft_x2 - 7.5 * ss, cy - 7.0 * ss),
            (shaft_x2, cy),
            (shaft_x2 - 7.5 * ss, cy + 7.0 * ss),
        ],
        fill=arrow_color,
        width=stroke,
        joint="curve",
    )

    composed = Image.alpha_composite(canvas, overlay).convert("RGB")
    final_img = composed.resize((width, height), resample=Image.Resampling.LANCZOS)
    dpi = 72 * scale
    final_img.save(output_png, format="PNG", dpi=(dpi, dpi), optimize=True)


def build_multires_tiff(bg_1x: Path, bg_2x: Path, output_tiff: Path) -> Path:
    if shutil.which("tiffutil"):
        subprocess.run(
            ["tiffutil", "-cathidpicheck", str(bg_1x), str(bg_2x), "-out", str(output_tiff)],
            check=True,
        )
        return output_tiff
    return bg_2x


def build_volume_icns(source_png: Path, output_icns: Path) -> Path | None:
    if not source_png.is_file() or not shutil.which("sips") or not shutil.which("iconutil"):
        return None
    with tempfile.TemporaryDirectory(prefix="tsubasax-volicon-") as tmp:
        iconset = Path(tmp) / "TsubasaXVolume.iconset"
        iconset.mkdir(parents=True)
        sizes = [
            (16, "icon_16x16.png"),
            (32, "icon_16x16@2x.png"),
            (32, "icon_32x32.png"),
            (64, "icon_32x32@2x.png"),
            (128, "icon_128x128.png"),
            (256, "icon_128x128@2x.png"),
            (256, "icon_256x256.png"),
            (512, "icon_256x256@2x.png"),
            (512, "icon_512x512.png"),
            (1024, "icon_512x512@2x.png"),
        ]
        for px, filename in sizes:
            subprocess.run(
                ["sips", "-z", str(px), str(px), str(source_png), "--out", str(iconset / filename)],
                check=True,
                stdout=subprocess.DEVNULL,
            )
        subprocess.run(
            ["iconutil", "-c", "icns", str(iconset), "-o", str(output_icns)],
            check=True,
        )
    return output_icns


def run_dmgbuild(
    app_path: Path,
    output_dmg: Path,
    volume_name: str,
    background_path: Path,
    volume_icns: Path | None,
    dmgbuild_bin: str,
) -> None:
    with tempfile.TemporaryDirectory(prefix="tsubasax-dmgbuild-") as tmp:
        settings_py = Path(tmp) / "dmg_settings.py"
        badge_line = f"icon = {str(volume_icns)!r}\n" if volume_icns else ""
        settings_content = (
            f"format = 'UDZO'\n"
            f"compression_level = 9\n"
            f"files = [{str(app_path)!r}]\n"
            f"symlinks = {{'Applications': '/Applications'}}\n"
            f"icon_locations = {{\n"
            f"    {app_path.name!r}: {APP_POS!r},\n"
            f"    'Applications': {APPS_POS!r},\n"
            f"}}\n"
            f"background = {str(background_path)!r}\n"
            f"{badge_line}"
            f"window_rect = ((200, 200), ({WINDOW_WIDTH}, {WINDOW_HEIGHT}))\n"
            f"default_view = 'icon-view'\n"
            f"show_status_bar = False\n"
            f"show_tab_view = False\n"
            f"show_toolbar = False\n"
            f"show_pathbar = False\n"
            f"show_sidebar = False\n"
            f"icon_size = {ICON_SIZE}\n"
            f"text_size = 13\n"
        )
        settings_py.write_text(settings_content, encoding="utf-8")

        output_dmg.parent.mkdir(parents=True, exist_ok=True)
        if output_dmg.exists():
            output_dmg.unlink()

        subprocess.run(
            [dmgbuild_bin, "-s", str(settings_py), volume_name, str(output_dmg)],
            check=True,
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Build Retina DMG installer for TsubasaX.app")
    parser.add_argument("--app", required=True, type=Path, help="Path to signed/unsigned TsubasaX.app")
    parser.add_argument("--output", required=True, type=Path, help="Destination .dmg file path")
    parser.add_argument("--volume-name", default="TsubasaX", help="Mounted DMG volume name")
    parser.add_argument(
        "--brand-icon",
        type=Path,
        default=Path("assets/brand/tsubasax-icon-1024.png"),
        help="Optional 1024px brand icon for .VolumeIcon.icns",
    )
    parser.add_argument("--dmgbuild", default="dmgbuild", help="Path to dmgbuild executable")
    parser.add_argument(
        "--render-bg-only",
        type=Path,
        default=None,
        help="Optional directory to emit 1x/2x background PNGs without invoking dmgbuild",
    )
    args = parser.parse_args()

    if args.render_bg_only is not None:
        args.render_bg_only.mkdir(parents=True, exist_ok=True)
        render_dmg_background(args.render_bg_only / "dmg_bg_1x.png", scale=1)
        render_dmg_background(args.render_bg_only / "dmg_bg_2x.png", scale=2)
        return 0

    app_path = args.app.resolve()
    if not app_path.is_dir() or app_path.suffix != ".app":
        print(f"ERROR: invalid .app bundle path: {app_path}", file=sys.stderr)
        return 2

    dmgbuild_bin = shutil.which(args.dmgbuild) or (args.dmgbuild if os.path.isfile(args.dmgbuild) else None)
    if not dmgbuild_bin:
        print(f"ERROR: dmgbuild executable not found: {args.dmgbuild}", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="tsubasax-dmg-assets-") as tmp:
        tmp_dir = Path(tmp)
        bg_1x = tmp_dir / "bg_1x.png"
        bg_2x = tmp_dir / "bg_2x.png"
        render_dmg_background(bg_1x, scale=1)
        render_dmg_background(bg_2x, scale=2)
        background = build_multires_tiff(bg_1x, bg_2x, tmp_dir / "background.tiff")
        volume_icns = build_volume_icns(args.brand_icon, tmp_dir / "TsubasaXVolume.icns")
        run_dmgbuild(
            app_path=app_path,
            output_dmg=args.output.resolve(),
            volume_name=args.volume_name,
            background_path=background,
            volume_icns=volume_icns,
            dmgbuild_bin=dmgbuild_bin,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
