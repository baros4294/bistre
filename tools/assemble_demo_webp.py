#!/usr/bin/env python3
"""Assemble captured 60 fps PNG frames into an animated WebP showcase.

Usage:
    python3 tools/assemble_demo_webp.py
"""

from __future__ import annotations

import argparse
from pathlib import Path
from PIL import Image, ImageStat


def assemble_webp(
    frames_dir: Path,
    output_path: Path,
    width: int,
    height: int,
    quality: int,
    method: int,
    duration_ms: int,
    keyframes_dir: Path | None,
) -> None:
    frame_paths = sorted(frames_dir.glob("frame_*.png"))
    if not frame_paths:
        raise SystemExit(f"No frame_*.png files found in {frames_dir}")

    print(f"Loading {len(frame_paths)} frames from {frames_dir}...")
    images: list[Image.Image] = []
    # Cache resized image when consecutive files have identical bytes (static holds).
    last_bytes: bytes | None = None
    last_img: Image.Image | None = None

    for path in frame_paths:
        raw = path.read_bytes()
        if raw == last_bytes and last_img is not None:
            images.append(last_img)
            continue
        with Image.open(path) as im:
            rgb = im.convert("RGB")
            if rgb.size != (width, height):
                rgb = rgb.resize((width, height), Image.Resampling.LANCZOS)
            last_bytes = raw
            last_img = rgb
            images.append(rgb)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    print(
        f"Encoding {len(images)} frames at {width}x{height} "
        f"(duration={duration_ms}ms, quality={quality}, method={method})..."
    )
    images[0].save(
        output_path,
        format="WEBP",
        save_all=True,
        append_images=images[1:],
        duration=duration_ms,
        loop=0,
        lossless=False,
        quality=quality,
        method=method,
        minimize_size=True,
    )

    size_bytes = output_path.stat().st_size
    size_mb = size_bytes / (1024 * 1024)
    print(f"Wrote {output_path} ({size_mb:.2f} MB, {size_bytes:,} bytes)")

    # Verify the written WebP by re-opening and inspecting ANMF chunk durations.
    import struct

    raw_webp = output_path.read_bytes()
    pos = 12
    anmf_durations: list[int] = []
    while pos + 8 <= len(raw_webp):
        tag = raw_webp[pos : pos + 4]
        chunk_size = struct.unpack("<I", raw_webp[pos + 4 : pos + 8])[0]
        if tag == b"ANMF" and pos + 8 + 15 <= len(raw_webp):
            d = (
                raw_webp[pos + 8 + 12]
                | (raw_webp[pos + 8 + 13] << 8)
                | (raw_webp[pos + 8 + 14] << 16)
            )
            anmf_durations.append(d)
        pos += 8 + chunk_size + (chunk_size & 1)

    with Image.open(output_path) as check:
        n_frames = getattr(check, "n_frames", 1)
        min_d = min(anmf_durations) if anmf_durations else 0
        max_d = max(anmf_durations) if anmf_durations else 0
        total_ms = sum(anmf_durations)
        blank_frames: list[int] = []
        for idx in range(n_frames):
            check.seek(idx)
            stddev = ImageStat.Stat(check.convert("RGB")).stddev
            if max(stddev) < 2.0:
                blank_frames.append(idx)
        print(
            f"Verified WebP: size={check.size}, anmf_frames={n_frames}, "
            f"total_ms={total_ms}, min_delay_ms={min_d}, max_delay_ms={max_d}, "
            f"loop={check.info.get('loop')}, blank_frames={len(blank_frames)}"
        )
        if blank_frames:
            raise SystemExit(
                f"ERROR: Found {len(blank_frames)} blank/solid frame(s) in "
                f"{output_path}: {blank_frames[:10]}"
            )

        if keyframes_dir is not None:
            keyframes_dir.mkdir(parents=True, exist_ok=True)
            for old in keyframes_dir.glob("keyframe_*.png"):
                old.unlink()
            indices = [
                int(n_frames * frac)
                for frac in (
                    0.01,
                    0.09,
                    0.18,
                    0.27,
                    0.36,
                    0.45,
                    0.55,
                    0.64,
                    0.73,
                    0.82,
                    0.90,
                    0.96,
                )
            ]
            for idx in indices:
                clamped = max(0, min(n_frames - 1, idx))
                check.seek(clamped)
                out_kf = keyframes_dir / f"keyframe_{clamped:04d}.png"
                check.convert("RGB").save(out_kf)
            print(f"Extracted {len(indices)} keyframes to {keyframes_dir}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Assemble 60 fps Bistre demo WebP.")
    parser.add_argument(
        "--frames-dir",
        type=Path,
        default=Path("apps/bistre_app/build/demo_frames"),
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("docs/assets/bistre-demo-60fps.webp"),
    )
    parser.add_argument("--width", type=int, default=1080)
    parser.add_argument("--height", type=int, default=675)
    parser.add_argument("--quality", type=int, default=82)
    parser.add_argument("--method", type=int, default=4)
    parser.add_argument("--duration-ms", type=int, default=16)
    parser.add_argument("--keyframes-dir", type=Path, default=None)
    args = parser.parse_args()

    assemble_webp(
        frames_dir=args.frames_dir,
        output_path=args.output,
        width=args.width,
        height=args.height,
        quality=args.quality,
        method=args.method,
        duration_ms=args.duration_ms,
        keyframes_dir=args.keyframes_dir,
    )


if __name__ == "__main__":
    main()
