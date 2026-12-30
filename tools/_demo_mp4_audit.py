"""Source frame, MP4 faststart atom, ffprobe metadata, and keyframe auditing."""

from __future__ import annotations

import concurrent.futures
import hashlib
import io
import json
import math
import os
import shutil
import struct
import subprocess
from pathlib import Path
from typing import Any, Callable, Sequence

if __package__:
    from ._demo_mp4_captions import (
        DEFAULT_EN_L10N_CATALOG,
        DemoMp4Error,
        validate_caption_manifest,
    )
else:
    from _demo_mp4_captions import (
        DEFAULT_EN_L10N_CATALOG,
        DemoMp4Error,
        validate_caption_manifest,
    )

try:
    from PIL import Image, ImageChops, ImageStat
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageChops = None  # type: ignore[assignment]
    ImageStat = None  # type: ignore[assignment]

MAX_H264_LEVEL = 42
TARGET_FRAMERATE = 60
TARGET_FRAMERATE_STR = "60/1"
BLANK_STDDEV_THRESHOLD = 4.0
MAX_KEYFRAME_MEAN_RGB_DIFF = 3.5
LOOP_WRAP_DIFF_MAX = 1.0

ALLOWED_PIX_FMTS = frozenset({"yuv420p", "yuvj420p"})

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

ToolRunner = Callable[..., subprocess.CompletedProcess[Any]]


def _default_run_tool(
    cmd: Sequence[str], *, binary_stdout: bool = False
) -> subprocess.CompletedProcess[Any]:
    try:
        return subprocess.run(
            list(cmd), capture_output=True, text=not binary_stdout, check=False
        )
    except FileNotFoundError as exc:
        raise DemoMp4Error(f"Required executable not found: {cmd[0]}") from exc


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


def _decode_rgb24(
    image_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = _default_run_tool,
) -> bytes:
    proc = run_tool(
        [
            ffmpeg_bin,
            "-hide_banner",
            "-v",
            "error",
            "-i",
            str(image_path),
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-",
        ],
        binary_stdout=True,
    )
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", errors="replace").strip()
        raise DemoMp4Error(f"Failed to decode image {image_path} via ffmpeg: {err}")
    return proc.stdout or b""


def _compute_image_max_stddev_from_bytes(
    raw: bytes,
    image_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = _default_run_tool,
) -> float:
    """Return max RGB channel stddev from in-memory PNG bytes via Pillow, or ffmpeg fallback."""
    if Image is not None and ImageStat is not None:
        with Image.open(io.BytesIO(raw)) as img:
            return float(max(ImageStat.Stat(img.convert("RGB")).stddev))
    return _rgb24_max_stddev(
        _decode_rgb24(image_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    )


def compute_image_max_stddev(
    image_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = _default_run_tool,
) -> float:
    """Return max RGB channel stddev via Pillow, or decode raw RGB24 via ffmpeg."""
    if Image is not None and ImageStat is not None:
        with Image.open(image_path) as img:
            return float(max(ImageStat.Stat(img.convert("RGB")).stddev))
    return _rgb24_max_stddev(
        _decode_rgb24(image_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    )


def compute_image_mean_abs_diff(
    first_path: Path,
    second_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = _default_run_tool,
) -> float:
    """Return mean per-channel RGB absolute difference in [0, 255] between two images."""
    if Image is not None and ImageChops is not None and ImageStat is not None:
        with Image.open(first_path) as img_a, Image.open(second_path) as img_b:
            rgb_a = img_a.convert("RGB")
            rgb_b = img_b.convert("RGB")
            if rgb_a.size != rgb_b.size:
                raise DemoMp4Error(
                    f"Loop wrap image size mismatch: {rgb_a.size} vs {rgb_b.size}"
                )
            diff = ImageChops.difference(rgb_a, rgb_b)
            return float(sum(ImageStat.Stat(diff).mean) / 3.0)

    raw_a = _decode_rgb24(first_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    raw_b = _decode_rgb24(second_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    if len(raw_a) != len(raw_b) or not raw_a:
        raise DemoMp4Error(
            f"Loop wrap raw RGB length mismatch: {len(raw_a)} vs {len(raw_b)}"
        )
    return sum(abs(a - b) for a, b in zip(raw_a, raw_b)) / len(raw_a)


def audit_source_frames(
    frames_dir: Path,
    *,
    start_number: int,
    frame_count: int,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    run_tool: ToolRunner = _default_run_tool,
) -> dict[str, Any]:
    """Audit source PNG frames for blank frames, loop wrap continuity, and captions.json."""
    blank_frames: list[tuple[int, float]] = []
    inode_to_digest: dict[tuple[int, int], bytes] = {}
    frame_digests: list[tuple[int, bytes]] = []
    futures: dict[bytes, concurrent.futures.Future[float]] = {}
    max_workers = max(1, min(frame_count, os.cpu_count() or 4))

    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        for offset in range(frame_count):
            idx = start_number + offset
            path = frames_dir / f"frame_{idx:04d}.png"
            st = path.stat()
            inode_key = (st.st_dev, st.st_ino) if st.st_ino != 0 else None
            if inode_key is not None and inode_key in inode_to_digest:
                frame_digests.append((idx, inode_to_digest[inode_key]))
                continue
            raw = path.read_bytes()
            digest = hashlib.blake2b(raw, digest_size=16).digest()
            if inode_key is not None:
                inode_to_digest[inode_key] = digest
            frame_digests.append((idx, digest))
            if digest not in futures:
                futures[digest] = pool.submit(
                    _compute_image_max_stddev_from_bytes,
                    raw,
                    path,
                    ffmpeg_bin=ffmpeg_bin,
                    run_tool=run_tool,
                )

        stddevs = {digest: fut.result() for digest, fut in futures.items()}

    for idx, digest in frame_digests:
        stddev = stddevs[digest]
        if stddev < BLANK_STDDEV_THRESHOLD:
            blank_frames.append((idx, stddev))

    if blank_frames:
        sample = ", ".join(
            f"frame_{idx:04d}.png (stddev={std:.2f})" for idx, std in blank_frames[:5]
        )
        raise DemoMp4Error(
            f"FAIL-CLOSED: detected {len(blank_frames)} blank source frame(s) "
            f"below stddev {BLANK_STDDEV_THRESHOLD}: {sample}"
        )

    loop_diff = 0.0
    if check_loop_wrap and frame_count >= 2:
        first_path = frames_dir / f"frame_{start_number:04d}.png"
        last_path = frames_dir / f"frame_{start_number + frame_count - 1:04d}.png"
        loop_diff = compute_image_mean_abs_diff(
            first_path, last_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool
        )
        if loop_diff >= max_loop_diff:
            raise DemoMp4Error(
                f"FAIL-CLOSED: source loop_wrap_diff_mean={loop_diff:.4f} >= {max_loop_diff}"
            )

    manifest_path = frames_dir / "captions.json"
    if manifest_path.is_file():
        catalog = (
            DEFAULT_EN_L10N_CATALOG if DEFAULT_EN_L10N_CATALOG.is_file() else None
        )
        manifest_violations = validate_caption_manifest(
            manifest_path,
            expected_frame_count=frame_count,
            l10n_catalog=catalog,
        )
        if manifest_violations:
            raise DemoMp4Error(
                "FAIL-CLOSED: demo caption manifest audit failed:\n  - "
                + "\n  - ".join(manifest_violations)
            )

    return {
        "frame_count": frame_count,
        "blank_frames": 0,
        "loop_wrap_diff_mean": loop_diff,
    }


def parse_mp4_top_level_atoms(mp4_path: Path) -> list[tuple[str, int, int]]:
    """Parse top-level ISO BMFF boxes and return (box_type, offset, size) tuples."""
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
    """Verify moov precedes mdat at the top level and return (moov_offset, mdat_offset)."""
    atoms = parse_mp4_top_level_atoms(mp4_path)
    moov_offset = next((off for box, off, _ in atoms if box == "moov"), None)
    mdat_offset = next((off for box, off, _ in atoms if box == "mdat"), None)
    if moov_offset is None:
        raise DemoMp4Error(
            f"MP4 faststart check failed: missing top-level 'moov' box in {mp4_path}"
        )
    if mdat_offset is None:
        raise DemoMp4Error(
            f"MP4 faststart check failed: missing top-level 'mdat' box in {mp4_path}"
        )
    if moov_offset >= mdat_offset:
        raise DemoMp4Error(
            f"MP4 faststart check failed: 'moov' (offset {moov_offset}) "
            f"does not precede 'mdat' (offset {mdat_offset}) in {mp4_path}"
        )
    return moov_offset, mdat_offset


def probe_video_stream(
    mp4_path: Path,
    ffprobe_bin: str = "ffprobe",
    *,
    run_tool: ToolRunner = _default_run_tool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run ffprobe JSON inspection and return (video_stream, format_dict)."""
    cmd = [
        ffprobe_bin,
        "-v",
        "error",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        str(mp4_path),
    ]
    proc = run_tool(cmd)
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
    exact_width: int | None = None,
    exact_height: int | None = None,
    min_width: int | None = None,
    min_height: int | None = None,
) -> list[str]:
    """Return contract violations for the probed video stream and dimensions."""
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

    pix_fmt = video_stream.get("pix_fmt")
    if pix_fmt not in ALLOWED_PIX_FMTS:
        violations.append(
            f"pix_fmt={pix_fmt!r} (expected one of {sorted(ALLOWED_PIX_FMTS)!r})"
        )

    width = video_stream.get("width")
    height = video_stream.get("height")
    if exact_width is not None and width != exact_width:
        violations.append(f"width={width!r} (expected exact {exact_width})")
    if exact_height is not None and height != exact_height:
        violations.append(f"height={height!r} (expected exact {exact_height})")
    if min_width is not None and (not isinstance(width, int) or width < min_width):
        violations.append(f"width={width!r} (expected >= {min_width})")
    if min_height is not None and (not isinstance(height, int) or height < min_height):
        violations.append(f"height={height!r} (expected >= {min_height})")

    if size_bytes <= 0:
        violations.append(f"file size={size_bytes} bytes (must be > 0)")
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
    """Return (label, frame_index) pairs for start, mid-transition, and settled frames."""
    if total_frames <= 0:
        raise DemoMp4Error(f"total_frames must be positive, got {total_frames}")
    return [("start", 0), ("mid", total_frames // 2), ("settled", total_frames - 1)]


def _extract_keyframes_single_pass(
    mp4_path: Path,
    keyframes_dir: Path,
    targets: Sequence[tuple[str, int]],
    *,
    passthrough_args: Sequence[str],
    ffmpeg_bin: str,
    run_tool: ToolRunner,
) -> dict[str, Path]:
    """Extract all requested keyframes in one ffmpeg decode pass and map to labeled PNG paths."""
    unique_indices = sorted({frame_idx for _, frame_idx in targets})
    select_expr = "+".join(f"eq(n\\,{frame_idx})" for frame_idx in unique_indices)
    temp_pattern = keyframes_dir / "_keyframe_pass_%02d.png"
    for stale in keyframes_dir.glob("_keyframe_pass_*.png"):
        stale.unlink()

    cmd = [
        ffmpeg_bin,
        "-hide_banner",
        "-y",
        "-i",
        str(mp4_path),
        "-vf",
        f"select={select_expr}",
        *passthrough_args,
        "-frames:v",
        str(len(unique_indices)),
        str(temp_pattern),
    ]
    proc = run_tool(cmd)
    if proc.returncode != 0:
        stderr_tail = (proc.stderr or "").strip()[-1000:]
        raise DemoMp4Error(
            f"Failed to extract keyframes ({unique_indices}): {stderr_tail}"
        )

    raw_by_index: dict[int, Path] = {}
    for pos, frame_idx in enumerate(unique_indices, start=1):
        raw_path = keyframes_dir / f"_keyframe_pass_{pos:02d}.png"
        if not raw_path.is_file():
            raise DemoMp4Error(
                f"Failed to extract keyframe at index {frame_idx}: missing {raw_path.name}"
            )
        raw_by_index[frame_idx] = raw_path

    remaining_uses: dict[int, int] = {}
    for _, frame_idx in targets:
        remaining_uses[frame_idx] = remaining_uses.get(frame_idx, 0) + 1

    extracted_paths: dict[str, Path] = {}
    for label, frame_idx in targets:
        out_path = keyframes_dir / f"keyframe_{label}.png"
        raw_path = raw_by_index[frame_idx]
        remaining_uses[frame_idx] -= 1
        if remaining_uses[frame_idx] == 0:
            raw_path.replace(out_path)
        else:
            shutil.copyfile(raw_path, out_path)
        extracted_paths[label] = out_path

    return extracted_paths


def _check_keyframe_color_fidelity(
    source_frames_dir: Path | None,
    source_start_number: int,
    label: str,
    frame_idx: int,
    out_path: Path,
    *,
    ffmpeg_bin: str,
    run_tool: ToolRunner,
) -> str | None:
    if source_frames_dir is None:
        return None
    source_png = source_frames_dir / f"frame_{source_start_number + frame_idx:04d}.png"
    if not source_png.is_file():
        return None
    mean_diff = compute_image_mean_abs_diff(
        source_png, out_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool
    )
    if mean_diff <= MAX_KEYFRAME_MEAN_RGB_DIFF:
        return None
    return (
        f"{label} ({out_path.name} vs {source_png.name}: "
        f"mean_rgb_diff={mean_diff:.2f})"
    )


def extract_and_audit_keyframes(
    mp4_path: Path,
    keyframes_dir: Path,
    total_frames: int,
    *,
    source_frames_dir: Path | None = None,
    source_start_number: int = 0,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    passthrough_args: Sequence[str] = ("-fps_mode", "passthrough"),
    run_tool: ToolRunner = _default_run_tool,
) -> tuple[list[tuple[str, Path, float]], float]:
    """Extract start, mid-transition, and settled PNG keyframes and fail on blank, drift, or wrap errors."""
    keyframes_dir.mkdir(parents=True, exist_ok=True)
    for old in keyframes_dir.glob("keyframe_*.png"):
        old.unlink()

    results: list[tuple[str, Path, float]] = []
    blank_frames: list[tuple[str, Path, float]] = []
    color_drifts: list[str] = []
    extracted_paths: dict[str, Path] = {}

    targets = keyframe_indices(total_frames)
    extracted_paths = _extract_keyframes_single_pass(
        mp4_path,
        keyframes_dir,
        targets,
        passthrough_args=passthrough_args,
        ffmpeg_bin=ffmpeg_bin,
        run_tool=run_tool,
    )

    for label, frame_idx in targets:
        out_path = extracted_paths[label]
        stddev = compute_image_max_stddev(
            out_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool
        )
        results.append((label, out_path, stddev))
        if stddev < BLANK_STDDEV_THRESHOLD:
            blank_frames.append((label, out_path, stddev))

        drift = _check_keyframe_color_fidelity(
            source_frames_dir,
            source_start_number,
            label,
            frame_idx,
            out_path,
            ffmpeg_bin=ffmpeg_bin,
            run_tool=run_tool,
        )
        if drift is not None:
            color_drifts.append(drift)

    if blank_frames:
        details = ", ".join(
            f"{label} ({path.name}, stddev={std:.2f})"
            for label, path, std in blank_frames
        )
        raise DemoMp4Error(
            f"FAIL-CLOSED: detected blank keyframe(s) below stddev {BLANK_STDDEV_THRESHOLD}: {details}"
        )

    if color_drifts:
        raise DemoMp4Error(
            "FAIL-CLOSED: keyframe color fidelity check failed "
            f"(limit: mean<={MAX_KEYFRAME_MEAN_RGB_DIFF}): " + "; ".join(color_drifts)
        )

    loop_diff = 0.0
    if check_loop_wrap and total_frames >= 2:
        loop_diff = compute_image_mean_abs_diff(
            extracted_paths["start"],
            extracted_paths["settled"],
            ffmpeg_bin=ffmpeg_bin,
            run_tool=run_tool,
        )
        if loop_diff >= max_loop_diff:
            raise DemoMp4Error(
                f"FAIL-CLOSED: decoded loop_wrap_diff_mean={loop_diff:.4f} >= {max_loop_diff}"
            )

    print(
        "Extracted keyframes: "
        + ", ".join(
            f"{label}={path.name} (stddev={std:.2f})" for label, path, std in results
        )
        + f" | loop_wrap_diff_mean={loop_diff:.4f}"
    )
    return results, loop_diff


def audit_mp4(
    mp4_path: Path,
    *,
    keyframes_dir: Path | None = None,
    source_frames_dir: Path | None = None,
    source_start_number: int = 0,
    exact_width: int | None = None,
    exact_height: int | None = None,
    min_width: int | None = None,
    min_height: int | None = None,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    ffprobe_bin: str = "ffprobe",
    passthrough_args: Sequence[str] = ("-fps_mode", "passthrough"),
    run_tool: ToolRunner = _default_run_tool,
) -> dict[str, Any]:
    """Run ffprobe, MP4 faststart atom, resolution, and keyframe audits."""
    if not mp4_path.is_file():
        raise DemoMp4Error(f"MP4 file does not exist: {mp4_path}")

    size_bytes = mp4_path.stat().st_size
    moov_offset, mdat_offset = verify_faststart(mp4_path)
    video_stream, fmt = probe_video_stream(
        mp4_path, ffprobe_bin=ffprobe_bin, run_tool=run_tool
    )
    violations = validate_ffprobe_metadata(
        video_stream,
        size_bytes,
        exact_width=exact_width,
        exact_height=exact_height,
        min_width=min_width,
        min_height=min_height,
    )
    if violations:
        raise DemoMp4Error(
            f"FAIL-CLOSED: MP4 audit failed for {mp4_path}:\n  - "
            + "\n  - ".join(violations)
        )

    keyframe_results: list[tuple[str, Path, float]] = []
    loop_diff = 0.0
    if keyframes_dir is not None:
        total_frames = estimate_frame_count(video_stream, fmt)
        keyframe_results, loop_diff = extract_and_audit_keyframes(
            mp4_path,
            keyframes_dir,
            total_frames,
            source_frames_dir=source_frames_dir,
            source_start_number=source_start_number,
            check_loop_wrap=check_loop_wrap,
            max_loop_diff=max_loop_diff,
            ffmpeg_bin=ffmpeg_bin,
            passthrough_args=passthrough_args,
            run_tool=run_tool,
        )

    dims = f"{video_stream.get('width')}x{video_stream.get('height')}"
    level_val = video_stream.get("level")
    level_tag = (
        f"@L{level_val / 10:.1f}"
        if isinstance(level_val, int) and not isinstance(level_val, bool) and level_val > 0
        else ""
    )
    print(
        f"Audit PASS: {mp4_path} | {dims} | "
        f"{video_stream.get('codec_name')} {video_stream.get('profile')}{level_tag} | "
        f"{video_stream.get('pix_fmt')} | CFR {video_stream.get('avg_frame_rate')} | "
        f"BT.709 ({video_stream.get('color_space')}/{video_stream.get('color_range')}) | "
        f"faststart moov@{moov_offset}<mdat@{mdat_offset} | "
        f"{size_bytes / (1024 * 1024):.2f} MiB ({size_bytes:,} bytes)"
    )
    return {
        "path": str(mp4_path),
        "size_bytes": size_bytes,
        "moov_offset": moov_offset,
        "mdat_offset": mdat_offset,
        "stream": video_stream,
        "loop_wrap_diff_mean": loop_diff,
        "keyframes": [
            {"label": label, "path": str(path), "stddev": std}
            for label, path, std in keyframe_results
        ],
    }
