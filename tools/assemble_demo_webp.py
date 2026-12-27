#!/usr/bin/env python3
"""Assemble captured 60 fps PNG frames into animated WebP showcases.

Usage:
    python3 tools/assemble_demo_webp.py --all
    python3 tools/assemble_demo_webp.py  # desktop only (default)
"""

from __future__ import annotations

import argparse
import collections
import dataclasses
import struct
from pathlib import Path
from PIL import Image, ImageChops, ImageStat

BLANK_STDDEV_THRESHOLD = 4.0
LOOP_WRAP_DIFF_MAX = 1.0
MIN_BROWSER_DELAY_MS = 16
MAX_FILE_BYTES = 10 * 1024 * 1024  # 10 MiB GitHub README inline limit


@dataclasses.dataclass(frozen=True)
class DemoPreset:
    name: str
    frames_dir: Path
    output_path: Path
    width: int
    height: int
    lossless: bool
    quality: int
    method: int
    duration_ms: int = 16
    max_bytes: int = MAX_FILE_BYTES


DESKTOP_PRESET = DemoPreset(
    name="desktop",
    frames_dir=Path("apps/bistre_app/build/demo_frames"),
    output_path=Path("docs/assets/bistre-demo-60fps.webp"),
    width=1920,
    height=1080,
    lossless=True,
    quality=75,
    method=1,
)

MOBILE_PRESET = DemoPreset(
    name="mobile",
    frames_dir=Path("apps/bistre_app/build/demo_frames_mobile"),
    output_path=Path("docs/assets/bistre-demo-mobile-60fps.webp"),
    width=720,
    height=1560,
    lossless=True,
    quality=75,
    method=1,
)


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
    max_bytes: int = MAX_FILE_BYTES,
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
    print(f"Wrote {output_path} ({size_mb:.2f} MiB, {size_bytes:,} bytes)")

    # Verify the written WebP by re-opening and inspecting ANMF chunk durations and pixels.
    anmf_durations = _read_anmf_durations(output_path.read_bytes())

    blank_indices: list[tuple[int, float]] = []
    with Image.open(output_path) as check:
        n_frames = getattr(check, "n_frames", 1)
        loop_val = check.info.get("loop")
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
            f"size_mib={size_mb:.2f}, loop={loop_val}"
        )
        print(
            f"Audit guards: blank_frames={len(blank_indices)}, "
            f"loop_wrap_diff_mean={loop_wrap_diff_mean:.4f}, "
            f"min_delay_ms={min_d}, max_delay_ms={max_d}, "
            f"max_bytes={max_bytes:,}"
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

        if max_bytes > 0 and size_bytes > max_bytes:
            raise SystemExit(
                f"FAIL-CLOSED: {output_path} is {size_bytes:,} bytes "
                f"({size_mb:.2f} MiB) > max {max_bytes:,} bytes"
            )
        if loop_val != 0:
            raise SystemExit(
                f"FAIL-CLOSED: expected loop=0 for infinite replay, got loop={loop_val}"
            )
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


def _run_preset(preset: DemoPreset, keyframes_root: Path | None) -> None:
    print(f"\n=== Assembling {preset.name} demo WebP ===")
    kf_dir = (keyframes_root / preset.name) if keyframes_root is not None else None
    assemble_webp(
        frames_dir=preset.frames_dir,
        output_path=preset.output_path,
        width=preset.width,
        height=preset.height,
        lossless=preset.lossless,
        quality=preset.quality,
        method=preset.method,
        duration_ms=preset.duration_ms,
        keyframes_dir=kf_dir,
        max_bytes=preset.max_bytes,
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="Assemble 60 fps Bistre demo WebPs.")
    parser.add_argument(
        "--all",
        action="store_true",
        help="Assemble and verify both desktop and mobile 60 fps demo WebPs.",
    )
    parser.add_argument(
        "--frames-dir",
        type=Path,
        default=DESKTOP_PRESET.frames_dir,
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DESKTOP_PRESET.output_path,
    )
    parser.add_argument("--width", type=int, default=DESKTOP_PRESET.width)
    parser.add_argument("--height", type=int, default=DESKTOP_PRESET.height)
    parser.add_argument(
        "--lossless",
        action=argparse.BooleanOptionalAction,
        default=DESKTOP_PRESET.lossless,
        help="Encode lossless WebP (default: enabled for zero text/hairline artifacts).",
    )
    parser.add_argument("--quality", type=int, default=DESKTOP_PRESET.quality)
    parser.add_argument("--method", type=int, default=DESKTOP_PRESET.method)
    parser.add_argument("--duration-ms", type=int, default=DESKTOP_PRESET.duration_ms)
    parser.add_argument("--max-bytes", type=int, default=MAX_FILE_BYTES)
    parser.add_argument("--keyframes-dir", type=Path, default=None)
    args = parser.parse_args()

    if args.all:
        _run_preset(DESKTOP_PRESET, args.keyframes_dir)
        _run_preset(MOBILE_PRESET, args.keyframes_dir)
        return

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
        max_bytes=args.max_bytes,
    )


if __name__ == "__main__":
    main()
