#!/usr/bin/env python3
"""Assemble captured 60 fps PNG frames into an animated WebP showcase.

Usage:
    python3 tools/assemble_demo_webp.py
"""

from __future__ import annotations

import argparse
import json
import struct
from pathlib import Path
from PIL import Image, ImageChops, ImageStat


def _frame_timestamp_ms(frame_index: int, fps: float) -> int:
    """Exact rounded timestamp in ms for a frame index at `fps` (60.0 -> 17/17/16 ms)."""
    return round(frame_index * 1000.0 / fps)


def _parse_anmf_durations(raw_webp: bytes) -> list[int]:
    """Extract per-frame ANMF chunk durations (in ms) from an animated WebP."""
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


def _print_beat_summary(
    manifest_path: Path,
    anmf_durations: list[int],
    fps: float,
) -> None:
    if not manifest_path.exists():
        return
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    beats = manifest.get("beats", [])
    if not beats:
        return

    # Map each ANMF frame to its [start_ms, end_ms) interval.
    anmf_spans: list[tuple[int, int, int]] = []
    t = 0
    for d in anmf_durations:
        anmf_spans.append((t, t + d, d))
        t += d

    print("\nPer-beat timing & ANMF motion FPS summary:")
    print(
        f"  {'Beat':<40} {'Duration':>8} {'ANMF':>5} "
        f"{'MotionFrames':>12} {'MotionDelay(ms)':>16} {'MotionFPS':>10}"
    )
    print("  " + "-" * 97)
    for beat in beats:
        name = beat["name"]
        b_start_ms = _frame_timestamp_ms(beat["start_frame"], fps)
        b_end_ms = _frame_timestamp_ms(beat["end_frame"], fps)
        b_dur_ms = b_end_ms - b_start_ms

        beat_anmf = [
            (s, e, d)
            for (s, e, d) in anmf_spans
            if e > b_start_ms and s < b_end_ms
        ]

        # Collect ANMF delays that fall strictly inside declared motion segments.
        motion_delays: list[int] = []
        for seg in beat.get("segments", []):
            if seg.get("kind") != "motion":
                continue
            s_ms = _frame_timestamp_ms(seg["start_frame"], fps)
            e_ms = _frame_timestamp_ms(seg["end_frame"], fps)
            for fs, fe, d in anmf_spans:
                # Frame center lies inside the motion segment.
                mid = (fs + fe) * 0.5
                if s_ms <= mid < e_ms:
                    motion_delays.append(d)

        if motion_delays:
            m_min = min(motion_delays)
            m_max = max(motion_delays)
            m_avg = sum(motion_delays) / len(motion_delays)
            m_fps = 1000.0 / m_avg if m_avg > 0 else 0.0
            delay_str = f"{m_min}-{m_max} (avg {m_avg:.1f})"
            fps_str = f"{m_fps:.1f} fps"
        else:
            delay_str = "-"
            fps_str = "-"

        print(
            f"  {name:<40} {b_dur_ms / 1000.0:>7.2f}s {len(beat_anmf):>5d} "
            f"{len(motion_delays):>12d} {delay_str:>16} {fps_str:>10}"
        )


def assemble_webp(
    frames_dir: Path,
    output_path: Path,
    width: int,
    height: int,
    quality: int,
    method: int,
    fps: float,
    keyframes_dir: Path | None,
) -> None:
    frame_paths = sorted(frames_dir.glob("frame_*.png"))
    if not frame_paths:
        raise SystemExit(f"No frame_*.png files found in {frames_dir}")

    print(f"Loading {len(frame_paths)} source frames from {frames_dir} at {fps:.1f} fps...")
    images: list[Image.Image] = []
    durations_ms: list[int] = []

    # Run-length encode ONLY exact byte-identical consecutive source PNGs (static holds),
    # preserving every single distinct motion frame with exact 16/17 ms (60.0 fps) timing.
    last_bytes: bytes | None = None
    run_start_idx = 0

    for idx, path in enumerate(frame_paths):
        raw = path.read_bytes()
        if raw == last_bytes and images:
            continue
        if last_bytes is not None:
            dur = _frame_timestamp_ms(idx, fps) - _frame_timestamp_ms(run_start_idx, fps)
            durations_ms.append(max(16, dur))
        with Image.open(path) as im:
            rgb = im.convert("RGB")
            if rgb.size != (width, height):
                rgb = rgb.resize((width, height), Image.Resampling.LANCZOS)
            images.append(rgb)
        last_bytes = raw
        run_start_idx = idx

    final_dur = _frame_timestamp_ms(len(frame_paths), fps) - _frame_timestamp_ms(
        run_start_idx, fps
    )
    durations_ms.append(max(16, final_dur))

    output_path.parent.mkdir(parents=True, exist_ok=True)
    print(
        f"Encoding {len(images)} unique frames ({len(frame_paths)} source ticks) "
        f"at {width}x{height} (fps={fps:.1f}, quality={quality}, method={method})..."
    )
    images[0].save(
        output_path,
        format="WEBP",
        save_all=True,
        append_images=images[1:],
        duration=durations_ms,
        loop=0,
        lossless=False,
        quality=quality,
        method=method,
        minimize_size=True,
    )

    size_bytes = output_path.stat().st_size
    size_mb = size_bytes / (1024 * 1024)
    print(f"Wrote {output_path} ({size_mb:.2f} MB, {size_bytes:,} bytes)")

    raw_webp = output_path.read_bytes()
    anmf_durations = _parse_anmf_durations(raw_webp)

    with Image.open(output_path) as check:
        n_frames = getattr(check, "n_frames", 1)
        min_d = min(anmf_durations) if anmf_durations else 0
        max_d = max(anmf_durations) if anmf_durations else 0
        total_ms = sum(anmf_durations)
        blank_frames: list[int] = []
        first_rgb: Image.Image | None = None
        last_rgb: Image.Image | None = None
        for idx in range(n_frames):
            check.seek(idx)
            rgb = check.convert("RGB")
            if idx == 0:
                first_rgb = rgb.copy()
            if idx == n_frames - 1:
                last_rgb = rgb.copy()
            stddev = ImageStat.Stat(rgb).stddev
            if max(stddev) < 2.0:
                blank_frames.append(idx)

        loop_wrap_diff = 0.0
        if first_rgb is not None and last_rgb is not None:
            diff = ImageChops.difference(first_rgb, last_rgb)
            loop_wrap_diff = sum(ImageStat.Stat(diff).mean) / 3.0

        print(
            f"Verified WebP: size={check.size}, anmf_frames={n_frames}, "
            f"total_ms={total_ms} ({total_ms / 1000.0:.2f}s), "
            f"min_delay_ms={min_d}, max_delay_ms={max_d}, "
            f"loop={check.info.get('loop')}, blank_frames={len(blank_frames)}, "
            f"loop_wrap_diff_mean={loop_wrap_diff:.3f}"
        )
        if min_d < 16:
            raise SystemExit(
                f"ERROR: Found ANMF frame delay < 16 ms ({min_d} ms); "
                "browsers clamp < 11 ms to 100 ms."
            )
        if blank_frames:
            raise SystemExit(
                f"ERROR: Found {len(blank_frames)} blank/solid frame(s) in "
                f"{output_path}: {blank_frames[:10]}"
            )

        _print_beat_summary(frames_dir / "demo_beats.json", anmf_durations, fps)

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
    parser.add_argument("--quality", type=int, default=80)
    parser.add_argument("--method", type=int, default=4)
    parser.add_argument("--fps", type=float, default=60.0)
    parser.add_argument("--keyframes-dir", type=Path, default=None)
    args = parser.parse_args()

    assemble_webp(
        frames_dir=args.frames_dir,
        output_path=args.output,
        width=args.width,
        height=args.height,
        quality=args.quality,
        method=args.method,
        fps=args.fps,
        keyframes_dir=args.keyframes_dir,
    )


if __name__ == "__main__":
    main()
