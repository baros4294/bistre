#!/usr/bin/env python3
"""Generate all platform brand icon assets deterministically from bistre-icon.svg.

Single source of truth:
  apps/bistre_app/assets/icons/bistre-icon.svg (plate-less, universal viewBox)

Derived outputs:
  apps/bistre_app/assets/icons/bistre_icon.vec
  apps/bistre_app/android/app/src/main/res/mipmap-anydpi-v26/ic_launcher_foreground.xml
  apps/bistre_app/linux/assets/bistre.png (256x256 RGBA)
  apps/bistre_app/windows/runner/resources/app_icon.ico (9-frame PNG-in-ICO)
  .guard/brand_icon_hashes.json (verified by `bistre-tool check`)
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

SVG_REL = "apps/bistre_app/assets/icons/bistre-icon.svg"
VEC_REL = "apps/bistre_app/assets/icons/bistre_icon.vec"
ANDROID_FG_REL = (
    "apps/bistre_app/android/app/src/main/res/mipmap-anydpi-v26/ic_launcher_foreground.xml"
)
LINUX_PNG_REL = "apps/bistre_app/linux/assets/bistre.png"
WINDOWS_ICO_REL = "apps/bistre_app/windows/runner/resources/app_icon.ico"
HASH_MANIFEST_REL = ".guard/brand_icon_hashes.json"

TRACKED_FILES: Tuple[str, ...] = (
    SVG_REL,
    VEC_REL,
    ANDROID_FG_REL,
    LINUX_PNG_REL,
    WINDOWS_ICO_REL,
)

ICO_SIZES: Tuple[int, ...] = (16, 20, 24, 32, 40, 48, 64, 128, 256)
LINUX_PNG_SIZE = 256
ANDROID_SAFE_SCALE = 0.62


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def svg_color_to_android(color: str, opacity: str | None = None) -> str:
    raw = color.strip()
    if raw.lower() == "none":
        return "#00000000"
    if not raw.startswith("#"):
        raise ValueError(f"Unsupported non-hex SVG color: {raw!r}")
    hex_body = raw[1:]
    if len(hex_body) == 3:
        hex_body = "".join(c * 2 for c in hex_body)
    if len(hex_body) != 6:
        raise ValueError(f"Expected #RRGGBB SVG color, got: {raw!r}")
    alpha = 255
    if opacity is not None and opacity.strip() != "":
        alpha = max(0, min(255, round(float(opacity.strip()) * 255.0)))
    return f"#{alpha:02X}{hex_body.upper()}"


def parse_offset(raw: str) -> str:
    s = raw.strip()
    if s.endswith("%"):
        val = float(s[:-1]) / 100.0
    else:
        val = float(s)
    text = f"{val:.4f}".rstrip("0").rstrip(".")
    return text or "0"


def _local_tag(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def _render_android_gradient(
    attr_name: str, grad: ET.Element, indent: str
) -> List[str]:
    kind = _local_tag(grad.tag)
    units = grad.attrib.get("gradientUnits", "objectBoundingBox")
    if units != "userSpaceOnUse":
        raise ValueError(
            f"Gradient {grad.attrib.get('id')!r} must declare gradientUnits=\"userSpaceOnUse\""
        )
    lines = [f'{indent}<aapt:attr name="android:{attr_name}">']
    if kind == "linearGradient":
        lines.extend(
            [
                f"{indent}    <gradient",
                f'{indent}        android:type="linear"',
                f'{indent}        android:startX="{grad.attrib["x1"]}"',
                f'{indent}        android:startY="{grad.attrib["y1"]}"',
                f'{indent}        android:endX="{grad.attrib["x2"]}"',
                f'{indent}        android:endY="{grad.attrib["y2"]}">',
            ]
        )
    elif kind == "radialGradient":
        lines.extend(
            [
                f"{indent}    <gradient",
                f'{indent}        android:type="radial"',
                f'{indent}        android:centerX="{grad.attrib["cx"]}"',
                f'{indent}        android:centerY="{grad.attrib["cy"]}"',
                f'{indent}        android:gradientRadius="{grad.attrib["r"]}">',
            ]
        )
    else:
        raise ValueError(f"Unsupported SVG gradient tag: {kind!r}")

    for child in grad:
        if _local_tag(child.tag) != "stop":
            continue
        offset = parse_offset(child.attrib.get("offset", "0"))
        color = svg_color_to_android(
            child.attrib["stop-color"], child.attrib.get("stop-opacity")
        )
        lines.append(
            f'{indent}        <item android:offset="{offset}" android:color="{color}" />'
        )
    lines.append(f"{indent}    </gradient>")
    lines.append(f"{indent}</aapt:attr>")
    return lines


def _extract_url_id(val: str) -> str | None:
    s = val.strip()
    if s.startswith("url(#") and s.endswith(")"):
        return s[5:-1]
    return None


def svg_to_android_foreground_xml(
    svg_text: str, safe_scale: float = ANDROID_SAFE_SCALE
) -> str:
    """Convert universal plate-less bistre-icon.svg into Android adaptive foreground XML."""
    root = ET.fromstring(svg_text)
    if _local_tag(root.tag) != "svg":
        raise ValueError("Expected <svg> root element")
    viewbox = root.attrib.get("viewBox", "").split()
    if len(viewbox) != 4:
        raise ValueError(f"Expected 4-part viewBox on <svg>, got {viewbox!r}")
    vw, vh = viewbox[2], viewbox[3]
    cx = f"{float(vw) / 2.0:g}"
    cy = f"{float(vh) / 2.0:g}"

    gradients: Dict[str, ET.Element] = {}
    for child in root:
        if _local_tag(child.tag) == "defs":
            for def_el in child:
                tag = _local_tag(def_el.tag)
                if tag in ("linearGradient", "radialGradient"):
                    gid = def_el.attrib.get("id")
                    if gid:
                        gradients[gid] = def_el

    lines: List[str] = [
        '<?xml version="1.0" encoding="utf-8"?>',
        "<!-- Generated from apps/bistre_app/assets/icons/bistre-icon.svg by tools/sync_brand_icons.py. -->",
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"',
        '    xmlns:aapt="http://schemas.android.com/aapt"',
        '    android:width="108dp"',
        '    android:height="108dp"',
        f'    android:viewportWidth="{vw}"',
        f'    android:viewportHeight="{vh}">',
        "    <group",
        f'        android:translateX="{cx}"',
        f'        android:translateY="{cy}"',
        f'        android:scaleX="{safe_scale:g}"',
        f'        android:scaleY="{safe_scale:g}">',
        "        <group",
        f'            android:translateX="-{cx}"',
        f'            android:translateY="-{cy}">',
    ]

    for child in root:
        if _local_tag(child.tag) != "path":
            continue
        d = child.attrib["d"].strip()
        fill = child.attrib.get("fill", "#000000")
        stroke = child.attrib.get("stroke")
        fill_opacity = child.attrib.get("fill-opacity")
        stroke_opacity = child.attrib.get("stroke-opacity")
        stroke_width = child.attrib.get("stroke-width")
        line_cap = child.attrib.get("stroke-linecap")
        line_join = child.attrib.get("stroke-linejoin")

        attrs: List[str] = [f'android:pathData="{d}"']
        nested: List[str] = []

        fill_gid = _extract_url_id(fill)
        if fill_gid is not None:
            if fill_gid not in gradients:
                raise ValueError(f"Unknown fill gradient id: {fill_gid!r}")
            nested.extend(
                _render_android_gradient("fillColor", gradients[fill_gid], "                ")
            )
        elif fill.strip().lower() != "none":
            attrs.append(
                f'android:fillColor="{svg_color_to_android(fill, fill_opacity)}"'
            )

        if stroke is not None and stroke.strip().lower() != "none":
            stroke_gid = _extract_url_id(stroke)
            if stroke_gid is not None:
                if stroke_gid not in gradients:
                    raise ValueError(f"Unknown stroke gradient id: {stroke_gid!r}")
                nested.extend(
                    _render_android_gradient(
                        "strokeColor", gradients[stroke_gid], "                "
                    )
                )
            else:
                attrs.append(
                    f'android:strokeColor="{svg_color_to_android(stroke, stroke_opacity)}"'
                )
            if stroke_width:
                attrs.append(f'android:strokeWidth="{stroke_width}"')
            if line_cap:
                attrs.append(f'android:strokeLineCap="{line_cap}"')
            if line_join:
                attrs.append(f'android:strokeLineJoin="{line_join}"')

        if nested:
            lines.append("            <path")
            for idx, attr in enumerate(attrs):
                suffix = ">" if idx == len(attrs) - 1 else ""
                lines.append(f"                {attr}{suffix}")
            lines.extend(nested)
            lines.append("            </path>")
        else:
            lines.append("            <path")
            for idx, attr in enumerate(attrs):
                suffix = " />" if idx == len(attrs) - 1 else ""
                lines.append(f"                {attr}{suffix}")

    lines.extend(["        </group>", "    </group>", "</vector>", ""])
    return "\n".join(lines)


def pack_png_ico(frames: Sequence[Tuple[int, bytes]]) -> bytes:
    """Pack deterministic 32-bit RGBA PNG frames into a Windows .ico container."""
    if not frames:
        raise ValueError("ICO requires at least one frame")
    count = len(frames)
    header = struct.pack("<HHH", 0, 1, count)
    offset = 6 + count * 16
    entries: List[bytes] = []
    blobs: List[bytes] = []
    for dim, png_bytes in frames:
        if not png_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
            raise ValueError(f"Frame {dim}x{dim} is not a PNG payload")
        w_byte = 0 if dim >= 256 else dim
        h_byte = 0 if dim >= 256 else dim
        entries.append(
            struct.pack("<BBBBHHII", w_byte, h_byte, 0, 0, 1, 32, len(png_bytes), offset)
        )
        blobs.append(png_bytes)
        offset += len(png_bytes)
    return header + b"".join(entries) + b"".join(blobs)


def _encode_png(image) -> bytes:
    buf = io.BytesIO()
    image.save(buf, format="PNG", optimize=True, compress_level=9)
    return buf.getvalue()


def _resolve_exe(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    if os.name == "nt":
        for ext in (".bat", ".exe", ".cmd"):
            found = shutil.which(name + ext)
            if found:
                return found
    raise FileNotFoundError(f"Required tool not found on PATH: {name}")


def compile_svg_to_vec(repo_root: Path) -> None:
    app_dir = repo_root / "apps/bistre_app"
    dart_exe = _resolve_exe("dart")
    cmd = [
        dart_exe,
        "run",
        "vector_graphics_compiler",
        "-i",
        "assets/icons/bistre-icon.svg",
        "-o",
        "assets/icons/bistre_icon.vec",
    ]
    subprocess.run(cmd, cwd=app_dir, check=True)


def rasterize_vec_master(repo_root: Path, out_png: Path) -> None:
    app_dir = repo_root / "apps/bistre_app"
    flutter_exe = _resolve_exe("flutter")
    env = os.environ.copy()
    env["BISTRE_ICON_RASTER_OUT"] = str(out_png)
    cmd = [
        flutter_exe,
        "test",
        "--no-pub",
        "-P",
        "icon_render",
        "test/brand_icon_rasterizer_test.dart",
    ]
    subprocess.run(cmd, cwd=app_dir, env=env, check=True)
    if not out_png.is_file():
        raise RuntimeError(f"Flutter rasterizer did not write {out_png}")


def generate_rasters_from_master(
    master_png: Path, linux_png: Path, windows_ico: Path
) -> None:
    from PIL import Image

    with Image.open(master_png) as src:
        master = src.convert("RGBA")
        linux_img = master.resize(
            (LINUX_PNG_SIZE, LINUX_PNG_SIZE), Image.Resampling.LANCZOS
        )
        linux_png.parent.mkdir(parents=True, exist_ok=True)
        linux_png.write_bytes(_encode_png(linux_img))

        ico_frames: List[Tuple[int, bytes]] = []
        for dim in ICO_SIZES:
            resized = master.resize((dim, dim), Image.Resampling.LANCZOS)
            ico_frames.append((dim, _encode_png(resized)))
        windows_ico.parent.mkdir(parents=True, exist_ok=True)
        windows_ico.write_bytes(pack_png_ico(ico_frames))


def render_preview_strip(master_png: Path, preview_out: Path) -> None:
    """Render an inspection sheet across dark/light taskbars and Android adaptive plate."""
    from PIL import Image, ImageDraw

    with Image.open(master_png) as src:
        master = src.convert("RGBA")

    backgrounds = [
        ("Win11 Dark #1C1C1C", (0x1C, 0x1C, 0x1C, 255), False),
        ("Win11 Light #F3F3F3", (0xF3, 0xF3, 0xF3, 255), False),
        ("Bistre Night #161310", (0x16, 0x13, 0x10, 255), False),
        ("Bistre Day #FAF6EE", (0xFA, 0xF6, 0xEE, 255), False),
        ("Android #F2ECE0", (0xF2, 0xEC, 0xE0, 255), True),
    ]
    sizes_1x = [16, 20, 24, 32, 48, 96]
    sizes_4x = [16, 20, 24, 32]
    row_h = 148
    width = 1200
    height = row_h * len(backgrounds)
    sheet = Image.new("RGBA", (width, height), (0, 0, 0, 255))
    draw = ImageDraw.Draw(sheet)

    for row_idx, (label, bg, is_android) in enumerate(backgrounds):
        y0 = row_idx * row_h
        draw.rectangle([0, y0, width, y0 + row_h], fill=bg)
        is_dark = (bg[0] + bg[1] + bg[2]) / 3 < 128
        fg = (235, 225, 210, 255) if is_dark else (45, 30, 20, 255)
        draw.text((14, y0 + 10), label, fill=fg)

        x = 22
        for dim in sizes_1x:
            if is_android:
                icon = Image.new("RGBA", (dim, dim), (0xF2, 0xEC, 0xE0, 255))
                inner_dim = max(1, round(dim * ANDROID_SAFE_SCALE))
                fg_img = master.resize((inner_dim, inner_dim), Image.Resampling.LANCZOS)
                off = (dim - inner_dim) // 2
                icon.alpha_composite(fg_img, (off, off))
            else:
                icon = master.resize((dim, dim), Image.Resampling.LANCZOS)
            cy = y0 + 36 + (96 - dim) // 2
            sheet.alpha_composite(icon, (x, cy))
            draw.text((x, y0 + row_h - 18), f"{dim}", fill=fg)
            x += max(dim, 28) + 20

        x = 470
        draw.text((x, y0 + 10), "4x nearest-neighbor pixel zoom:", fill=fg)
        for dim in sizes_4x:
            small = master.resize((dim, dim), Image.Resampling.LANCZOS)
            if is_android:
                tile = Image.new("RGBA", (dim, dim), (0xF2, 0xEC, 0xE0, 255))
                inner_dim = max(1, round(dim * ANDROID_SAFE_SCALE))
                fg_img = master.resize((inner_dim, inner_dim), Image.Resampling.LANCZOS)
                off = (dim - inner_dim) // 2
                tile.alpha_composite(fg_img, (off, off))
                small = tile
            zoomed = small.resize((dim * 4, dim * 4), Image.Resampling.NEAREST)
            cy = y0 + 28 + (128 - dim * 4) // 2
            sheet.alpha_composite(zoomed, (x, cy))
            draw.text((x, y0 + row_h - 18), f"{dim}px x4", fill=fg)
            x += dim * 4 + 28

    preview_out.parent.mkdir(parents=True, exist_ok=True)
    sheet.convert("RGB").save(preview_out, format="PNG")


def compute_manifest(repo_root: Path) -> Dict[str, object]:
    files = {rel: sha256_file(repo_root / rel) for rel in TRACKED_FILES}
    return {"format": 1, "files": files}


def verify_manifest(repo_root: Path) -> List[str]:
    manifest_path = repo_root / HASH_MANIFEST_REL
    if not manifest_path.is_file():
        return [f"Missing brand icon hash manifest: {HASH_MANIFEST_REL}"]
    data = json.loads(manifest_path.read_text(encoding="utf-8"))
    expected = data.get("files", {})
    errors: List[str] = []
    for rel in TRACKED_FILES:
        path = repo_root / rel
        if not path.is_file():
            errors.append(f"Missing tracked brand icon file: {rel}")
            continue
        actual = sha256_file(path)
        want = expected.get(rel)
        if actual != want:
            errors.append(f"Drift in {rel}: manifest={want!r}, actual={actual!r}")
    return errors


def sync_all(repo_root: Path, preview_out: Path | None = None) -> Dict[str, object]:
    svg_path = repo_root / SVG_REL
    svg_text = svg_path.read_text(encoding="utf-8")

    android_xml = svg_to_android_foreground_xml(svg_text)
    android_path = repo_root / ANDROID_FG_REL
    android_path.parent.mkdir(parents=True, exist_ok=True)
    android_path.write_text(android_xml, encoding="utf-8", newline="\n")

    compile_svg_to_vec(repo_root)

    with tempfile.TemporaryDirectory(prefix="bistre_brand_icon_") as tmp:
        master_png = Path(tmp) / "bistre_master_1024.png"
        rasterize_vec_master(repo_root, master_png)
        generate_rasters_from_master(
            master_png, repo_root / LINUX_PNG_REL, repo_root / WINDOWS_ICO_REL
        )
        if preview_out is not None:
            render_preview_strip(master_png, preview_out)

    manifest = compute_manifest(repo_root)
    manifest_path = repo_root / HASH_MANIFEST_REL
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    return manifest


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify tracked brand icon hashes against .guard/brand_icon_hashes.json.",
    )
    parser.add_argument(
        "--preview",
        type=Path,
        default=None,
        help="Optional PNG output path for a multi-background small-resolution inspection sheet.",
    )
    args = parser.parse_args(argv)
    repo_root = Path(__file__).resolve().parent.parent

    if args.check:
        errors = verify_manifest(repo_root)
        if errors:
            for err in errors:
                print(f"ERROR: {err}", file=sys.stderr)
            return 1
        print("brand icons: OK")
        return 0

    manifest = sync_all(repo_root, preview_out=args.preview)
    print(f"Synced {len(manifest['files'])} brand icon files -> {HASH_MANIFEST_REL}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
