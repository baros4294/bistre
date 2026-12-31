#!/usr/bin/env python3
"""Audit and stage full-range 1080p60 H.264 High@L4.2 MP4 walkthroughs and hero PNGs.

Direct raw-RGBA streaming captures under `apps/bistre_app/build/demo_mp4/<preset>/`
are validated (`captions.json`, `ffprobe` High@L4.2 `bt709/pc` `60/1 CFR`, `faststart`,
keyframe RGB fidelity against `frame_{first,mid,last}.png`, and loop-wrap continuity)
and staged into `apps/bistre_app/build/demo_mp4/` for publishing to the orphan `assets`
branch. Standalone MP4s can also be audited via `--audit-only <file.mp4>`.

Usage:
    python3 tools/assemble_demo_mp4.py --all --audit-only
    python3 tools/assemble_demo_mp4.py --desktop --audit-only
    python3 tools/assemble_demo_mp4.py --mobile --audit-only
    python3 tools/assemble_demo_mp4.py --preset desktop --audit-only
    python3 tools/assemble_demo_mp4.py --audit-only <file.mp4> --keyframes-dir <dir>
"""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import functools
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Sequence

if __package__:
    from . import _demo_mp4_audit as _audit
else:
    import _demo_mp4_audit as _audit

DemoMp4Error = _audit.DemoMp4Error

FULL_RANGE_SCALE_VF = (
    "scale=in_range=full:out_color_matrix=bt709:out_range=full,"
    "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=full"
)
AUDIT_PRESET_SENTINEL = "__AUDIT_PRESET__"
FPS_MODE_PATTERN = re.compile(r"(?:^|\s)-fps_mode(?:[:\s\[]|$)")


@dataclasses.dataclass(frozen=True)
class DemoPreset:
    name: str
    direct_dir: Path
    output_path: Path
    hero_png_path: Path
    exact_width: int | None = None
    exact_height: int | None = None
    min_width: int | None = None
    min_height: int | None = None


DESKTOP_PRESET = DemoPreset(
    name="desktop",
    direct_dir=Path("apps/bistre_app/build/demo_mp4/desktop"),
    output_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-60fps.mp4"),
    hero_png_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-desktop.png"),
    exact_width=1920,
    exact_height=1080,
)

MOBILE_PRESET = DemoPreset(
    name="mobile",
    direct_dir=Path("apps/bistre_app/build/demo_mp4/mobile"),
    output_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile-60fps.mp4"),
    hero_png_path=Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile.png"),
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
    return _audit.default_run_tool(cmd, binary_stdout=binary_stdout)


@functools.lru_cache(maxsize=4)
def detect_fps_mode_support(ffmpeg_bin: str = "ffmpeg") -> bool:
    """Return True if ffmpeg supports -fps_mode cfr, or False to fall back to -vsync cfr."""
    proc = _run_tool([ffmpeg_bin, "-hide_banner", "-h", "long"])
    return bool(FPS_MODE_PATTERN.search(f"{proc.stdout or ''}\n{proc.stderr or ''}"))


def cfr_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "cfr"] if supports_fps_mode else ["-vsync", "cfr"]


def passthrough_flags(supports_fps_mode: bool) -> list[str]:
    return ["-fps_mode", "passthrough"] if supports_fps_mode else ["-vsync", "0"]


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
    max_loop_diff: float = _audit.LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
    ffprobe_bin: str = "ffprobe",
) -> dict[str, Any]:
    """Run ffprobe, MP4 faststart atom, resolution, and keyframe audits."""
    passthrough_args: Sequence[str] = (
        passthrough_flags(detect_fps_mode_support(ffmpeg_bin))
        if keyframes_dir is not None
        else ("-fps_mode", "passthrough")
    )
    return _audit.audit_mp4(
        mp4_path,
        keyframes_dir=keyframes_dir,
        mid_frame_index=mid_frame_index,
        reference_frames=reference_frames,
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


def write_hero_png_from_file(
    src_path: Path, hero_png_path: Path, *, ffmpeg_bin: str = "ffmpeg"
) -> Path:
    """Validate and copy a single PNG frame as the static README hero preview."""
    if not src_path.is_file():
        raise DemoMp4Error(f"Hero source PNG does not exist: {src_path}")
    stddev = _audit.compute_image_max_stddev(src_path, ffmpeg_bin=ffmpeg_bin, run_tool=_run_tool)
    if stddev < _audit.BLANK_STDDEV_THRESHOLD:
        raise DemoMp4Error(f"FAIL-CLOSED: hero frame {src_path.name} is blank (stddev={stddev:.2f})")
    hero_png_path.parent.mkdir(parents=True, exist_ok=True)
    if src_path.resolve() != hero_png_path.resolve():
        shutil.copyfile(src_path, hero_png_path)
    print(
        f"Wrote hero PNG {hero_png_path} from {src_path.name} "
        f"({hero_png_path.stat().st_size / 1024:.1f} KiB, stddev={stddev:.2f})"
    )
    return hero_png_path


def audit_direct_preset(
    preset: DemoPreset,
    *,
    keyframes_root: Path | None,
    check_loop_wrap: bool,
    max_loop_diff: float,
    ffmpeg_bin: str,
    ffprobe_bin: str,
) -> dict[str, Any]:
    """Audit direct raw-RGBA piped preset artifacts and stage final MP4 and hero PNG."""
    direct_mp4 = preset.direct_dir / preset.output_path.name
    if not direct_mp4.is_file():
        raise DemoMp4Error(f"Direct-piped MP4 not found for {preset.name}: {direct_mp4}")

    manifest_path = preset.direct_dir / "captions.json"
    if not manifest_path.is_file():
        raise DemoMp4Error(f"Direct-piped captions.json not found for {preset.name}: {manifest_path}")

    first_png = preset.direct_dir / "frame_first.png"
    last_png = preset.direct_dir / "frame_last.png"
    mid_png = preset.direct_dir / "frame_mid.png"
    if not first_png.is_file() or not last_png.is_file():
        raise DemoMp4Error(
            f"Direct-piped audit PNGs missing in {preset.direct_dir} (require frame_first.png and frame_last.png)"
        )

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise DemoMp4Error(f"Failed to parse {manifest_path}: {exc}") from exc

    raw_mid = manifest.get("mid_frame_index")
    mid_frame_index = raw_mid if isinstance(raw_mid, int) and not isinstance(raw_mid, bool) else None

    print(f"\n=== Auditing direct raw-RGBA {preset.name} High@L4.2 1080p60 MP4 ===")
    preset.output_path.parent.mkdir(parents=True, exist_ok=True)
    if direct_mp4.resolve() != preset.output_path.resolve():
        shutil.copyfile(direct_mp4, preset.output_path)
    write_hero_png_from_file(first_png, preset.hero_png_path, ffmpeg_bin=ffmpeg_bin)

    reference_frames: dict[str, Path] = {"start": first_png, "settled": last_png}
    if mid_png.is_file():
        reference_frames["mid"] = mid_png

    ctx: contextlib.AbstractContextManager[Any] = (
        contextlib.nullcontext(keyframes_root / preset.name)
        if keyframes_root is not None
        else tempfile.TemporaryDirectory(prefix=f"bistre_{preset.name}_kf_")
    )
    with ctx as kf_dir:
        report = audit_mp4(
            preset.output_path,
            keyframes_dir=Path(kf_dir),
            mid_frame_index=mid_frame_index,
            reference_frames=reference_frames,
            exact_width=preset.exact_width,
            exact_height=preset.exact_height,
            min_width=preset.min_width,
            min_height=preset.min_height,
            check_loop_wrap=check_loop_wrap,
            max_loop_diff=max_loop_diff,
            ffmpeg_bin=ffmpeg_bin,
            ffprobe_bin=ffprobe_bin,
        )

    probed_frames = _audit.estimate_frame_count(report["stream"], {})
    violations = _audit.validate_caption_manifest(
        manifest_path, expected_frame_count=probed_frames
    )
    if violations:
        raise DemoMp4Error(
            "FAIL-CLOSED: demo caption manifest audit failed:\n  - "
            + "\n  - ".join(violations)
        )
    return report


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit and stage direct raw-RGBA 1080p60 H.264 High@L4.2 MP4 walkthroughs and hero PNGs."
    )
    parser.add_argument("--all", action="store_true", help="Audit both desktop and mobile presets.")
    parser.add_argument("--desktop", action="store_true", help="Audit the desktop preset.")
    parser.add_argument("--mobile", action="store_true", help="Audit the mobile preset.")
    parser.add_argument("--preset", choices=tuple(PRESETS.keys()), default=None, help="Audit a named preset.")
    parser.add_argument(
        "--audit-only",
        nargs="?",
        const=AUDIT_PRESET_SENTINEL,
        default=None,
        help="Audit direct-piped preset output (with --all/--desktop/--mobile/--preset) or an explicit MP4 path.",
    )
    parser.add_argument("--keyframes-dir", type=Path, default=None, help="Extract start, mid, and settled PNG keyframes.")
    parser.add_argument("--exact-width", type=int, default=None)
    parser.add_argument("--exact-height", type=int, default=None)
    parser.add_argument("--min-width", type=int, default=None)
    parser.add_argument("--min-height", type=int, default=None)
    parser.add_argument("--max-loop-diff", type=float, default=_audit.LOOP_WRAP_DIFF_MAX, help="Max first/last mean RGB diff.")
    parser.add_argument("--skip-loop-check", action="store_true", help="Disable first/last loop wrap check.")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="Path to ffmpeg executable.")
    parser.add_argument("--ffprobe", default="ffprobe", help="Path to ffprobe executable.")
    return parser.parse_args(argv)


def _selected_presets(args: argparse.Namespace) -> list[DemoPreset]:
    if args.all:
        return [DESKTOP_PRESET, MOBILE_PRESET]
    selected: list[DemoPreset] = []
    if args.desktop:
        selected.append(DESKTOP_PRESET)
    if args.mobile:
        selected.append(MOBILE_PRESET)
    if args.preset is not None:
        preset = PRESETS[args.preset]
        if preset not in selected:
            selected.append(preset)
    return selected


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    check_loop = not args.skip_loop_check
    audit_path = (
        Path(args.audit_only)
        if args.audit_only is not None and args.audit_only != AUDIT_PRESET_SENTINEL
        else None
    )
    try:
        presets = _selected_presets(args)
        if presets:
            if audit_path is not None and len(presets) == 1:
                preset = presets[0]
                audit_mp4(
                    audit_path, keyframes_dir=args.keyframes_dir,
                    exact_width=preset.exact_width, exact_height=preset.exact_height,
                    min_width=preset.min_width, min_height=preset.min_height,
                    check_loop_wrap=check_loop, max_loop_diff=args.max_loop_diff,
                    ffmpeg_bin=args.ffmpeg, ffprobe_bin=args.ffprobe,
                )
                return 0
            for preset in presets:
                audit_direct_preset(
                    preset, keyframes_root=args.keyframes_dir, check_loop_wrap=check_loop,
                    max_loop_diff=args.max_loop_diff, ffmpeg_bin=args.ffmpeg, ffprobe_bin=args.ffprobe,
                )
            return 0

        if audit_path is None:
            raise DemoMp4Error(
                "Specify --all, --desktop, --mobile, --preset <name>, or --audit-only <file.mp4>."
            )
        audit_mp4(
            audit_path, keyframes_dir=args.keyframes_dir,
            exact_width=args.exact_width, exact_height=args.exact_height,
            min_width=args.min_width, min_height=args.min_height,
            check_loop_wrap=check_loop, max_loop_diff=args.max_loop_diff,
            ffmpeg_bin=args.ffmpeg, ffprobe_bin=args.ffprobe,
        )
        return 0
    except DemoMp4Error as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
