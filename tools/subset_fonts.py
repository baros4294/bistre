#!/usr/bin/env python3
"""Subset bundled Inter and JetBrains Mono TTF assets and refresh sha256sums.txt.

Strips unused script ranges (e.g. Cyrillic) and large duplicated OpenType GSUB
ligature tables while preserving Basic Latin, Latin-1, Latin Extended-A/B,
Vietnamese (Latin Extended Additional), Greek math symbols, punctuation,
arrows, mathematical operators, and box drawing.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import subprocess
import sys
import tempfile
from pathlib import Path

FONTS_DIR = Path(__file__).resolve().parent.parent / "apps" / "bistre_app" / "assets" / "fonts"

# Unicode ranges required by Bistre UI (en, vi), Markdown, code blocks, and inline math.
# Arabic script is served lazily by noto-sans-arabic-regular.ttf and full TeX math by
# noto-sans-math-regular.ttf via LazyFontGate.
COMMON_UNICODES = ",".join(
    [
        "U+0020-007E",  # Basic Latin
        "U+00A0-00FF",  # Latin-1 Supplement
        "U+0102-0103",  # Vietnamese Ă/ă
        "U+0110-0111",  # Vietnamese Đ/đ
        "U+0128-0129",  # Vietnamese Ĩ/ĩ
        "U+0168-0169",  # Vietnamese Ũ/ũ
        "U+01A0-01A1",  # Vietnamese Ơ/ơ
        "U+01AF-01B0",  # Vietnamese Ư/ư
        "U+0370-03FF",  # Greek and Coptic (math symbols: τ, Δ, π, Σ, etc.)
        "U+1EA0-1EF9",  # Vietnamese precomposed diacritics
        "U+2010-2026",  # Hyphens, dashes, quotes, bullet, ellipsis
        "U+2030-203A",  # Per mille, primes, guillemets
        "U+20AC",       # Euro sign
        "U+2122",       # Trademark
        "U+2190-2199",  # Basic arrows
        "U+21D0-21D4",  # Double arrows
        "U+2200-2265",  # Core mathematical operators
        "U+2500-257F",  # Box Drawing (code/CLI diagrams)
        "U+25A0-25CF",  # Geometric Shapes
        "U+2713-2717",  # Checkmarks / crosses
    ]
)

FONT_SPECS: tuple[tuple[str, str], ...] = (
    ("inter-variable.ttf", "kern,ccmp,mark,mkmk,locl,calt,tnum"),
    ("newsreader-variable.ttf", "kern,ccmp,mark,mkmk,locl,calt,liga,tnum"),
    ("jetbrains-mono-regular.ttf", "kern,ccmp,mark,mkmk,calt"),
    ("jetbrains-mono-medium.ttf", "kern,ccmp,mark,mkmk,calt"),
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def subset_font(font_path: Path, layout_features: str) -> tuple[int, int]:
    before = font_path.stat().st_size
    with tempfile.NamedTemporaryFile(dir=font_path.parent, suffix=".ttf", delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        cmd = [
            sys.executable,
            "-m",
            "fontTools.subset",
            str(font_path),
            f"--output-file={tmp_path}",
            f"--unicodes={COMMON_UNICODES}",
            f"--layout-features={layout_features}",
            "--name-IDs=0,1,2,3,4,5,6,16,17",
            "--name-legacy",
            "--no-glyph-names",
            "--desubroutinize",
        ]
        subprocess.run(cmd, check=True)
        after = tmp_path.stat().st_size
        os.replace(tmp_path, font_path)
        return before, after
    finally:
        if tmp_path.exists():
            tmp_path.unlink()


def write_sha256sums(fonts_dir: Path) -> None:
    ttf_files = sorted(fonts_dir.glob("*.ttf"), key=lambda p: p.name)
    lines = [f"{sha256_file(p)}  {p.name}\n" for p in ttf_files]
    (fonts_dir / "sha256sums.txt").write_text("".join(lines), encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fonts-dir", type=Path, default=FONTS_DIR)
    args = parser.parse_args(argv)
    fonts_dir: Path = args.fonts_dir

    total_before = 0
    total_after = 0
    for filename, features in FONT_SPECS:
        font_path = fonts_dir / filename
        before, after = subset_font(font_path, features)
        total_before += before
        total_after += after
        saved = before - after
        print(f"{filename}: {before:,} -> {after:,} bytes (saved {saved:,} bytes)")

    write_sha256sums(fonts_dir)
    print(
        f"Total: {total_before:,} -> {total_after:,} bytes "
        f"(saved {total_before - total_after:,} bytes / {(total_before - total_after) / 1024:.1f} KiB)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
