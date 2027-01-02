"""MP4 faststart atom, ffprobe metadata, caption span, and keyframe fidelity auditing."""

from __future__ import annotations

import json
import math
import re
import struct
import subprocess
from pathlib import Path
from typing import Any, Callable, Sequence

try:
    from PIL import Image, ImageChops, ImageStat
    _HAS_PIL = True
except ImportError:
    Image = ImageChops = ImageStat = None  # type: ignore[assignment]
    _HAS_PIL = False

def _load_demo_audit_config() -> dict[str, Any]:
    cfg_path = Path(__file__).resolve().parent.parent / ".guard" / "demo_audit.json"
    if cfg_path.is_file():
        return json.loads(cfg_path.read_text(encoding="utf-8"))
    return {}


_AUDIT_CFG = _load_demo_audit_config()
MAX_H264_LEVEL = int(_AUDIT_CFG.get("max_h264_level", 42))
TARGET_FRAMERATE = int(_AUDIT_CFG.get("target_fps", 60))
TARGET_FRAMERATE_STR = f"{TARGET_FRAMERATE}/1"
BLANK_STDDEV_THRESHOLD = float(_AUDIT_CFG.get("blank_stddev_threshold", 4.0))
MAX_KEYFRAME_MEAN_RGB_DIFF = float(_AUDIT_CFG.get("max_keyframe_mean_rgb_diff", 3.5))
LOOP_WRAP_DIFF_MAX = float(_AUDIT_CFG.get("loop_wrap_diff_max", 1.0))
MIN_CAPTION_DWELL_FRAMES = int(_AUDIT_CFG.get("min_caption_dwell_frames", 30))
BLACK_FLASH_YAVG_MAX = float(_AUDIT_CFG.get("black_flash_yavg_max", 16.0))
BLACK_FLASH_YMIN_MAX = float(_AUDIT_CFG.get("black_flash_ymin_max", 8.0))
MAX_FLASH_DIP_FRAMES = int(_AUDIT_CFG.get("max_flash_dip_frames", 8))
LUMINANCE_DIP_RATIO = float(_AUDIT_CFG.get("luminance_dip_ratio", 0.85))
MIN_LUMINANCE_DIP_DELTA = float(_AUDIT_CFG.get("min_luminance_dip_delta", 18.0))

_FRAME_HEADER_RE = re.compile(r"^frame:(\d+)\b")
_YMIN_RE = re.compile(r"^lavfi\.signalstats\.YMIN=([0-9.]+)")
_YAVG_RE = re.compile(r"^lavfi\.signalstats\.YAVG=([0-9.]+)")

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


class DemoMp4Error(RuntimeError):
    """Raised when MP4 box parsing, ffprobe audit, caption validation, or keyframe audit fails."""


def default_run_tool(cmd: Sequence[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[Any]:
    try:
        return subprocess.run(list(cmd), capture_output=True, text=not binary_stdout, check=False)
    except FileNotFoundError as exc:
        raise DemoMp4Error(f"Required executable not found: {cmd[0]}") from exc


def rgb24_max_stddev(raw_rgb: bytes) -> float:
    pixel_count = len(raw_rgb) // 3
    if pixel_count == 0:
        return 0.0
    max_std = 0.0
    for channel in range(3):
        values = raw_rgb[channel::3]
        mean = sum(values) / pixel_count
        max_std = max(max_std, math.sqrt(sum((v - mean) ** 2 for v in values) / pixel_count))
    return max_std


def decode_rgb24(
    image_path: Path, ffmpeg_bin: str = "ffmpeg", *, run_tool: ToolRunner = default_run_tool
) -> bytes:
    proc = run_tool(
        [ffmpeg_bin, "-hide_banner", "-v", "error", "-i", str(image_path), "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
        binary_stdout=True,
    )
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", errors="replace").strip()
        raise DemoMp4Error(f"Failed to decode image {image_path} via ffmpeg: {err}")
    return proc.stdout or b""


def compute_image_max_stddev(
    image_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = default_run_tool,
) -> float:
    """Return max RGB channel stddev via Pillow, or decode raw RGB24 via ffmpeg."""
    if _HAS_PIL:
        with Image.open(image_path) as img:
            return float(max(ImageStat.Stat(img.convert("RGB")).stddev))
    return rgb24_max_stddev(decode_rgb24(image_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool))


def compute_image_mean_abs_diff(
    first_path: Path,
    second_path: Path,
    ffmpeg_bin: str = "ffmpeg",
    *,
    run_tool: ToolRunner = default_run_tool,
) -> float:
    """Return mean per-channel RGB absolute difference in [0, 255] between two images."""
    if _HAS_PIL:
        with Image.open(first_path) as img_a, Image.open(second_path) as img_b:
            rgb_a, rgb_b = img_a.convert("RGB"), img_b.convert("RGB")
            if rgb_a.size != rgb_b.size:
                raise DemoMp4Error(f"Image size mismatch: {rgb_a.size} vs {rgb_b.size}")
            return float(sum(ImageStat.Stat(ImageChops.difference(rgb_a, rgb_b)).mean) / 3.0)

    raw_a = decode_rgb24(first_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    raw_b = decode_rgb24(second_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
    if len(raw_a) != len(raw_b) or not raw_a:
        raise DemoMp4Error(f"Raw RGB length mismatch: {len(raw_a)} vs {len(raw_b)}")
    return sum(abs(a - b) for a, b in zip(raw_a, raw_b)) / len(raw_a)


def validate_caption_manifest(
    manifest_path: Path, *, expected_frame_count: int | None = None
) -> list[str]:
    """Validate captured captions.json monotonic frame spans and non-empty single-line text."""
    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"{manifest_path}: failed to read manifest ({exc})"]

    violations: list[str] = []
    total_frames = payload.get("total_frames")
    if not isinstance(total_frames, int) or total_frames <= 0:
        violations.append(f"{manifest_path}: invalid total_frames={total_frames!r}")
    elif expected_frame_count is not None and total_frames != expected_frame_count:
        violations.append(
            f"{manifest_path}: total_frames={total_frames} != frame_count={expected_frame_count}"
        )

    mid_frame_index = payload.get("mid_frame_index")
    if mid_frame_index is not None:
        if (
            isinstance(mid_frame_index, bool)
            or not isinstance(mid_frame_index, int)
            or mid_frame_index <= 0
            or (isinstance(total_frames, int) and mid_frame_index >= total_frames)
        ):
            violations.append(
                f"{manifest_path}: invalid mid_frame_index={mid_frame_index!r} for total_frames={total_frames!r}"
            )

    spans = payload.get("captions")
    if not isinstance(spans, list) or not spans:
        return violations + [f"{manifest_path}: captions list is missing or empty"]

    prev_end = 0
    for idx, span in enumerate(spans):
        if not isinstance(span, dict):
            violations.append(f"{manifest_path}[{idx}]: entry must be an object")
            continue
        scene_id = str(span.get("scene_id", f"idx_{idx}"))
        text = str(span.get("text", ""))
        if not text.strip() or "\n" in text or "\r" in text:
            violations.append(f"{manifest_path.name}[{scene_id}]: caption must be non-empty single-line")
        start_f, end_f = span.get("start_frame"), span.get("end_frame")
        if not isinstance(start_f, int) or not isinstance(end_f, int):
            violations.append(f"{manifest_path.name}[{scene_id}]: start_frame/end_frame must be ints")
            continue
        if start_f <= 0:
            violations.append(f"{manifest_path.name}[{scene_id}]: start_frame={start_f} must be > 0")
        if start_f < prev_end:
            violations.append(f"{manifest_path.name}[{scene_id}]: overlapping span start_frame={start_f} < prev_end={prev_end}")
        if end_f - start_f < MIN_CAPTION_DWELL_FRAMES:
            violations.append(f"{manifest_path.name}[{scene_id}]: dwell {end_f - start_f} < {MIN_CAPTION_DWELL_FRAMES}")
        if isinstance(total_frames, int) and end_f >= total_frames:
            violations.append(f"{manifest_path.name}[{scene_id}]: end_frame={end_f} >= total_frames={total_frames}")
        prev_end = end_f
    return violations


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
                raise DemoMp4Error(f"Truncated MP4 box header at offset {offset}")
            handle.seek(offset)
            raw_size, raw_type = struct.unpack(">I4s", handle.read(8))
            box_type = raw_type.decode("latin1")
            if raw_size == 1:
                if file_size - offset < 16:
                    raise DemoMp4Error(f"Truncated 64-bit MP4 box size for '{box_type}'")
                box_size = struct.unpack(">Q", handle.read(8))[0]
                header_size = 16
            elif raw_size == 0:
                box_size, header_size = file_size - offset, 8
            else:
                box_size, header_size = raw_size, 8

            if box_size < header_size or offset + box_size > file_size:
                raise DemoMp4Error(
                    f"Invalid MP4 box '{box_type}' at offset {offset}: size={box_size}"
                )
            atoms.append((box_type, offset, box_size))
            offset += box_size
    return atoms


def verify_faststart(mp4_path: Path) -> tuple[int, int]:
    """Verify moov precedes mdat at the top level and return (moov_offset, mdat_offset)."""
    atoms = parse_mp4_top_level_atoms(mp4_path)
    moov_off = next((off for box, off, _ in atoms if box == "moov"), None)
    mdat_off = next((off for box, off, _ in atoms if box == "mdat"), None)
    if moov_off is None:
        raise DemoMp4Error(f"MP4 faststart check failed: missing top-level 'moov' box in {mp4_path}")
    if mdat_off is None:
        raise DemoMp4Error(f"MP4 faststart check failed: missing top-level 'mdat' box in {mp4_path}")
    if moov_off >= mdat_off:
        raise DemoMp4Error(
            f"MP4 faststart check failed: 'moov' (offset {moov_off}) does not precede 'mdat' (offset {mdat_off})"
        )
    return moov_off, mdat_off


def probe_video_stream(
    mp4_path: Path,
    ffprobe_bin: str = "ffprobe",
    *,
    run_tool: ToolRunner = default_run_tool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run ffprobe JSON inspection and return (video_stream, format_dict)."""
    proc = run_tool(
        [ffprobe_bin, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(mp4_path)]
    )
    if proc.returncode != 0:
        raise DemoMp4Error(f"ffprobe failed (exit {proc.returncode}): {(proc.stderr or '').strip()[-1000:]}")
    try:
        payload = json.loads(proc.stdout or "{}")
    except json.JSONDecodeError as exc:
        raise DemoMp4Error(f"ffprobe returned invalid JSON: {exc}") from exc

    video_stream = next(
        (s for s in (payload.get("streams") or []) if s.get("codec_type") == "video"), None
    )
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
    violations = [
        f"{key}={video_stream.get(key)!r} (expected {expected!r})"
        for key, expected in REQUIRED_STREAM_FIELDS.items()
        if video_stream.get(key) != expected
    ]
    raw_level = video_stream.get("level")
    if isinstance(raw_level, bool) or not isinstance(raw_level, int) or not (0 < raw_level <= MAX_H264_LEVEL):
        violations.append(f"level={raw_level!r} (expected integer <= {MAX_H264_LEVEL})")
    if video_stream.get("pix_fmt") not in ALLOWED_PIX_FMTS:
        violations.append(f"pix_fmt={video_stream.get('pix_fmt')!r} (expected {sorted(ALLOWED_PIX_FMTS)!r})")

    for name, val, exact_v, min_v in (
        ("width", video_stream.get("width"), exact_width, min_width),
        ("height", video_stream.get("height"), exact_height, min_height),
    ):
        if exact_v is not None and val != exact_v:
            violations.append(f"{name}={val!r} (expected exact {exact_v})")
        if min_v is not None and (not isinstance(val, int) or val < min_v):
            violations.append(f"{name}={val!r} (expected >= {min_v})")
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


def keyframe_indices(
    total_frames: int, *, mid_frame_index: int | None = None
) -> list[tuple[str, int]]:
    """Return (label, frame_index) pairs for start, mid-transition, and settled frames."""
    if total_frames <= 0:
        raise DemoMp4Error(f"total_frames must be positive, got {total_frames}")
    mid = (
        mid_frame_index
        if isinstance(mid_frame_index, int) and 0 < mid_frame_index < total_frames
        else total_frames // 2
    )
    return [("start", 0), ("mid", mid), ("settled", total_frames - 1)]


def audit_keyframes(
    mp4_path: Path,
    keyframes_dir: Path,
    total_frames: int,
    *,
    mid_frame_index: int | None = None,
    reference_frames: dict[str, Path] | None = None,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    passthrough_args: Sequence[str] = ("-fps_mode", "passthrough"),
    run_tool: ToolRunner = default_run_tool,
) -> tuple[list[tuple[str, Path, float]], float]:
    """Extract start, mid-transition, and settled PNG keyframes and fail on blank, drift, or wrap errors."""
    keyframes_dir.mkdir(parents=True, exist_ok=True)
    for old in keyframes_dir.glob("keyframe_*.png"):
        old.unlink()

    targets = [
        (label, idx, keyframes_dir / f"keyframe_{label}.png")
        for label, idx in keyframe_indices(total_frames, mid_frame_index=mid_frame_index)
    ]
    cmd: list[str] = [ffmpeg_bin, "-hide_banner", "-y"]
    for _label, frame_idx, _out_path in targets:
        seek_secs = max(0.0, (frame_idx - 0.25) / TARGET_FRAMERATE) if frame_idx > 0 else 0.0
        cmd.extend(["-ss", f"{seek_secs:.6f}", "-i", str(mp4_path)])
    for input_idx, (_label, _frame_idx, out_path) in enumerate(targets):
        cmd.extend(["-map", f"{input_idx}:v:0", *passthrough_args, "-frames:v", "1", str(out_path)])
    proc = run_tool(cmd)
    missing = [f"{lbl} ({idx})" for lbl, idx, out in targets if not out.is_file()]
    if proc.returncode != 0 or missing:
        detail = ", ".join(missing) if missing else "ffmpeg error"
        raise DemoMp4Error(f"Failed to extract keyframes ({detail}): {(proc.stderr or '').strip()[-1000:]}")

    results: list[tuple[str, Path, float]] = []
    blank_frames: list[str] = []
    color_drifts: list[str] = []
    extracted: dict[str, Path] = {}
    for label, _frame_idx, out_path in targets:
        std = compute_image_max_stddev(out_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
        results.append((label, out_path, std))
        extracted[label] = out_path
        if std < BLANK_STDDEV_THRESHOLD:
            blank_frames.append(f"{label} ({out_path.name}, stddev={std:.2f})")
        ref_png = reference_frames.get(label) if reference_frames is not None else None
        if ref_png is not None and ref_png.is_file():
            diff = compute_image_mean_abs_diff(ref_png, out_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool)
            if diff > MAX_KEYFRAME_MEAN_RGB_DIFF:
                color_drifts.append(f"{label} ({out_path.name} vs {ref_png.name}: mean_rgb_diff={diff:.2f})")

    if blank_frames:
        raise DemoMp4Error(f"FAIL-CLOSED: detected blank keyframe(s) below stddev {BLANK_STDDEV_THRESHOLD}: {', '.join(blank_frames)}")
    if color_drifts:
        raise DemoMp4Error(f"FAIL-CLOSED: keyframe color fidelity failed (limit<={MAX_KEYFRAME_MEAN_RGB_DIFF}): {'; '.join(color_drifts)}")

    loop_diff = 0.0
    if check_loop_wrap and total_frames >= 2:
        loop_diff = compute_image_mean_abs_diff(
            extracted["start"], extracted["settled"], ffmpeg_bin=ffmpeg_bin, run_tool=run_tool
        )
        if loop_diff >= max_loop_diff:
            raise DemoMp4Error(f"FAIL-CLOSED: decoded loop_wrap_diff_mean={loop_diff:.4f} >= {max_loop_diff}")

    print(
        "Extracted keyframes: "
        + ", ".join(f"{lbl}={p.name} (stddev={s:.2f})" for lbl, p, s in results)
        + f" | loop_wrap_diff_mean={loop_diff:.4f}"
    )
    return results, loop_diff


def parse_signalstats_metadata(text: str) -> list[tuple[int, float, float]]:
    """Parse ffmpeg `signalstats,metadata=mode=print` lines into `(frame, ymin, yavg)` tuples."""
    samples: list[tuple[int, float, float]] = []
    cur_frame: int | None = None
    cur_ymin: float | None = None
    cur_yavg: float | None = None

    def flush() -> None:
        if cur_frame is not None and cur_ymin is not None and cur_yavg is not None:
            samples.append((cur_frame, cur_ymin, cur_yavg))

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if m := _FRAME_HEADER_RE.match(line):
            flush()
            cur_frame = int(m.group(1))
            cur_ymin = None
            cur_yavg = None
        elif m := _YMIN_RE.match(line):
            cur_ymin = float(m.group(1))
        elif m := _YAVG_RE.match(line):
            cur_yavg = float(m.group(1))
    flush()
    return samples


def find_luminance_flash_violations(
    samples: Sequence[tuple[int, float, float]],
    *,
    black_yavg_max: float = BLACK_FLASH_YAVG_MAX,
    black_ymin_max: float = BLACK_FLASH_YMIN_MAX,
    max_dip_frames: int = MAX_FLASH_DIP_FRAMES,
    dip_ratio: float = LUMINANCE_DIP_RATIO,
    min_dip_delta: float = MIN_LUMINANCE_DIP_DELTA,
) -> list[str]:
    """Fail closed on full-frame black flashes or short sudden luminance dips across the timeline."""
    violations: list[str] = []
    for frame, ymin, yavg in samples:
        if yavg < black_yavg_max and ymin <= black_ymin_max:
            violations.append(
                f"frame {frame}: black flash (YAVG={yavg:.2f} < {black_yavg_max}, YMIN={ymin:.2f})"
            )

    total = len(samples)
    reported_dip_frames: set[int] = set()
    for i in range(1, total - 1):
        before_yavg = samples[i - 1][2]
        cur_frame, _, cur_yavg = samples[i]
        if cur_yavg >= before_yavg - min_dip_delta:
            continue
        min_frame, min_yavg = cur_frame, cur_yavg
        end = min(total - 1, i + max_dip_frames)
        for j in range(i + 1, end + 1):
            after_frame, _, after_yavg = samples[j]
            if after_yavg < min_yavg:
                min_frame, min_yavg = after_frame, after_yavg
            floor = min(before_yavg, after_yavg)
            if (
                min_yavg < floor * dip_ratio
                and floor - min_yavg >= min_dip_delta
                and min_frame not in reported_dip_frames
            ):
                reported_dip_frames.add(min_frame)
                violations.append(
                    f"frame {min_frame}: sudden luminance dip (YAVG={min_yavg:.2f} vs neighbors "
                    f"{before_yavg:.2f}/{after_yavg:.2f})"
                )
                break
    return violations


def scan_mp4_luminance_flashes(
    mp4_path: Path,
    *,
    ffmpeg_bin: str = "ffmpeg",
    run_tool: ToolRunner = default_run_tool,
) -> dict[str, Any]:
    """Scan every decoded frame via `ffmpeg signalstats` for black flashes and sudden YAVG dips."""
    proc = run_tool(
        [
            ffmpeg_bin,
            "-hide_banner",
            "-v",
            "error",
            "-i",
            str(mp4_path),
            "-vf",
            "signalstats,metadata=mode=print:file=-",
            "-f",
            "null",
            "-",
        ]
    )
    if proc.returncode != 0:
        raise DemoMp4Error(
            f"ffmpeg signalstats scan failed (exit {proc.returncode}): {(proc.stderr or '').strip()[-1000:]}"
        )
    samples = parse_signalstats_metadata(proc.stdout or "")
    if not samples:
        raise DemoMp4Error(f"FAIL-CLOSED: ffmpeg signalstats returned zero frame samples for {mp4_path}")
    violations = find_luminance_flash_violations(samples)
    if violations:
        preview = "\n  - ".join(violations[:10])
        raise DemoMp4Error(
            f"FAIL-CLOSED: full-timeline luminance flash audit failed ({len(violations)} finding(s)):\n  - {preview}"
        )
    min_ymin = min(s[1] for s in samples)
    min_yavg = min(s[2] for s in samples)
    return {"frames": len(samples), "min_ymin": min_ymin, "min_yavg": min_yavg}


def audit_mp4(
    mp4_path: Path,
    *,
    keyframes_dir: Path | None = None,
    mid_frame_index: int | None = None,
    reference_frames: dict[str, Path] | None = None,
    exact_width: int | None = None,
    exact_height: int | None = None,
    min_width: int | None = None,
    min_height: int | None = None,
    check_loop_wrap: bool = True,
    check_luminance_flashes: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    ffprobe_bin: str = "ffprobe",
    passthrough_args: Sequence[str] = ("-fps_mode", "passthrough"),
    run_tool: ToolRunner = default_run_tool,
) -> dict[str, Any]:
    """Run ffprobe, MP4 faststart atom, resolution, full-timeline signalstats, and keyframe audits."""
    if not mp4_path.is_file():
        raise DemoMp4Error(f"MP4 file does not exist: {mp4_path}")
    size_bytes = mp4_path.stat().st_size
    moov_off, mdat_off = verify_faststart(mp4_path)
    video_stream, fmt = probe_video_stream(mp4_path, ffprobe_bin=ffprobe_bin, run_tool=run_tool)
    violations = validate_ffprobe_metadata(
        video_stream, size_bytes, exact_width=exact_width, exact_height=exact_height,
        min_width=min_width, min_height=min_height,
    )
    if violations:
        raise DemoMp4Error(f"FAIL-CLOSED: MP4 audit failed for {mp4_path}:\n  - " + "\n  - ".join(violations))

    luminance_scan: dict[str, Any] | None = None
    if check_luminance_flashes:
        luminance_scan = scan_mp4_luminance_flashes(
            mp4_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool
        )

    keyframe_results: list[tuple[str, Path, float]] = []
    loop_diff = 0.0
    if keyframes_dir is not None:
        total_frames = estimate_frame_count(video_stream, fmt)
        keyframe_results, loop_diff = audit_keyframes(
            mp4_path, keyframes_dir, total_frames, mid_frame_index=mid_frame_index,
            reference_frames=reference_frames, check_loop_wrap=check_loop_wrap,
            max_loop_diff=max_loop_diff, ffmpeg_bin=ffmpeg_bin, passthrough_args=passthrough_args,
            run_tool=run_tool,
        )

    level_val = video_stream.get("level")
    level_tag = f"@L{level_val / 10:.1f}" if isinstance(level_val, int) and not isinstance(level_val, bool) and level_val > 0 else ""
    scan_tag = (
        f" | signalstats {luminance_scan['frames']}f minYAVG={luminance_scan['min_yavg']:.1f}"
        if luminance_scan is not None
        else ""
    )
    print(
        f"Audit PASS: {mp4_path} | {video_stream.get('width')}x{video_stream.get('height')} | "
        f"{video_stream.get('codec_name')} {video_stream.get('profile')}{level_tag} | "
        f"{video_stream.get('pix_fmt')} | CFR {video_stream.get('avg_frame_rate')} | "
        f"BT.709 ({video_stream.get('color_space')}/{video_stream.get('color_range')}) | "
        f"faststart moov@{moov_off}<mdat@{mdat_off}{scan_tag} | "
        f"{size_bytes / (1024 * 1024):.2f} MiB ({size_bytes:,} bytes)"
    )
    return {
        "path": str(mp4_path),
        "size_bytes": size_bytes,
        "moov_offset": moov_off,
        "mdat_offset": mdat_off,
        "stream": video_stream,
        "loop_wrap_diff_mean": loop_diff,
        "luminance_scan": luminance_scan,
        "keyframes": [{"label": lbl, "path": str(p), "stddev": std} for lbl, p, std in keyframe_results],
    }
