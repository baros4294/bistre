#!/usr/bin/env python3
"""Assemble captured 60 fps PNG frames into an animated WebP showcase.

Usage:
    python3 tools/assemble_demo_webp.py
"""

from __future__ import annotations

import argparse
import collections
import struct
from pathlib import Path
from PIL import Image, ImageChops, ImageStat

BLANK_STDDEV_THRESHOLD = 4.0
LOOP_WRAP_DIFF_MAX = 1.0
MIN_BROWSER_DELAY_MS = 16
DEFAULT_MAX_SIZE_MB = 10.0


def _tick_duration_ms(frame_index: int, base_duration_ms: int) -> int:
    """Return exact 60.000 fps alternating 16/17/17 ms ticks when base_duration_ms == 16."""
    if base_duration_ms == 16:
        return 16 if (frame_index % 3) == 0 else 17
    return base_duration_ms


def _read_anmf_durations(raw_webp: bytes) -> list[int]:
    pos = 12
    durations: list[int] = []
    while pos + 8 <= len(raw_webp):
        tag = raw_webp[pos : pos + 4]
        chunk_size = struct.unpack("<I", raw_webp[pos + 4 : pos + 8])[0]
        if tag == b"ANMF" and pos + 8 + 15 <= len(raw_webp):
            d = (
                raw_webp[pos + 8 + 12]
                | (raw_webp[pos + 8 + 13] << 8)
                | (raw_webp[pos + 8 + 14] << 16)
            )
            durations.append(d)
        pos += 8 + chunk_size + (chunk_size & 1)
    return durations


def assemble_webp(
    frames_dir: Path,
    output_path: Path,
    width: int,
    height: int,
    lossless: bool,
    quality: int,
    method: int,
    duration_ms: int,
    keyframes_dir: Path | None,
    max_size_mb: float = DEFAULT_MAX_SIZE_MB,
) -> None:
    if duration_ms < MIN_BROWSER_DELAY_MS:
        raise SystemExit(
            f"Refusing duration_ms={duration_ms} < {MIN_BROWSER_DELAY_MS} "
            "(browsers clamp < 11 ms to 100 ms)"
        )

    frame_paths = sorted(frames_dir.glob("frame_*.png"))
    if not frame_paths:
        raise SystemExit(f"No frame_*.png files found in {frames_dir}")

    print(f"Loading {len(frame_paths)} source frames from {frames_dir}...")
    images: list[Image.Image] = []
    durations: list[int] = []
    source_counts: list[int] = []

    last_bytes: bytes | None = None
    for idx, path in enumerate(frame_paths):
        raw = path.read_bytes()
        tick_ms = _tick_duration_ms(idx, duration_ms)
        if raw == last_bytes and images:
            durations[-1] += tick_ms
            source_counts[-1] += 1
            continue
        with Image.open(path) as im:
            rgb = im.convert("RGB")
            if rgb.size != (width, height):
                rgb = rgb.resize((width, height), Image.Resampling.LANCZOS)
            last_bytes = raw
            images.append(rgb)
            durations.append(tick_ms)
            source_counts.append(1)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    motion_src_frames = sum(1 for c in source_counts if c == 1)
    hold_src_frames = len(frame_paths) - motion_src_frames
    mode_label = "lossless" if lossless else "lossy"
    print(
        f"Encoding {len(images)} coalesced frames ({motion_src_frames} motion + "
        f"{len(images) - motion_src_frames} holds from {len(frame_paths)} source ticks, "
        f"{hold_src_frames} held ticks) at {width}x{height} "
        f"({mode_label}, quality={quality}, method={method})..."
    )
    images[0].save(
        output_path,
        format="WEBP",
        save_all=True,
        append_images=images[1:],
        duration=durations,
        loop=0,
        lossless=lossless,
        quality=quality,
        method=method,
        minimize_size=True,
    )

    size_bytes = output_path.stat().st_size
    size_mb = size_bytes / (1024 * 1024)
    print(f"Wrote {output_path} ({size_mb:.2f} MB, {size_bytes:,} bytes)")

    # Verify the written WebP by re-opening and inspecting ANMF chunk durations and pixels.
    anmf_durations = _read_anmf_durations(output_path.read_bytes())

    blank_indices: list[tuple[int, float]] = []
    with Image.open(output_path) as check:
        n_frames = getattr(check, "n_frames", 1)
        first_rgb: Image.Image | None = None
        last_rgb: Image.Image | None = None
        for i in range(n_frames):
            check.seek(i)
            rgb = check.convert("RGB")
            if i == 0:
                first_rgb = rgb.copy()
            if i == n_frames - 1:
                last_rgb = rgb.copy()
            max_std = max(ImageStat.Stat(rgb).stddev)
            if max_std < BLANK_STDDEV_THRESHOLD:
                blank_indices.append((i, max_std))

        assert first_rgb is not None and last_rgb is not None
        diff = ImageChops.difference(first_rgb, last_rgb)
        loop_wrap_diff_mean = sum(ImageStat.Stat(diff).mean) / 3.0

        min_d = min(anmf_durations) if anmf_durations else 0
        max_d = max(anmf_durations) if anmf_durations else 0
        total_ms = sum(anmf_durations)
        # Motion frames are ANMF frames with delay <= 20 ms (16-17 ms at 60.0 fps).
        motion_delays = [d for d in anmf_durations if d <= 20]
        motion_hist = dict(sorted(collections.Counter(motion_delays).items()))
        hold_delays = [d for d in anmf_durations if d > 20]
        effective_motion_fps = (
            1000.0 * len(motion_delays) / sum(motion_delays)
            if motion_delays
            else 0.0
        )

        print(
            f"Verified WebP: size={check.size}, anmf_frames={n_frames}, "
            f"total_ms={total_ms} ({total_ms / 1000.0:.2f}s), "
            f"size_mb={size_mb:.2f}, loop={check.info.get('loop')}"
        )
        print(
            f"Audit guards: blank_frames={len(blank_indices)}, "
            f"loop_wrap_diff_mean={loop_wrap_diff_mean:.4f}, "
            f"min_delay_ms={min_d}, max_delay_ms={max_d}"
        )
        print(
            f"Motion pacing: motion_frames={len(motion_delays)} "
            f"(effective_fps={effective_motion_fps:.2f}, hist_ms={motion_hist}), "
            f"hold_or_keystroke_frames={len(hold_delays)}"
        )

        if keyframes_dir is not None:
            keyframes_dir.mkdir(parents=True, exist_ok=True)
            for old in keyframes_dir.glob("keyframe_*.png"):
                old.unlink()
            indices = [
                int(n_frames * frac)
                for frac in (
                    0.0,
                    0.06,
                    0.14,
                    0.22,
                    0.30,
                    0.38,
                    0.46,
                    0.55,
                    0.64,
                    0.73,
                    0.82,
                    0.90,
                    0.96,
                    0.999,
                )
            ]
            seen: set[int] = set()
            for idx in indices:
                clamped = max(0, min(n_frames - 1, idx))
                if clamped in seen:
                    continue
                seen.add(clamped)
                check.seek(clamped)
                out_kf = keyframes_dir / f"keyframe_{clamped:04d}.png"
                check.convert("RGB").save(out_kf)
            print(f"Extracted {len(seen)} keyframes to {keyframes_dir}")

        if blank_indices:
            raise SystemExit(
                f"FAIL-CLOSED: detected {len(blank_indices)} blank frame(s): {blank_indices[:5]}"
            )
        if min_d < MIN_BROWSER_DELAY_MS:
            raise SystemExit(
                f"FAIL-CLOSED: min ANMF delay {min_d} ms < {MIN_BROWSER_DELAY_MS} ms"
            )
        if loop_wrap_diff_mean >= LOOP_WRAP_DIFF_MAX:
            raise SystemExit(
                f"FAIL-CLOSED: loop_wrap_diff_mean={loop_wrap_diff_mean:.4f} >= {LOOP_WRAP_DIFF_MAX}"
            )
        if max_size_mb > 0 and size_mb > max_size_mb:
            raise SystemExit(
                f"FAIL-CLOSED: size_mb={size_mb:.2f} MiB > max_size_mb={max_size_mb:.2f} MiB"
            )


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
    parser.add_argument("--width", type=int, default=1920)
    parser.add_argument("--height", type=int, default=1080)
    parser.add_argument(
        "--lossless",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Encode lossless WebP (default: enabled for zero text/hairline artifacts).",
    )
    parser.add_argument("--quality", type=int, default=100)
    parser.add_argument("--method", type=int, default=4)
    parser.add_argument("--duration-ms", type=int, default=16)
    parser.add_argument("--keyframes-dir", type=Path, default=None)
    parser.add_argument("--max-size-mb", type=float, default=DEFAULT_MAX_SIZE_MB)
    args = parser.parse_args()

    assemble_webp(
        frames_dir=args.frames_dir,
        output_path=args.output,
        width=args.width,
        height=args.height,
        lossless=args.lossless,
        quality=args.quality,
        method=args.method,
        duration_ms=args.duration_ms,
        keyframes_dir=args.keyframes_dir,
        max_size_mb=args.max_size_mb,
    )


if __name__ == "__main__":
    main()
