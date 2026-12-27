#!/usr/bin/env python3
"""Encode and audit universally decodable full-range 60 fps H.264 High@L4.2 MP4 walkthroughs from PNG frame sequences.

Usage:
    python3 tools/assemble_demo_mp4.py --all
    python3 tools/assemble_demo_mp4.py --frames-dir <dir> --output <file.mp4> --preset desktop-1080p
    python3 tools/assemble_demo_mp4.py --audit-only <file.mp4> --preset mobile-1080x2340 --keyframes-dir <dir>
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import math
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Sequence

try:
    from PIL import Image, ImageChops, ImageStat
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageChops = None  # type: ignore[assignment]
    ImageStat = None  # type: ignore[assignment]

MAX_FILE_SIZE_BYTES = 10 * 1024 * 1024
DEFAULT_CRF = 1
CRF_LADDER: tuple[int, ...] = (1, 4, 8, 10)
TARGET_PROFILE = "high"
TARGET_LEVEL = "4.2"
MAX_H264_LEVEL = 42
TARGET_PIX_FMT = "yuv420p"
TARGET_MAXRATE = "25M"
TARGET_BUFSIZE = "50M"
TARGET_FRAMERATE = 60
TARGET_FRAMERATE_STR = "60/1"
BLANK_STDDEV_THRESHOLD = 4.0
MAX_KEYFRAME_MEAN_RGB_DIFF = 3.5
LOOP_WRAP_DIFF_MAX = 1.0
FULL_RANGE_BT709_VF = "scale=in_range=full:out_color_matrix=bt709:out_range=full"
DESKTOP_RESOLUTION: tuple[int, int] = (1920, 1080)
MOBILE_MIN_RESOLUTION: tuple[int, int] = (1080, 1920)
ALLOWED_PIX_FMTS: frozenset[str] = frozenset({"yuv420p", "yuvj420p"})


@dataclasses.dataclass(frozen=True)
class DemoPreset:
    name: str
    frames_dir: Path
    output_path: Path
    expected_resolution: tuple[int, int] | None = None
    min_resolution: tuple[int, int] | None = None


DESKTOP_PRESET = DemoPreset(
    name="desktop",
    frames_dir=Path("apps/bistre_app/build/demo_frames"),
    output_path=Path("docs/assets/bistre-demo-60fps.mp4"),
    expected_resolution=DESKTOP_RESOLUTION,
)

MOBILE_PRESET = DemoPreset(
    name="mobile",
    frames_dir=Path("apps/bistre_app/build/demo_frames_mobile"),
    output_path=Path("docs/assets/bistre-demo-mobile-60fps.mp4"),
    min_resolution=MOBILE_MIN_RESOLUTION,
)

RESOLUTION_PRESETS: dict[str, tuple[int, int]] = {
    "desktop-1080p": (1920, 1080),
    "mobile-1080x2340": (1080, 2340),
    "mobile-1080x1920": (1080, 1920),
}

FRAME_PATTERN = re.compile(r"^frame_(\d{4})\.png$")
FPS_MODE_PATTERN = re.compile(r"(?:^|\s)-fps_mode(?:[:\s\[]|$)")

REQUIRED_STREAM_FIELDS: dict[str, Any] = {
    "codec_name": "h264",
    "profile": "High",
    "avg_frame_rate": TARGET_FRAMERATE_STR,
    "r_frame_rate": TARGET_FRAMERATE_STR,
    "color_space": "bt709",
    "color_primaries": "bt709",
    "color_transfer": "bt709",
    "color_range": "pc",
}


class DemoMp4Error(RuntimeError):
    """Raised when encoding, MP4 box parsing, ffprobe audit, or keyframe audit fails."""


def _run_tool(
    cmd: Sequence[str], *, binary_stdout: bool = False
) -> subprocess.CompletedProcess[Any]:
    try:
        return subprocess.run(
            list(cmd), capture_output=True, text=not binary_stdout, check=False
        )
    except FileNotFoundError as exc:
        raise DemoMp4Error(f"Required executable not found: {cmd[0]}") from exc


def detect_fps_mode_support(ffmpeg_bin: str = "ffmpeg") -> bool:
    """Return True if ffmpeg supports -fps_mode cfr, False to fall back to -vsync cfr."""
    proc = _run_tool([ffmpeg_bin, "-hide_banner", "-h", "long"])
    combined = f"{proc.stdout or ''}\n{proc.stderr or ''}"
    return bool(FPS_MODE_PATTERN.search(combined))


def cfr_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "cfr"] if supports_fps_mode else ["-vsync", "cfr"]


def passthrough_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "passthrough"] if supports_fps_mode else ["-vsync", "0"]


def discover_frame_sequence(frames_dir: Path) -> tuple[int, int]:
    """Validate contiguous frame_%04d.png sequence and return (start_number, frame_count)."""
    if not frames_dir.is_dir():
        raise DemoMp4Error(f"Frames directory does not exist: {frames_dir}")

    indices: list[int] = []
    for entry in frames_dir.iterdir():
        if entry.is_file():
            match = FRAME_PATTERN.match(entry.name)
            if match:
                indices.append(int(match.group(1)))

    if not indices:
        raise DemoMp4Error(f"No frame_%04d.png files found in {frames_dir}")

    indices.sort()
    start_num = indices[0]
    expected = list(range(start_num, start_num + len(indices)))
    if indices != expected:
        missing = sorted(set(expected) - set(indices))[:5]
        raise DemoMp4Error(
            f"Non-contiguous frame sequence in {frames_dir}; first missing indices: {missing}"
        )
    return start_num, len(indices)


def build_encode_command(
    frames_dir: Path,
    output_path: Path,
    *,
    crf: int = DEFAULT_CRF,
    supports_fps_mode: bool,
    start_number: int = 0,
    ffmpeg_bin: str = "ffmpeg",
) -> list[str]:
    """Build the universally decodable full-range 60 fps H.264 High@L4.2 faststart command."""
    if crf < 1:
        raise DemoMp4Error(
            f"CRF must be >= 1 for universally decodable H.264 High@L4.2 (got {crf})"
        )
    input_pattern = str(frames_dir / "frame_%04d.png")
    return [
        ffmpeg_bin, "-hide_banner", "-y",
        "-framerate", str(TARGET_FRAMERATE),
        "-start_number", str(start_number),
        "-i", input_pattern,
        "-c:v", "libx264",
        "-profile:v", TARGET_PROFILE,
        "-level:v", TARGET_LEVEL,
        "-pix_fmt", TARGET_PIX_FMT,
        "-vf", FULL_RANGE_BT709_VF,
        "-colorspace", "bt709",
        "-color_primaries", "bt709",
        "-color_trc", "bt709",
        "-color_range", "pc",
        *cfr_flags(supports_fps_mode),
        "-r", str(TARGET_FRAMERATE),
        "-preset", "slow",
        "-crf", str(crf),
        "-maxrate", TARGET_MAXRATE,
        "-bufsize", TARGET_BUFSIZE,
        "-movflags", "+faststart",
        "-an",
        str(output_path),
    ]


def encode_mp4(
    frames_dir: Path,
    output_path: Path,
    *,
    max_bytes: int = MAX_FILE_SIZE_BYTES,
    crf_ladder: Sequence[int] = CRF_LADDER,
    start_crf: int | None = None,
    max_crf: int | None = None,
    ffmpeg_bin: str = "ffmpeg",
) -> tuple[int, int]:
    """Encode frame_%04d.png to full-range H.264 High@L4.2 yuv420p MP4, stepping CRF if needed."""
    if start_crf is not None or max_crf is not None:
        s_crf = start_crf if start_crf is not None else DEFAULT_CRF
        m_crf = max_crf if max_crf is not None else max(s_crf, CRF_LADDER[-1])
        if m_crf < s_crf:
            raise DemoMp4Error(f"max_crf ({m_crf}) must be >= start_crf ({s_crf})")
        crfs: tuple[int, ...] = tuple(range(s_crf, m_crf + 1))
    else:
        crfs = tuple(crf_ladder)
    if not crfs:
        raise DemoMp4Error("crf_ladder must contain at least one positive CRF value")
    start_num, frame_count = discover_frame_sequence(frames_dir)
    supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    mode_flag = "-fps_mode cfr" if supports_fps_mode else "-vsync cfr"

    last_crf = crfs[0]
    last_size = 0
    for crf in crfs:
        cmd = build_encode_command(
            frames_dir,
            output_path,
            crf=crf,
            supports_fps_mode=supports_fps_mode,
            start_number=start_num,
            ffmpeg_bin=ffmpeg_bin,
        )
        print(
            f"Encoding {frame_count} frames from {frames_dir} at CRF {crf} "
            f"(High@L{TARGET_LEVEL}/{TARGET_PIX_FMT}/pc/bt709, {mode_flag})..."
        )
        proc = _run_tool(cmd)
        if proc.returncode != 0:
            stderr_tail = (proc.stderr or "").strip()[-1000:]
            raise DemoMp4Error(
                f"ffmpeg encode failed at CRF {crf} (exit {proc.returncode}): {stderr_tail}"
            )
        if not output_path.is_file():
            raise DemoMp4Error(f"ffmpeg exited 0 but output file is missing: {output_path}")

        size_bytes = output_path.stat().st_size
        size_mib = size_bytes / (1024 * 1024)
        last_crf = crf
        last_size = size_bytes
        if size_bytes <= max_bytes:
            print(
                f"Wrote {output_path} ({size_mib:.2f} MiB, {size_bytes:,} bytes, "
                f"High@L{TARGET_LEVEL} CRF {crf})"
            )
            return crf, size_bytes
        print(
            f"Output at CRF {crf} is {size_mib:.2f} MiB ({size_bytes:,} bytes), "
            f"exceeding cap of {max_bytes / (1024 * 1024):.2f} MiB; stepping CRF up..."
        )

    raise DemoMp4Error(
        f"Output {output_path} is {last_size / (1024 * 1024):.2f} MiB ({last_size:,} bytes) "
        f"at CRF {last_crf} (exhausted CRF ladder {list(crfs)}), exceeding cap of "
        f"{max_bytes:,} bytes ({max_bytes / (1024 * 1024):.2f} MiB)"
    )


def parse_mp4_top_level_atoms(mp4_path: Path) -> list[tuple[str, int, int]]:
    """Parse top-level ISO BMFF boxes and return list of (box_type, offset, size)."""
    if not mp4_path.is_file():
        raise DemoMp4Error(f"MP4 file does not exist: {mp4_path}")

    file_size = mp4_path.stat().st_size
    if file_size < 8:
        raise DemoMp4Error(f"MP4 file too small ({file_size} bytes): {mp4_path}")

    atoms: list[tuple[str, int, int]] = []
    offset = 0
    with mp4_path.open("rb") as handle:
        while offset < file_size:
            if file_size - offset < 8:
                raise DemoMp4Error(
                    f"Truncated MP4 box header at offset {offset} (file size {file_size})"
                )
            handle.seek(offset)
            raw_size, raw_type = struct.unpack(">I4s", handle.read(8))
            box_type = raw_type.decode("latin1")
            if raw_size == 1:
                if file_size - offset < 16:
                    raise DemoMp4Error(
                        f"Truncated 64-bit MP4 box size for '{box_type}' at offset {offset}"
                    )
                box_size = struct.unpack(">Q", handle.read(8))[0]
                header_size = 16
            elif raw_size == 0:
                box_size = file_size - offset
                header_size = 8
            else:
                box_size = raw_size
                header_size = 8

            if box_size < header_size or offset + box_size > file_size:
                raise DemoMp4Error(
                    f"Invalid MP4 box '{box_type}' at offset {offset}: "
                    f"size={box_size}, file_size={file_size}"
                )
            atoms.append((box_type, offset, box_size))
            offset += box_size
    return atoms


def verify_faststart(mp4_path: Path) -> tuple[int, int]:
    """Verify moov atom precedes mdat atom at top level. Returns (moov_offset, mdat_offset)."""
    atoms = parse_mp4_top_level_atoms(mp4_path)
    moov_offset = next((off for box, off, _ in atoms if box == "moov"), None)
    mdat_offset = next((off for box, off, _ in atoms if box == "mdat"), None)
    if moov_offset is None:
        raise DemoMp4Error(f"MP4 faststart check failed: missing top-level 'moov' box in {mp4_path}")
    if mdat_offset is None:
        raise DemoMp4Error(f"MP4 faststart check failed: missing top-level 'mdat' box in {mp4_path}")
    if moov_offset >= mdat_offset:
        raise DemoMp4Error(
            f"MP4 faststart check failed: 'moov' (offset {moov_offset}) "
            f"does not precede 'mdat' (offset {mdat_offset}) in {mp4_path}"
        )
    return moov_offset, mdat_offset


def probe_video_stream(
    mp4_path: Path, ffprobe_bin: str = "ffprobe"
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run ffprobe JSON inspection and return (video_stream, format_dict)."""
    cmd = [
        ffprobe_bin, "-v", "error", "-print_format", "json",
        "-show_format", "-show_streams", str(mp4_path),
    ]
    proc = _run_tool(cmd)
    if proc.returncode != 0:
        stderr_tail = (proc.stderr or "").strip()[-1000:]
        raise DemoMp4Error(f"ffprobe failed (exit {proc.returncode}): {stderr_tail}")

    try:
        payload = json.loads(proc.stdout or "{}")
    except json.JSONDecodeError as exc:
        raise DemoMp4Error(f"ffprobe returned invalid JSON: {exc}") from exc

    streams = payload.get("streams") or []
    video_stream = next((s for s in streams if s.get("codec_type") == "video"), None)
    if video_stream is None:
        raise DemoMp4Error(f"ffprobe found no video stream in {mp4_path}")
    return video_stream, payload.get("format") or {}


def validate_ffprobe_metadata(
    video_stream: dict[str, Any],
    size_bytes: int,
    *,
    max_bytes: int = MAX_FILE_SIZE_BYTES,
    expected_resolution: tuple[int, int] | None = None,
    min_resolution: tuple[int, int] | None = None,
) -> list[str]:
    """Return a list of contract violations for the probed video stream and file size."""
    violations: list[str] = []
    for key, expected in REQUIRED_STREAM_FIELDS.items():
        actual = video_stream.get(key)
        if actual != expected:
            violations.append(f"{key}={actual!r} (expected {expected!r})")

    raw_level = video_stream.get("level")
    if (
        isinstance(raw_level, bool)
        or not isinstance(raw_level, int)
        or raw_level <= 0
        or raw_level > MAX_H264_LEVEL
    ):
        violations.append(
            f"level={raw_level!r} (expected integer <= {MAX_H264_LEVEL} for High@L4.2)"
        )

    actual_pix_fmt = video_stream.get("pix_fmt")
    if actual_pix_fmt not in ALLOWED_PIX_FMTS:
        violations.append(
            f"pix_fmt={actual_pix_fmt!r} (expected 'yuv420p' or 'yuvj420p')"
        )
    if expected_resolution is not None:
        exp_w, exp_h = expected_resolution
        actual_w = video_stream.get("width")
        actual_h = video_stream.get("height")
        if actual_w != exp_w or actual_h != exp_h:
            violations.append(
                f"resolution={actual_w}x{actual_h} (expected {exp_w}x{exp_h})"
            )

    if min_resolution is not None:
        min_w, min_h = min_resolution
        actual_w = video_stream.get("width")
        actual_h = video_stream.get("height")
        if (
            not isinstance(actual_w, int)
            or not isinstance(actual_h, int)
            or actual_w < min_w
            or actual_h < min_h
        ):
            violations.append(
                f"resolution={actual_w}x{actual_h} (expected >= {min_w}x{min_h})"
            )

    if size_bytes <= 0:
        violations.append(f"file size={size_bytes} bytes (must be > 0)")
    elif size_bytes > max_bytes:
        violations.append(
            f"file size={size_bytes:,} bytes ({size_bytes / (1024 * 1024):.2f} MiB) "
            f"exceeds cap of {max_bytes:,} bytes ({max_bytes / (1024 * 1024):.2f} MiB)"
        )
    return violations


def estimate_frame_count(video_stream: dict[str, Any], fmt: dict[str, Any]) -> int:
    """Resolve total frame count from ffprobe nb_frames or duration * 60."""
    raw_nb = video_stream.get("nb_frames")
    if isinstance(raw_nb, int) and raw_nb > 0:
        return raw_nb
    if isinstance(raw_nb, str) and raw_nb.isdigit() and int(raw_nb) > 0:
        return int(raw_nb)

    raw_dur = video_stream.get("duration") or fmt.get("duration")
    if raw_dur is not None:
        try:
            dur = float(raw_dur)
            if dur > 0:
                return max(1, round(dur * TARGET_FRAMERATE))
        except (TypeError, ValueError):
            pass
    raise DemoMp4Error("Unable to determine total frame count from ffprobe metadata")


def keyframe_indices(total_frames: int) -> list[tuple[str, int]]:
    """Return deterministic (label, frame_index) triples for start, mid-transition, and settled."""
    if total_frames <= 0:
        raise DemoMp4Error(f"total_frames must be positive, got {total_frames}")
    return [("start", 0), ("mid", total_frames // 2), ("settled", total_frames - 1)]


def _rgb24_max_stddev(raw_rgb: bytes) -> float:
    pixel_count = len(raw_rgb) // 3
    if pixel_count == 0:
        return 0.0
    max_std = 0.0
    for channel in range(3):
        values = raw_rgb[channel::3]
        mean = sum(values) / pixel_count
        variance = sum((v - mean) ** 2 for v in values) / pixel_count
        max_std = max(max_std, math.sqrt(variance))
    return max_std


def _decode_rgb24(image_path: Path, ffmpeg_bin: str = "ffmpeg") -> bytes:
    proc = _run_tool(
        [
            ffmpeg_bin, "-hide_banner", "-v", "error", "-i", str(image_path),
            "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
        ],
        binary_stdout=True,
    )
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", errors="replace").strip()
        raise DemoMp4Error(f"Failed to decode image {image_path} via ffmpeg: {err}")
    return proc.stdout or b""


def compute_image_max_stddev(image_path: Path, ffmpeg_bin: str = "ffmpeg") -> float:
    """Return max RGB channel stddev using Pillow when available, or ffmpeg raw RGB24 fallback."""
    if Image is not None and ImageStat is not None:
        with Image.open(image_path) as img:
            return float(max(ImageStat.Stat(img.convert("RGB")).stddev))

    return _rgb24_max_stddev(_decode_rgb24(image_path, ffmpeg_bin=ffmpeg_bin))


def compute_image_rgb_diff(
    source_path: Path,
    extracted_path: Path,
    ffmpeg_bin: str = "ffmpeg",
) -> tuple[float, int]:
    """Return (mean_abs_channel_diff, max_abs_channel_diff) between two RGB images."""
    if Image is not None and ImageChops is not None and ImageStat is not None:
        with Image.open(source_path) as src_img, Image.open(extracted_path) as ext_img:
            src_rgb = src_img.convert("RGB")
            ext_rgb = ext_img.convert("RGB")
            if src_rgb.size != ext_rgb.size:
                raise DemoMp4Error(
                    f"Keyframe size mismatch: {extracted_path.name} is {ext_rgb.size} "
                    f"vs source {source_path.name} {src_rgb.size}"
                )
            diff_img = ImageChops.difference(src_rgb, ext_rgb)
            stat = ImageStat.Stat(diff_img)
            mean_diff = float(sum(stat.mean) / len(stat.mean))
            max_diff = int(max(hi for _, hi in stat.extrema))
            return mean_diff, max_diff

    src_raw = _decode_rgb24(source_path, ffmpeg_bin=ffmpeg_bin)
    ext_raw = _decode_rgb24(extracted_path, ffmpeg_bin=ffmpeg_bin)
    if len(src_raw) != len(ext_raw) or not src_raw:
        raise DemoMp4Error(
            f"Keyframe raw RGB size mismatch: {extracted_path.name} ({len(ext_raw)}B) "
            f"vs source {source_path.name} ({len(src_raw)}B)"
        )
    diffs = [abs(a - b) for a, b in zip(src_raw, ext_raw)]
    return sum(diffs) / len(diffs), max(diffs)


def extract_and_audit_keyframes(
    mp4_path: Path,
    keyframes_dir: Path,
    total_frames: int,
    *,
    source_frames_dir: Path | None = None,
    ffmpeg_bin: str = "ffmpeg",
    supports_fps_mode: bool | None = None,
) -> list[tuple[str, Path, float]]:
    """Extract start, mid-transition, and settled PNG keyframes and fail closed on blank/drifted frames."""
    if supports_fps_mode is None:
        supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)

    start_num = 0
    if source_frames_dir is not None and source_frames_dir.is_dir():
        start_num, _ = discover_frame_sequence(source_frames_dir)

    keyframes_dir.mkdir(parents=True, exist_ok=True)
    for old in keyframes_dir.glob("keyframe_*.png"):
        old.unlink()

    results: list[tuple[str, Path, float]] = []
    blank_frames: list[tuple[str, Path, float]] = []
    color_drifts: list[str] = []

    for label, frame_idx in keyframe_indices(total_frames):
        out_path = keyframes_dir / f"keyframe_{label}.png"
        cmd = [
            ffmpeg_bin, "-hide_banner", "-y", "-i", str(mp4_path),
            "-vf", f"select=eq(n\\,{frame_idx})",
            *passthrough_flags(supports_fps_mode),
            "-frames:v", "1", str(out_path),
        ]
        proc = _run_tool(cmd)
        if proc.returncode != 0 or not out_path.is_file():
            stderr_tail = (proc.stderr or "").strip()[-1000:]
            raise DemoMp4Error(
                f"Failed to extract {label} keyframe (index {frame_idx}): {stderr_tail}"
            )
        stddev = compute_image_max_stddev(out_path, ffmpeg_bin=ffmpeg_bin)
        results.append((label, out_path, stddev))
        if stddev < BLANK_STDDEV_THRESHOLD:
            blank_frames.append((label, out_path, stddev))

        if source_frames_dir is not None:
            source_png = source_frames_dir / f"frame_{start_num + frame_idx:04d}.png"
            if source_png.is_file():
                mean_diff, max_diff = compute_image_rgb_diff(
                    source_png, out_path, ffmpeg_bin=ffmpeg_bin
                )
                if mean_diff > MAX_KEYFRAME_MEAN_RGB_DIFF:
                    color_drifts.append(
                        f"{label} ({out_path.name} vs {source_png.name}: "
                        f"mean_rgb_diff={mean_diff:.2f}, max_rgb_diff={max_diff})"
                    )

    if blank_frames:
        details = ", ".join(
            f"{label} ({path.name}, stddev={std:.2f})" for label, path, std in blank_frames
        )
        raise DemoMp4Error(
            f"FAIL-CLOSED: detected blank keyframe(s) below stddev {BLANK_STDDEV_THRESHOLD}: {details}"
        )

    if color_drifts:
        raise DemoMp4Error(
            "FAIL-CLOSED: keyframe color fidelity check failed "
            f"(limit: mean<={MAX_KEYFRAME_MEAN_RGB_DIFF}): "
            + "; ".join(color_drifts)
        )
    print(
        "Extracted keyframes: "
        + ", ".join(f"{label}={path.name} (stddev={std:.2f})" for label, path, std in results)
    )
    return results


def scan_all_blank_frames(
    mp4_path: Path,
    expected_frames: int,
    *,
    ffmpeg_bin: str = "ffmpeg",
) -> tuple[int, list[tuple[int, float]]]:
    """Decode every frame at thumbnail resolution and fail if any blank/flash frame exists."""
    probe_w = 160
    probe_h = 90
    cmd = [
        ffmpeg_bin, "-hide_banner", "-v", "error", "-i", str(mp4_path),
        "-vf", f"scale={probe_w}:{probe_h}:flags=area",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
    ]
    try:
        proc_ctx = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except FileNotFoundError as exc:
        raise DemoMp4Error(f"Required executable not found: {ffmpeg_bin}") from exc

    frame_bytes = probe_w * probe_h * 3
    blank_indices: list[tuple[int, float]] = []
    idx = 0
    with proc_ctx as proc:
        assert proc.stdout is not None and proc.stderr is not None
        while True:
            chunk = proc.stdout.read(frame_bytes)
            if not chunk:
                break
            if len(chunk) < frame_bytes:
                proc.kill()
                proc.wait()
                raise DemoMp4Error(
                    f"FAIL-CLOSED: truncated decoded frame {idx} ({len(chunk)} < {frame_bytes})"
                )
            if Image is not None and ImageStat is not None:
                img = Image.frombytes("RGB", (probe_w, probe_h), chunk)
                max_std = float(max(ImageStat.Stat(img).stddev))
            else:
                max_std = _rgb24_max_stddev(chunk)
            if max_std < BLANK_STDDEV_THRESHOLD:
                blank_indices.append((idx, max_std))
            idx += 1

        stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
        ret = proc.wait()
    if ret != 0:
        raise DemoMp4Error(f"FAIL-CLOSED: ffmpeg frame decode failed ({ret}): {stderr_text}")
    if idx != expected_frames:
        raise DemoMp4Error(
            f"FAIL-CLOSED: decoded {idx} frames from {mp4_path}, expected {expected_frames}"
        )
    if blank_indices:
        raise DemoMp4Error(
            f"FAIL-CLOSED: detected {len(blank_indices)} blank frame(s): {blank_indices[:5]}"
        )
    return idx, blank_indices


def compute_loop_wrap_diff_mean(
    mp4_path: Path,
    total_frames: int,
    *,
    ffmpeg_bin: str = "ffmpeg",
    supports_fps_mode: bool | None = None,
) -> float:
    """Extract exact first and last frames and return mean RGB absolute pixel difference."""
    if total_frames <= 0:
        raise DemoMp4Error(f"total_frames must be positive, got {total_frames}")
    if supports_fps_mode is None:
        supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)

    with tempfile.TemporaryDirectory(prefix="bistre_mp4_loop_") as tmp:
        tmp_dir = Path(tmp)
        first_path = tmp_dir / "first.png"
        last_path = tmp_dir / "last.png"
        for frame_idx, out_path in ((0, first_path), (total_frames - 1, last_path)):
            cmd = [
                ffmpeg_bin, "-hide_banner", "-v", "error", "-y", "-i", str(mp4_path),
                "-vf", f"select=eq(n\\,{frame_idx})",
                *passthrough_flags(supports_fps_mode),
                "-frames:v", "1", str(out_path),
            ]
            proc = _run_tool(cmd)
            if proc.returncode != 0 or not out_path.is_file():
                stderr_tail = (proc.stderr or "").strip()[-1000:]
                raise DemoMp4Error(
                    f"Failed to extract loop frame {frame_idx} from {mp4_path}: {stderr_tail}"
                )

        if Image is not None and ImageChops is not None and ImageStat is not None:
            with Image.open(first_path) as im_first, Image.open(last_path) as im_last:
                diff = ImageChops.difference(im_first.convert("RGB"), im_last.convert("RGB"))
                return float(sum(ImageStat.Stat(diff).mean) / 3.0)

        raw_frames: list[bytes] = []
        for path in (first_path, last_path):
            proc = _run_tool(
                [
                    ffmpeg_bin, "-hide_banner", "-v", "error", "-i", str(path),
                    "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
                ],
                binary_stdout=True,
            )
            if proc.returncode != 0:
                err = (proc.stderr or b"").decode("utf-8", errors="replace").strip()
                raise DemoMp4Error(f"Failed to decode {path} via ffmpeg: {err}")
            raw_frames.append(proc.stdout or b"")
        if len(raw_frames[0]) != len(raw_frames[1]) or not raw_frames[0]:
            raise DemoMp4Error("Loop wrap comparison failed: frame byte lengths differ")
        total_diff = sum(abs(a - b) for a, b in zip(raw_frames[0], raw_frames[1]))
        return total_diff / len(raw_frames[0])


def audit_mp4(
    mp4_path: Path,
    *,
    keyframes_dir: Path | None = None,
    source_frames_dir: Path | None = None,
    max_bytes: int = MAX_FILE_SIZE_BYTES,
    expected_resolution: tuple[int, int] | None = None,
    min_resolution: tuple[int, int] | None = None,
    verify_frames: bool = False,
    check_loop_wrap: bool = False,
    ffmpeg_bin: str = "ffmpeg",
    ffprobe_bin: str = "ffprobe",
) -> dict[str, Any]:
    """Run full ffprobe, MP4 faststart atom, size-cap, resolution, and optional frame/keyframe audit."""
    if not mp4_path.is_file():
        raise DemoMp4Error(f"MP4 file does not exist: {mp4_path}")

    size_bytes = mp4_path.stat().st_size
    moov_offset, mdat_offset = verify_faststart(mp4_path)
    video_stream, fmt = probe_video_stream(mp4_path, ffprobe_bin=ffprobe_bin)
    violations = validate_ffprobe_metadata(
        video_stream,
        size_bytes,
        max_bytes=max_bytes,
        expected_resolution=expected_resolution,
        min_resolution=min_resolution,
    )
    if violations:
        raise DemoMp4Error(
            f"FAIL-CLOSED: MP4 audit failed for {mp4_path}:\n  - " + "\n  - ".join(violations)
        )

    total_frames: int | None = None
    decoded_frames: int | None = None
    blank_frames = 0
    loop_wrap_diff_mean: float | None = None
    supports_fps_mode: bool | None = None

    if verify_frames or check_loop_wrap or keyframes_dir is not None:
        total_frames = estimate_frame_count(video_stream, fmt)

    if verify_frames:
        assert total_frames is not None
        decoded_frames, blank_list = scan_all_blank_frames(
            mp4_path, total_frames, ffmpeg_bin=ffmpeg_bin
        )
        blank_frames = len(blank_list)

    if check_loop_wrap:
        assert total_frames is not None
        supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)
        loop_wrap_diff_mean = compute_loop_wrap_diff_mean(
            mp4_path, total_frames, ffmpeg_bin=ffmpeg_bin, supports_fps_mode=supports_fps_mode
        )
        if loop_wrap_diff_mean >= LOOP_WRAP_DIFF_MAX:
            raise DemoMp4Error(
                f"FAIL-CLOSED: loop_wrap_diff_mean={loop_wrap_diff_mean:.4f} >= {LOOP_WRAP_DIFF_MAX}"
            )

    keyframe_results: list[tuple[str, Path, float]] = []
    if keyframes_dir is not None:
        assert total_frames is not None
        keyframe_results = extract_and_audit_keyframes(
            mp4_path, keyframes_dir, total_frames,
            source_frames_dir=source_frames_dir,
            ffmpeg_bin=ffmpeg_bin, supports_fps_mode=supports_fps_mode,
        )

    extra_parts: list[str] = []
    if verify_frames:
        extra_parts.append(f"blank_frames={blank_frames} (decoded={decoded_frames})")
    if loop_wrap_diff_mean is not None:
        extra_parts.append(f"loop_wrap_diff_mean={loop_wrap_diff_mean:.4f}")
    extra_suffix = (" | " + " | ".join(extra_parts)) if extra_parts else ""

    res_tag = (
        f"{video_stream.get('width')}x{video_stream.get('height')} | "
        if video_stream.get("width") and video_stream.get("height")
        else ""
    )
    level_val = video_stream.get("level")
    level_tag = (
        f"@L{level_val / 10:.1f}"
        if isinstance(level_val, int) and not isinstance(level_val, bool) and level_val > 0
        else ""
    )
    print(
        f"Audit PASS: {mp4_path} | "
        f"{res_tag}"
        f"{video_stream.get('codec_name')} {video_stream.get('profile')}{level_tag} | "
        f"{video_stream.get('pix_fmt')} | CFR {video_stream.get('avg_frame_rate')} | "
        f"BT.709 ({video_stream.get('color_space')}/{video_stream.get('color_range')}) | "
        f"faststart moov@{moov_offset}<mdat@{mdat_offset} | "
        f"{size_bytes / (1024 * 1024):.2f} MiB ({size_bytes:,} bytes){extra_suffix}"
    )
    return {
        "path": str(mp4_path),
        "size_bytes": size_bytes,
        "moov_offset": moov_offset,
        "mdat_offset": mdat_offset,
        "stream": video_stream,
        "blank_frames": blank_frames,
        "loop_wrap_diff_mean": loop_wrap_diff_mean,
        "keyframes": [
            {"label": label, "path": str(path), "stddev": std}
            for label, path, std in keyframe_results
        ],
    }


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Encode and audit universally decodable full-range 60 fps H.264 High@L4.2 BT.709 MP4 walkthroughs."
    )
    parser.add_argument(
        "--all", action="store_true",
        help="Encode and audit both desktop (1920x1080) and mobile (>=1080x1920) 60 fps demo MP4s.",
    )
    parser.add_argument(
        "--frames-dir", type=Path, default=DESKTOP_PRESET.frames_dir,
        help="Directory containing contiguous frame_%04d.png files.",
    )
    parser.add_argument(
        "--output", type=Path, default=Path("apps/bistre_app/build/demo_walkthrough.mp4"),
        help="Destination MP4 file path.",
    )
    parser.add_argument(
        "--audit-only", type=Path, default=None,
        help="Skip encoding and audit an existing MP4 file.",
    )
    parser.add_argument(
        "--keyframes-dir", type=Path, default=None,
        help="Extract start, mid-transition, and settled PNG keyframes and check for blank frames.",
    )
    parser.add_argument(
        "--preset",
        choices=tuple(RESOLUTION_PRESETS.keys()),
        default=None,
        help="Optional exact target resolution preset to enforce during ffprobe audit.",
    )
    parser.add_argument(
        "--min-width", type=int, default=None,
        help="Optional minimum width in pixels to enforce during ffprobe audit.",
    )
    parser.add_argument(
        "--min-height", type=int, default=None,
        help="Optional minimum height in pixels to enforce during ffprobe audit.",
    )
    parser.add_argument(
        "--verify-frames", action="store_true",
        help="Decode all frames and verify blank_frames == 0 (always enabled when encoding).",
    )
    parser.add_argument(
        "--check-loop-wrap", action="store_true",
        help="Verify first/last frame loop_wrap_diff_mean < 1.0 (always enabled when encoding).",
    )
    parser.add_argument(
        "--start-crf", type=int, default=None,
        help=f"Optional initial libx264 CRF value (default: CRF ladder {list(CRF_LADDER)}).",
    )
    parser.add_argument(
        "--max-crf", type=int, default=None,
        help="Optional maximum CRF value when stepping by 1 to meet --max-bytes.",
    )
    parser.add_argument(
        "--max-bytes", type=int, default=MAX_FILE_SIZE_BYTES,
        help=f"Maximum allowed MP4 size in bytes (default: {MAX_FILE_SIZE_BYTES}).",
    )
    parser.add_argument("--ffmpeg", default="ffmpeg", help="Path to ffmpeg executable.")
    parser.add_argument("--ffprobe", default="ffprobe", help="Path to ffprobe executable.")
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    expected_resolution = (
        RESOLUTION_PRESETS[args.preset] if args.preset is not None else None
    )
    min_resolution: tuple[int, int] | None = None
    if args.min_width is not None or args.min_height is not None:
        min_resolution = (args.min_width or 0, args.min_height or 0)
    try:
        if args.audit_only is not None:
            audit_mp4(
                args.audit_only,
                keyframes_dir=args.keyframes_dir,
                max_bytes=args.max_bytes,
                expected_resolution=expected_resolution,
                min_resolution=min_resolution,
                verify_frames=args.verify_frames,
                check_loop_wrap=args.check_loop_wrap,
                ffmpeg_bin=args.ffmpeg,
                ffprobe_bin=args.ffprobe,
            )
            return 0

        if args.all:
            for preset in (DESKTOP_PRESET, MOBILE_PRESET):
                print(f"\n=== Assembling {preset.name} demo MP4 ===")
                kf_dir = (args.keyframes_dir / preset.name) if args.keyframes_dir is not None else None
                encode_mp4(
                    preset.frames_dir, preset.output_path,
                    max_bytes=args.max_bytes,
                    start_crf=args.start_crf, max_crf=args.max_crf,
                    ffmpeg_bin=args.ffmpeg,
                )
                audit_mp4(
                    preset.output_path,
                    keyframes_dir=kf_dir,
                    source_frames_dir=preset.frames_dir,
                    max_bytes=args.max_bytes,
                    expected_resolution=preset.expected_resolution,
                    min_resolution=preset.min_resolution,
                    verify_frames=True,
                    check_loop_wrap=True,
                    ffmpeg_bin=args.ffmpeg,
                    ffprobe_bin=args.ffprobe,
                )
            return 0

        encode_mp4(
            args.frames_dir, args.output,
            max_bytes=args.max_bytes,
            start_crf=args.start_crf, max_crf=args.max_crf,
            ffmpeg_bin=args.ffmpeg,
        )
        audit_mp4(
            args.output,
            keyframes_dir=args.keyframes_dir,
            source_frames_dir=args.frames_dir,
            max_bytes=args.max_bytes,
            expected_resolution=expected_resolution,
            min_resolution=min_resolution,
            verify_frames=True,
            check_loop_wrap=args.check_loop_wrap,
            ffmpeg_bin=args.ffmpeg,
            ffprobe_bin=args.ffprobe,
        )
        return 0
    except DemoMp4Error as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
