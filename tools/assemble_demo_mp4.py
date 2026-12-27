#!/usr/bin/env python3
"""Assemble captured 60 fps PNG frames into H.264 MP4 showcases.

Usage:
    python3 tools/assemble_demo_mp4.py --all
    python3 tools/assemble_demo_mp4.py  # desktop only (default)
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import shutil
import struct
import subprocess
from pathlib import Path
from PIL import Image, ImageChops, ImageStat

BLANK_STDDEV_THRESHOLD = 4.0
LOOP_WRAP_DIFF_MAX = 1.0
TARGET_FPS = 60
DEFAULT_CRF = 16
DEFAULT_PRESET = "slow"
MAX_FILE_BYTES = 10 * 1024 * 1024  # 10 MiB per demo asset


@dataclasses.dataclass(frozen=True)
class DemoPreset:
    name: str
    frames_dir: Path
    output_path: Path
    width: int
    height: int
    fps: int = TARGET_FPS
    crf: int = DEFAULT_CRF
    preset: str = DEFAULT_PRESET
    max_bytes: int = MAX_FILE_BYTES


DESKTOP_PRESET = DemoPreset(
    name="desktop",
    frames_dir=Path("apps/bistre_app/build/demo_frames"),
    output_path=Path("docs/assets/bistre-demo-60fps.mp4"),
    width=1920,
    height=1080,
)

MOBILE_PRESET = DemoPreset(
    name="mobile",
    frames_dir=Path("apps/bistre_app/build/demo_frames_mobile"),
    output_path=Path("docs/assets/bistre-demo-mobile-60fps.mp4"),
    width=720,
    height=1560,
)


def _require_tool(name: str) -> str:
    path = shutil.which(name)
    if not path:
        raise SystemExit(
            f"FAIL-CLOSED: required tool '{name}' not found on PATH. "
            "Install ffmpeg (which provides both ffmpeg and ffprobe)."
        )
    return path


def _read_mp4_top_level_boxes(mp4_path: Path) -> list[tuple[str, int]]:
    """Return top-level ISO BMFF box (fourcc, offset) pairs in file order."""
    boxes: list[tuple[str, int]] = []
    file_size = mp4_path.stat().st_size
    with mp4_path.open("rb") as fh:
        offset = 0
        while offset + 8 <= file_size:
            fh.seek(offset)
            header = fh.read(8)
            if len(header) < 8:
                break
            size, box_type_raw = struct.unpack(">I4s", header)
            box_type = box_type_raw.decode("latin1")
            if size == 1:
                ext = fh.read(8)
                if len(ext) < 8:
                    break
                size = struct.unpack(">Q", ext)[0]
            elif size == 0:
                size = file_size - offset
            if size < 8:
                raise SystemExit(
                    f"FAIL-CLOSED: invalid MP4 box size {size} at offset {offset}"
                )
            boxes.append((box_type, offset))
            offset += size
    return boxes


def _ffprobe_video_stream(ffprobe: str, mp4_path: Path) -> dict[str, object]:
    cmd = [
        ffprobe,
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-show_entries",
        (
            "stream=codec_name,profile,level,pix_fmt,width,height,"
            "r_frame_rate,avg_frame_rate,nb_frames,duration,"
            "color_space,color_primaries,color_transfer"
        ),
        "-of",
        "json",
        str(mp4_path),
    ]
    res = subprocess.run(cmd, check=True, capture_output=True, text=True)
    payload = json.loads(res.stdout)
    streams = payload.get("streams") or []
    if not streams:
        raise SystemExit(f"FAIL-CLOSED: ffprobe found no video stream in {mp4_path}")
    return streams[0]


def _scan_blank_frames(
    ffmpeg: str, mp4_path: Path, expected_frames: int
) -> tuple[int, list[tuple[int, float]]]:
    """Decode every frame at a fast thumbnail size to detect any blank/flash frames."""
    probe_w = 160
    probe_h = 90
    cmd = [
        ffmpeg,
        "-v",
        "error",
        "-i",
        str(mp4_path),
        "-vf",
        f"scale={probe_w}:{probe_h}:flags=area",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None and proc.stderr is not None
    frame_bytes = probe_w * probe_h * 3
    blank_indices: list[tuple[int, float]] = []
    idx = 0
    while True:
        chunk = proc.stdout.read(frame_bytes)
        if not chunk:
            break
        if len(chunk) < frame_bytes:
            raise SystemExit(
                f"FAIL-CLOSED: truncated decoded frame {idx} ({len(chunk)} < {frame_bytes})"
            )
        img = Image.frombytes("RGB", (probe_w, probe_h), chunk)
        max_std = max(ImageStat.Stat(img).stddev)
        if max_std < BLANK_STDDEV_THRESHOLD:
            blank_indices.append((idx, max_std))
        idx += 1
    stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
    ret = proc.wait()
    if ret != 0:
        raise SystemExit(f"FAIL-CLOSED: ffmpeg frame decode failed ({ret}): {stderr_text}")
    if idx != expected_frames:
        raise SystemExit(
            f"FAIL-CLOSED: decoded {idx} frames from {mp4_path}, expected {expected_frames}"
        )
    return idx, blank_indices


def _extract_exact_frame(
    ffmpeg: str, mp4_path: Path, frame_index: int, out_path: Path
) -> Image.Image:
    cmd = [
        ffmpeg,
        "-v",
        "error",
        "-y",
        "-i",
        str(mp4_path),
        "-vf",
        f"select=eq(n\\,{frame_index})",
        "-vsync",
        "0",
        "-frames:v",
        "1",
        str(out_path),
    ]
    subprocess.run(cmd, check=True)
    if not out_path.is_file():
        raise SystemExit(
            f"FAIL-CLOSED: failed to extract frame {frame_index} from {mp4_path}"
        )
    with Image.open(out_path) as im:
        return im.convert("RGB").copy()


def assemble_mp4(
    frames_dir: Path,
    output_path: Path,
    width: int,
    height: int,
    fps: int = TARGET_FPS,
    crf: int = DEFAULT_CRF,
    preset: str = DEFAULT_PRESET,
    keyframes_dir: Path | None = None,
    max_bytes: int = MAX_FILE_BYTES,
) -> None:
    if width <= 0 or height <= 0 or (width % 2) != 0 or (height % 2) != 0:
        raise SystemExit(
            f"FAIL-CLOSED: yuv420p requires positive even dimensions, got {width}x{height}"
        )
    if fps != TARGET_FPS:
        raise SystemExit(f"FAIL-CLOSED: expected fps={TARGET_FPS}, got fps={fps}")

    ffmpeg = _require_tool("ffmpeg")
    ffprobe = _require_tool("ffprobe")

    frame_paths = sorted(frames_dir.glob("frame_*.png"))
    if not frame_paths:
        raise SystemExit(f"No frame_*.png files found in {frames_dir}")

    # Verify contiguous 0-indexed frame numbering so ffmpeg %04d consumes every frame.
    for expected_idx, path in enumerate(frame_paths):
        expected_name = f"frame_{expected_idx:04d}.png"
        if path.name != expected_name:
            raise SystemExit(
                f"FAIL-CLOSED: non-contiguous frame sequence in {frames_dir}: "
                f"expected {expected_name}, found {path.name}"
            )

    expected_frames = len(frame_paths)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    print(
        f"Encoding {expected_frames} frames from {frames_dir} -> {output_path} "
        f"({width}x{height} @ {fps} fps, libx264, yuv420p, crf={crf}, preset={preset})..."
    )

    vf = (
        f"scale={width}:{height}:flags=lanczos:out_color_matrix=bt709,"
        "setsar=1,format=yuv420p"
    )
    encode_cmd = [
        ffmpeg,
        "-v",
        "error",
        "-y",
        "-framerate",
        str(fps),
        "-i",
        str(frames_dir / "frame_%04d.png"),
        "-vf",
        vf,
        "-c:v",
        "libx264",
        "-preset",
        preset,
        "-crf",
        str(crf),
        "-profile:v",
        "high",
        "-level",
        "4.2",
        "-pix_fmt",
        "yuv420p",
        "-r",
        str(fps),
        "-fps_mode",
        "cfr",
        "-colorspace",
        "bt709",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-movflags",
        "+faststart",
        "-an",
        str(output_path),
    ]
    subprocess.run(encode_cmd, check=True)

    size_bytes = output_path.stat().st_size
    size_mb = size_bytes / (1024 * 1024)
    print(f"Wrote {output_path} ({size_mb:.2f} MiB, {size_bytes:,} bytes)")

    # 1. Container faststart check: moov must precede mdat.
    boxes = _read_mp4_top_level_boxes(output_path)
    box_names = [b[0] for b in boxes]
    moov_idx = box_names.index("moov") if "moov" in box_names else -1
    mdat_idx = box_names.index("mdat") if "mdat" in box_names else -1
    faststart_ok = moov_idx != -1 and mdat_idx != -1 and moov_idx < mdat_idx

    # 2. Stream metadata verification via ffprobe.
    stream = _ffprobe_video_stream(ffprobe, output_path)
    codec_name = str(stream.get("codec_name", ""))
    pix_fmt = str(stream.get("pix_fmt", ""))
    actual_w = int(stream.get("width", 0))
    actual_h = int(stream.get("height", 0))
    r_frame_rate = str(stream.get("r_frame_rate", ""))
    avg_frame_rate = str(stream.get("avg_frame_rate", ""))
    nb_frames_raw = stream.get("nb_frames")
    nb_frames = int(nb_frames_raw) if nb_frames_raw is not None else expected_frames
    duration_s = float(stream.get("duration", 0.0))

    # 3. Pixel-level verification across all decoded frames + exact first/last loop wrap.
    decoded_count, blank_indices = _scan_blank_frames(ffmpeg, output_path, expected_frames)

    tmp_work_dir = keyframes_dir if keyframes_dir is not None else output_path.parent / ".tmp_verify_frames"
    cleanup_tmp = keyframes_dir is None
    tmp_work_dir.mkdir(parents=True, exist_ok=True)
    if keyframes_dir is not None:
        for old in keyframes_dir.glob("keyframe_*.png"):
            old.unlink()

    try:
        first_kf_path = tmp_work_dir / "keyframe_0000.png"
        last_kf_path = tmp_work_dir / f"keyframe_{expected_frames - 1:04d}.png"
        first_rgb = _extract_exact_frame(ffmpeg, output_path, 0, first_kf_path)
        last_rgb = _extract_exact_frame(
            ffmpeg, output_path, expected_frames - 1, last_kf_path
        )
        diff = ImageChops.difference(first_rgb, last_rgb)
        loop_wrap_diff_mean = sum(ImageStat.Stat(diff).mean) / 3.0

        if keyframes_dir is not None:
            fractions = (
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
            )
            seen: set[int] = {0, expected_frames - 1}
            for frac in fractions:
                clamped = max(0, min(expected_frames - 1, int(expected_frames * frac)))
                if clamped in seen:
                    continue
                seen.add(clamped)
                out_kf = keyframes_dir / f"keyframe_{clamped:04d}.png"
                _extract_exact_frame(ffmpeg, output_path, clamped, out_kf)
            print(f"Extracted {len(seen)} 1:1 keyframes to {keyframes_dir}")
    finally:
        if cleanup_tmp:
            shutil.rmtree(tmp_work_dir, ignore_errors=True)

    print(
        f"Verified MP4: codec={codec_name}, pix_fmt={pix_fmt}, "
        f"size={actual_w}x{actual_h}, frames={nb_frames} (decoded={decoded_count}), "
        f"duration={duration_s:.2f}s, r_frame_rate={r_frame_rate}, "
        f"avg_frame_rate={avg_frame_rate}, faststart={faststart_ok} (boxes={box_names})"
    )
    print(
        f"Audit guards: blank_frames={len(blank_indices)}, "
        f"loop_wrap_diff_mean={loop_wrap_diff_mean:.4f}, "
        f"size_mib={size_mb:.2f} (max_bytes={max_bytes:,})"
    )

    if codec_name != "h264":
        raise SystemExit(f"FAIL-CLOSED: expected codec_name=h264, got {codec_name!r}")
    if pix_fmt != "yuv420p":
        raise SystemExit(f"FAIL-CLOSED: expected pix_fmt=yuv420p, got {pix_fmt!r}")
    if not faststart_ok:
        raise SystemExit(
            f"FAIL-CLOSED: MP4 is not faststart (moov must precede mdat; boxes={box_names})"
        )
    expected_rate = f"{fps}/1"
    if r_frame_rate != expected_rate or avg_frame_rate != expected_rate:
        raise SystemExit(
            f"FAIL-CLOSED: expected constant {expected_rate} fps, "
            f"got r_frame_rate={r_frame_rate!r}, avg_frame_rate={avg_frame_rate!r}"
        )
    if (actual_w, actual_h) != (width, height):
        raise SystemExit(
            f"FAIL-CLOSED: expected {width}x{height}, got {actual_w}x{actual_h}"
        )
    if nb_frames != expected_frames:
        raise SystemExit(
            f"FAIL-CLOSED: ffprobe nb_frames={nb_frames} != expected {expected_frames}"
        )
    if max_bytes > 0 and size_bytes > max_bytes:
        raise SystemExit(
            f"FAIL-CLOSED: {output_path} is {size_bytes:,} bytes "
            f"({size_mb:.2f} MiB) > max {max_bytes:,} bytes"
        )
    if blank_indices:
        raise SystemExit(
            f"FAIL-CLOSED: detected {len(blank_indices)} blank frame(s): {blank_indices[:5]}"
        )
    if loop_wrap_diff_mean >= LOOP_WRAP_DIFF_MAX:
        raise SystemExit(
            f"FAIL-CLOSED: loop_wrap_diff_mean={loop_wrap_diff_mean:.4f} >= {LOOP_WRAP_DIFF_MAX}"
        )


def _run_preset(
    preset: DemoPreset,
    keyframes_root: Path | None,
    crf_override: int | None,
    preset_override: str | None,
) -> None:
    print(f"\n=== Assembling {preset.name} demo MP4 ===")
    kf_dir = (keyframes_root / preset.name) if keyframes_root is not None else None
    assemble_mp4(
        frames_dir=preset.frames_dir,
        output_path=preset.output_path,
        width=preset.width,
        height=preset.height,
        fps=preset.fps,
        crf=crf_override if crf_override is not None else preset.crf,
        preset=preset_override if preset_override is not None else preset.preset,
        keyframes_dir=kf_dir,
        max_bytes=preset.max_bytes,
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="Assemble 60 fps Bistre demo MP4s.")
    parser.add_argument(
        "--all",
        action="store_true",
        help="Assemble and verify both desktop and mobile 60 fps demo MP4s.",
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
    parser.add_argument("--fps", type=int, default=TARGET_FPS)
    parser.add_argument("--crf", type=int, default=None)
    parser.add_argument("--preset", type=str, default=None)
    parser.add_argument("--max-bytes", type=int, default=MAX_FILE_BYTES)
    parser.add_argument("--keyframes-dir", type=Path, default=None)
    args = parser.parse_args()

    if args.all:
        _run_preset(DESKTOP_PRESET, args.keyframes_dir, args.crf, args.preset)
        _run_preset(MOBILE_PRESET, args.keyframes_dir, args.crf, args.preset)
        return

    assemble_mp4(
        frames_dir=args.frames_dir,
        output_path=args.output,
        width=args.width,
        height=args.height,
        fps=args.fps,
        crf=args.crf if args.crf is not None else DEFAULT_CRF,
        preset=args.preset if args.preset is not None else DEFAULT_PRESET,
        keyframes_dir=args.keyframes_dir,
        max_bytes=args.max_bytes,
    )


if __name__ == "__main__":
    main()
