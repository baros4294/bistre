#!/usr/bin/env python3
"""Encode and audit universally decodable full-range 1080p60 H.264 High@L4.2 MP4 walkthroughs.

Encodes at full visually lossless -crf 1 (High@L4.2, yuv420p, bt709/pc, 60/1 CFR, +faststart)
with no file-size cap. Default presets write MP4s and static hero PNG previews into
apps/bistre_app/build/demo_mp4/ for publishing to the orphan `assets` branch
(`demos/bistre-demo-desktop.png`, `demos/bistre-demo-mobile.png`, `demos/bistre-demo-60fps.mp4`,
and `demos/bistre-demo-mobile-60fps.mp4`).

Usage:
    python3 tools/assemble_demo_mp4.py --all
    python3 tools/assemble_demo_mp4.py --preset desktop
    python3 tools/assemble_demo_mp4.py --frames-dir <dir> --output <file.mp4>
    python3 tools/assemble_demo_mp4.py --audit-only <file.mp4> --keyframes-dir <dir>
"""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Sequence

if __package__:
    from . import _demo_mp4_audit as _audit
    from . import _demo_mp4_captions as _captions
else:
    import _demo_mp4_audit as _audit
    import _demo_mp4_captions as _captions

ALLOWED_PIX_FMTS = _audit.ALLOWED_PIX_FMTS
BLANK_STDDEV_THRESHOLD = _audit.BLANK_STDDEV_THRESHOLD
Image = _audit.Image
ImageChops = _audit.ImageChops
ImageStat = _audit.ImageStat
LOOP_WRAP_DIFF_MAX = _audit.LOOP_WRAP_DIFF_MAX
MAX_H264_LEVEL = _audit.MAX_H264_LEVEL
MAX_KEYFRAME_MEAN_RGB_DIFF = _audit.MAX_KEYFRAME_MEAN_RGB_DIFF
REQUIRED_STREAM_FIELDS = _audit.REQUIRED_STREAM_FIELDS
TARGET_FRAMERATE = _audit.TARGET_FRAMERATE
TARGET_FRAMERATE_STR = _audit.TARGET_FRAMERATE_STR
_decode_rgb24 = _audit._decode_rgb24
_rgb24_max_stddev = _audit._rgb24_max_stddev
audit_source_frames = _audit.audit_source_frames
compute_image_max_stddev = _audit.compute_image_max_stddev
compute_image_mean_abs_diff = _audit.compute_image_mean_abs_diff
estimate_frame_count = _audit.estimate_frame_count
keyframe_indices = _audit.keyframe_indices
parse_mp4_top_level_atoms = _audit.parse_mp4_top_level_atoms
validate_ffprobe_metadata = _audit.validate_ffprobe_metadata
verify_faststart = _audit.verify_faststart

ACTIVE_CAPTION_VERBS = _captions.ACTIVE_CAPTION_VERBS
BANNED_CAPTION_BUZZWORDS = _captions.BANNED_CAPTION_BUZZWORDS
DEFAULT_EN_L10N_CATALOG = _captions.DEFAULT_EN_L10N_CATALOG
DemoMp4Error = _captions.DemoMp4Error
EM_DASH = _captions.EM_DASH
ESCAPED_EM_DASH_TOKENS = _captions.ESCAPED_EM_DASH_TOKENS
EXPECTED_CAPTION_BAR_HEIGHT_DP = _captions.EXPECTED_CAPTION_BAR_HEIGHT_DP
MAX_CAPTION_CHARS = _captions.MAX_CAPTION_CHARS
MIN_CAPTION_DWELL_FRAMES = _captions.MIN_CAPTION_DWELL_FRAMES
OUTDATED_CAPTION_TERMS = _captions.OUTDATED_CAPTION_TERMS
THEME_SCENE_PLACEHOLDERS = _captions.THEME_SCENE_PLACEHOLDERS
_dedupe_consecutive = _captions._dedupe_consecutive
extract_demo_captions = _captions.extract_demo_captions
load_theme_l10n_labels = _captions.load_theme_l10n_labels
resolve_caption_template = _captions.resolve_caption_template
validate_caption_manifest = _captions.validate_caption_manifest
validate_caption_text = _captions.validate_caption_text
validate_demo_captions = _captions.validate_demo_captions

DEFAULT_CRF = 1
TARGET_PROFILE = "high"
TARGET_LEVEL = "4.2"
TARGET_PIX_FMT = "yuv420p"
TARGET_MAXRATE = "25M"
TARGET_BUFSIZE = "50M"
FULL_RANGE_SCALE_VF = "scale=in_range=full:out_color_matrix=bt709:out_range=full"

FRAME_PATTERN = re.compile(r"^frame_(\d{4})\.png$")
FPS_MODE_PATTERN = re.compile(r"(?:^|\s)-fps_mode(?:[:\s\[]|$)")


@dataclasses.dataclass(frozen=True)
class DemoPreset:
    name: str
    frames_dir: Path
    output_path: Path
    hero_png_path: Path
    hero_frame_frac: float
    exact_width: int | None = None
    exact_height: int | None = None
    min_width: int | None = None
    min_height: int | None = None


DESKTOP_PRESET = DemoPreset(
    name="desktop",
    frames_dir=Path("apps/bistre_app/build/demo_frames"),
    output_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-60fps.mp4"),
    hero_png_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-desktop.png"),
    hero_frame_frac=0.0,
    exact_width=1920,
    exact_height=1080,
)

MOBILE_PRESET = DemoPreset(
    name="mobile",
    frames_dir=Path("apps/bistre_app/build/demo_frames_mobile"),
    output_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile-60fps.mp4"),
    hero_png_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile.png"),
    hero_frame_frac=0.0,
    min_width=1080,
    min_height=1920,
)

PRESETS: dict[str, DemoPreset] = {
    DESKTOP_PRESET.name: DESKTOP_PRESET,
    MOBILE_PRESET.name: MOBILE_PRESET,
    "desktop-1080p": DESKTOP_PRESET,
    "mobile-1080x2340": MOBILE_PRESET,
    "mobile-1080x1920": MOBILE_PRESET,
}


def _run_tool(
    cmd: Sequence[str], *, binary_stdout: bool = False
) -> subprocess.CompletedProcess[Any]:
    return _audit._default_run_tool(cmd, binary_stdout=binary_stdout)


def detect_fps_mode_support(ffmpeg_bin: str = "ffmpeg") -> bool:
    """Return True if ffmpeg supports -fps_mode cfr, or False to fall back to -vsync cfr."""
    proc = _run_tool([ffmpeg_bin, "-hide_banner", "-h", "long"])
    combined = f"{proc.stdout or ''}\n{proc.stderr or ''}"
    return bool(FPS_MODE_PATTERN.search(combined))


def cfr_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "cfr"] if supports_fps_mode else ["-vsync", "cfr"]


def passthrough_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "passthrough"] if supports_fps_mode else ["-vsync", "0"]


def discover_frame_sequence(frames_dir: Path) -> tuple[int, int]:
    """Validate a contiguous frame_%04d.png sequence and return (start_number, frame_count)."""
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
    """Build the full-range 60 fps H.264 High@L4.2 MP4 ffmpeg encode command."""
    if crf < 1:
        raise DemoMp4Error(
            f"CRF must be >= 1 for universally decodable H.264 High@L4.2 (got {crf})"
        )
    input_pattern = str(frames_dir / "frame_%04d.png")
    return [
        ffmpeg_bin,
        "-hide_banner",
        "-y",
        "-framerate",
        str(TARGET_FRAMERATE),
        "-start_number",
        str(start_number),
        "-i",
        input_pattern,
        "-c:v",
        "libx264",
        "-profile:v",
        TARGET_PROFILE,
        "-level:v",
        TARGET_LEVEL,
        "-pix_fmt",
        TARGET_PIX_FMT,
        "-vf",
        FULL_RANGE_SCALE_VF,
        "-colorspace",
        "bt709",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-color_range",
        "pc",
        *cfr_flags(supports_fps_mode),
        "-r",
        str(TARGET_FRAMERATE),
        "-preset",
        "medium",
        "-crf",
        str(crf),
        "-maxrate",
        TARGET_MAXRATE,
        "-bufsize",
        TARGET_BUFSIZE,
        "-movflags",
        "+faststart",
        str(output_path),
    ]


def probe_video_stream(
    mp4_path: Path, ffprobe_bin: str = "ffprobe"
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run ffprobe JSON inspection and return (video_stream, format_dict)."""
    return _audit.probe_video_stream(
        mp4_path, ffprobe_bin=ffprobe_bin, run_tool=_run_tool
    )


def extract_and_audit_keyframes(
    mp4_path: Path,
    keyframes_dir: Path,
    total_frames: int,
    *,
    source_frames_dir: Path | None = None,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    supports_fps_mode: bool | None = None,
) -> tuple[list[tuple[str, Path, float]], float]:
    """Extract start, mid-transition, and settled PNG keyframes and audit them."""
    if supports_fps_mode is None:
        supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)
    start_num = 0
    if source_frames_dir is not None and source_frames_dir.is_dir():
        start_num, _ = discover_frame_sequence(source_frames_dir)
    return _audit.extract_and_audit_keyframes(
        mp4_path,
        keyframes_dir,
        total_frames,
        source_frames_dir=source_frames_dir,
        source_start_number=start_num,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        ffmpeg_bin=ffmpeg_bin,
        passthrough_args=passthrough_flags(supports_fps_mode),
        run_tool=_run_tool,
    )


def audit_mp4(
    mp4_path: Path,
    *,
    keyframes_dir: Path | None = None,
    source_frames_dir: Path | None = None,
    exact_width: int | None = None,
    exact_height: int | None = None,
    min_width: int | None = None,
    min_height: int | None = None,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    ffprobe_bin: str = "ffprobe",
) -> dict[str, Any]:
    """Run ffprobe, MP4 faststart atom, resolution, and keyframe audits."""
    start_num = 0
    passthrough_args: Sequence[str] = ("-fps_mode", "passthrough")
    if keyframes_dir is not None:
        supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)
        passthrough_args = passthrough_flags(supports_fps_mode)
        if source_frames_dir is not None and source_frames_dir.is_dir():
            start_num, _ = discover_frame_sequence(source_frames_dir)
    return _audit.audit_mp4(
        mp4_path,
        keyframes_dir=keyframes_dir,
        source_frames_dir=source_frames_dir,
        source_start_number=start_num,
        exact_width=exact_width,
        exact_height=exact_height,
        min_width=min_width,
        min_height=min_height,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        ffmpeg_bin=ffmpeg_bin,
        ffprobe_bin=ffprobe_bin,
        passthrough_args=passthrough_args,
        run_tool=_run_tool,
    )


def write_hero_png(
    frames_dir: Path,
    hero_png_path: Path,
    *,
    start_number: int,
    frame_count: int,
    frame_frac: float = 0.0,
    ffmpeg_bin: str = "ffmpeg",
) -> Path:
    """Copy a deterministic source PNG frame as the static README hero preview."""
    clamped_frac = max(0.0, min(1.0, frame_frac))
    offset = min(frame_count - 1, max(0, int(round((frame_count - 1) * clamped_frac))))
    src_path = frames_dir / f"frame_{start_number + offset:04d}.png"
    stddev = compute_image_max_stddev(
        src_path, ffmpeg_bin=ffmpeg_bin, run_tool=_run_tool
    )
    if stddev < BLANK_STDDEV_THRESHOLD:
        raise DemoMp4Error(
            f"FAIL-CLOSED: hero frame {src_path.name} is blank (stddev={stddev:.2f})"
        )
    hero_png_path.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src_path, hero_png_path)
    size_kb = hero_png_path.stat().st_size / 1024.0
    print(
        f"Wrote hero PNG {hero_png_path} from {src_path.name} "
        f"({size_kb:.1f} KiB, stddev={stddev:.2f})"
    )
    return hero_png_path


def encode_mp4(
    frames_dir: Path,
    output_path: Path,
    *,
    crf: int = DEFAULT_CRF,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    hero_png_path: Path | None = None,
    hero_frame_frac: float = 0.0,
    ffmpeg_bin: str = "ffmpeg",
) -> tuple[int, int]:
    """Audit source frames and encode frame_%04d.png to full-range H.264 High@L4.2 MP4."""
    start_num, frame_count = discover_frame_sequence(frames_dir)
    source_audit = audit_source_frames(
        frames_dir,
        start_number=start_num,
        frame_count=frame_count,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        ffmpeg_bin=ffmpeg_bin,
        run_tool=_run_tool,
    )
    supports_fps_mode = detect_fps_mode_support(ffmpeg_bin)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    mode_flag = "-fps_mode cfr" if supports_fps_mode else "-vsync cfr"

    cmd = build_encode_command(
        frames_dir,
        output_path,
        crf=crf,
        supports_fps_mode=supports_fps_mode,
        start_number=start_num,
        ffmpeg_bin=ffmpeg_bin,
    )
    print(
        f"Encoding {frame_count} frames from {frames_dir} "
        f"(High@L{TARGET_LEVEL} {TARGET_PIX_FMT} bt709 full-range CRF {crf}, {mode_flag}, "
        f"blank_frames={source_audit['blank_frames']}, "
        f"loop_wrap_diff_mean={source_audit['loop_wrap_diff_mean']:.4f})..."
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
    print(
        f"Wrote {output_path} ({size_mib:.2f} MiB, {size_bytes:,} bytes, "
        f"High@L{TARGET_LEVEL} CRF {crf})"
    )
    if hero_png_path is not None:
        write_hero_png(
            frames_dir,
            hero_png_path,
            start_number=start_num,
            frame_count=frame_count,
            frame_frac=hero_frame_frac,
            ffmpeg_bin=ffmpeg_bin,
        )
    return crf, size_bytes


def run_preset(
    preset: DemoPreset,
    *,
    keyframes_root: Path | None,
    check_loop_wrap: bool,
    max_loop_diff: float,
    ffmpeg_bin: str,
    ffprobe_bin: str,
) -> dict[str, Any]:
    """Encode at CRF 1, generate a hero PNG, and fail-closed audit a desktop or mobile preset."""
    print(
        f"\n=== Assembling {preset.name} full-range High@L4.2 1080p60 MP4 (CRF {DEFAULT_CRF}) ==="
    )
    encode_mp4(
        preset.frames_dir,
        preset.output_path,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        hero_png_path=preset.hero_png_path,
        hero_frame_frac=preset.hero_frame_frac,
        ffmpeg_bin=ffmpeg_bin,
    )
    ctx: contextlib.AbstractContextManager[Any]
    if keyframes_root is not None:
        ctx = contextlib.nullcontext(keyframes_root / preset.name)
    else:
        ctx = tempfile.TemporaryDirectory(prefix=f"bistre_{preset.name}_kf_")

    with ctx as kf_dir:
        return audit_mp4(
            preset.output_path,
            keyframes_dir=Path(kf_dir),
            source_frames_dir=preset.frames_dir,
            exact_width=preset.exact_width,
            exact_height=preset.exact_height,
            min_width=preset.min_width,
            min_height=preset.min_height,
            check_loop_wrap=check_loop_wrap,
            max_loop_diff=max_loop_diff,
            ffmpeg_bin=ffmpeg_bin,
            ffprobe_bin=ffprobe_bin,
        )


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Encode at CRF 1 and audit universally decodable full-range 1080p60 H.264 High@L4.2 "
            "MP4 walkthroughs and static hero PNG previews under apps/bistre_app/build/demo_mp4/. "
            "Publish assembled assets to the orphan `assets` branch "
            "(demos/bistre-demo-desktop.png, demos/bistre-demo-mobile.png, "
            "demos/bistre-demo-60fps.mp4, and demos/bistre-demo-mobile-60fps.mp4) to keep `main` "
            "lightweight."
        )
    )
    parser.add_argument(
        "--all",
        action="store_true",
        help="Encode, audit, and generate hero PNGs for both desktop and mobile presets.",
    )
    parser.add_argument(
        "--preset",
        choices=tuple(PRESETS.keys()),
        default=None,
        help="Run a single named preset (desktop or mobile).",
    )
    parser.add_argument(
        "--frames-dir",
        type=Path,
        default=DESKTOP_PRESET.frames_dir,
        help="Directory containing contiguous frame_%%04d.png files.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DESKTOP_PRESET.output_path,
        help="Destination MP4 file path.",
    )
    parser.add_argument(
        "--hero-png",
        type=Path,
        default=None,
        help="Optional output path for a deterministic static hero PNG preview.",
    )
    parser.add_argument(
        "--hero-frame-frac",
        type=float,
        default=0.0,
        help="Normalized frame position in [0.0, 1.0] for the static hero PNG (default: 0.0).",
    )
    parser.add_argument(
        "--audit-only",
        type=Path,
        default=None,
        help="Skip encoding and audit an existing MP4 file.",
    )
    parser.add_argument(
        "--keyframes-dir",
        type=Path,
        default=None,
        help="Extract start, mid-transition, and settled PNG keyframes and check for blank frames.",
    )
    parser.add_argument("--exact-width", type=int, default=None)
    parser.add_argument("--exact-height", type=int, default=None)
    parser.add_argument("--min-width", type=int, default=None)
    parser.add_argument("--min-height", type=int, default=None)
    parser.add_argument(
        "--max-loop-diff",
        type=float,
        default=LOOP_WRAP_DIFF_MAX,
        help=f"Maximum mean RGB diff between first and last frames (default: {LOOP_WRAP_DIFF_MAX}).",
    )
    parser.add_argument(
        "--skip-loop-check",
        action="store_true",
        help="Disable first/last loop wrap continuity check for non-looping captures.",
    )
    parser.add_argument("--ffmpeg", default="ffmpeg", help="Path to ffmpeg executable.")
    parser.add_argument("--ffprobe", default="ffprobe", help="Path to ffprobe executable.")
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    check_loop = not args.skip_loop_check
    try:
        if args.all:
            for preset in (DESKTOP_PRESET, MOBILE_PRESET):
                run_preset(
                    preset,
                    keyframes_root=args.keyframes_dir,
                    check_loop_wrap=check_loop,
                    max_loop_diff=args.max_loop_diff,
                    ffmpeg_bin=args.ffmpeg,
                    ffprobe_bin=args.ffprobe,
                )
            return 0

        if args.preset is not None:
            preset = PRESETS[args.preset]
            if args.audit_only is not None:
                audit_mp4(
                    args.audit_only,
                    keyframes_dir=args.keyframes_dir,
                    exact_width=preset.exact_width,
                    exact_height=preset.exact_height,
                    min_width=preset.min_width,
                    min_height=preset.min_height,
                    check_loop_wrap=check_loop,
                    max_loop_diff=args.max_loop_diff,
                    ffmpeg_bin=args.ffmpeg,
                    ffprobe_bin=args.ffprobe,
                )
                return 0
            run_preset(
                preset,
                keyframes_root=args.keyframes_dir,
                check_loop_wrap=check_loop,
                max_loop_diff=args.max_loop_diff,
                ffmpeg_bin=args.ffmpeg,
                ffprobe_bin=args.ffprobe,
            )
            return 0

        if args.audit_only is None:
            encode_mp4(
                args.frames_dir,
                args.output,
                check_loop_wrap=check_loop,
                max_loop_diff=args.max_loop_diff,
                hero_png_path=args.hero_png,
                hero_frame_frac=args.hero_frame_frac,
                ffmpeg_bin=args.ffmpeg,
            )

        target_mp4 = args.audit_only if args.audit_only is not None else args.output
        source_dir = None if args.audit_only is not None else args.frames_dir
        audit_mp4(
            target_mp4,
            keyframes_dir=args.keyframes_dir,
            source_frames_dir=source_dir,
            exact_width=args.exact_width,
            exact_height=args.exact_height,
            min_width=args.min_width,
            min_height=args.min_height,
            check_loop_wrap=check_loop,
            max_loop_diff=args.max_loop_diff,
            ffmpeg_bin=args.ffmpeg,
            ffprobe_bin=args.ffprobe,
        )
        return 0
    except DemoMp4Error as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


__all__ = [
    "ACTIVE_CAPTION_VERBS",
    "ALLOWED_PIX_FMTS",
    "BANNED_CAPTION_BUZZWORDS",
    "BLANK_STDDEV_THRESHOLD",
    "DEFAULT_CRF",
    "DEFAULT_EN_L10N_CATALOG",
    "DESKTOP_PRESET",
    "DemoMp4Error",
    "DemoPreset",
    "EM_DASH",
    "ESCAPED_EM_DASH_TOKENS",
    "EXPECTED_CAPTION_BAR_HEIGHT_DP",
    "FPS_MODE_PATTERN",
    "FRAME_PATTERN",
    "FULL_RANGE_SCALE_VF",
    "Image",
    "ImageChops",
    "ImageStat",
    "LOOP_WRAP_DIFF_MAX",
    "MAX_CAPTION_CHARS",
    "MAX_H264_LEVEL",
    "MAX_KEYFRAME_MEAN_RGB_DIFF",
    "MIN_CAPTION_DWELL_FRAMES",
    "MOBILE_PRESET",
    "OUTDATED_CAPTION_TERMS",
    "PRESETS",
    "REQUIRED_STREAM_FIELDS",
    "TARGET_BUFSIZE",
    "TARGET_FRAMERATE",
    "TARGET_FRAMERATE_STR",
    "TARGET_LEVEL",
    "TARGET_MAXRATE",
    "TARGET_PIX_FMT",
    "TARGET_PROFILE",
    "THEME_SCENE_PLACEHOLDERS",
    "audit_mp4",
    "audit_source_frames",
    "build_encode_command",
    "cfr_flags",
    "compute_image_max_stddev",
    "compute_image_mean_abs_diff",
    "detect_fps_mode_support",
    "discover_frame_sequence",
    "encode_mp4",
    "estimate_frame_count",
    "extract_and_audit_keyframes",
    "extract_demo_captions",
    "keyframe_indices",
    "load_theme_l10n_labels",
    "main",
    "parse_args",
    "parse_mp4_top_level_atoms",
    "passthrough_flags",
    "probe_video_stream",
    "resolve_caption_template",
    "run_preset",
    "validate_caption_manifest",
    "validate_caption_text",
    "validate_demo_captions",
    "validate_ffprobe_metadata",
    "verify_faststart",
    "write_hero_png",
]


if __name__ == "__main__":
    raise SystemExit(main())
