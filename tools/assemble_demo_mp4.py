#!/usr/bin/env python3
"""Encode and audit universally decodable full-range 1080p60 H.264 High@L4.2 MP4 walkthroughs.

Always encodes at full visually lossless -crf 1 (High@L4.2, yuv420p, bt709/pc, 60/1 CFR, +faststart)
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
import dataclasses
import json
import math
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Mapping, Sequence

try:
    from PIL import Image, ImageChops, ImageStat
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageChops = None  # type: ignore[assignment]
    ImageStat = None  # type: ignore[assignment]

DEFAULT_CRF = 1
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
FULL_RANGE_SCALE_VF = "scale=in_range=full:out_color_matrix=bt709:out_range=full"

FRAME_PATTERN = re.compile(r"^frame_(\d{4})\.png$")
FPS_MODE_PATTERN = re.compile(r"(?:^|\s)-fps_mode(?:[:\s\[]|$)")

EM_DASH = chr(0x2014)
ESCAPED_EM_DASH_TOKENS = ("\\" + "u2014", "\\" + "u{2014}")
MAX_CAPTION_CHARS = 54
EXPECTED_CAPTION_BAR_HEIGHT_DP = 36.0
MIN_CAPTION_DWELL_FRAMES = 30

BANNED_CAPTION_BUZZWORDS: tuple[str, ...] = (
    "me-too",
    "me too",
    "parity",
    "breakthrough",
    "editorial",
    "polish",
    "craftsmanship",
    "elevate",
    "delight",
    "seamless",
    "magic",
    "bespoke",
    "soulful",
    "world-class",
    "cutting-edge",
    "next-gen",
    "game-changer",
    "masterpiece",
    "thin glass",
)

OUTDATED_CAPTION_TERMS: tuple[str, ...] = (
    "warm sepia",
    "warm dark",
    "warm paper",
    "warm charcoal",
    "runs, tools",
)

THEME_SCENE_PLACEHOLDERS: dict[str, tuple[str, ...]] = {
    "settings_appearance": ("{dayTheme}", "{nightTheme}"),
    "dark_chat": ("{nightTheme}",),
}

DEFAULT_EN_L10N_CATALOG = (
    Path(__file__).resolve().parent.parent
    / "l10n"
    / "catalog"
    / "en.bistre-l10n.json"
)

ACTIVE_CAPTION_VERBS = frozenset(
    {
        "adjust",
        "browse",
        "compare",
        "configure",
        "create",
        "edit",
        "export",
        "filter",
        "find",
        "follow",
        "inspect",
        "jump",
        "navigate",
        "open",
        "pick",
        "read",
        "review",
        "run",
        "search",
        "select",
        "send",
        "speak",
        "start",
        "switch",
        "talk",
        "toggle",
        "track",
        "type",
        "view",
        "write",
    }
)

_CAPTION_LIST_RE = re.compile(
    r"const\s+List<DemoCaptionCue>\s+(kDesktopDemoCaptions|kMobileDemoCaptions)\s*="
    r"\s*<DemoCaptionCue>\[(.*?)\];",
    re.DOTALL,
)
_CAPTION_CUE_RE = re.compile(
    r"DemoCaptionCue\(\s*'([^']+)'\s*,\s*'([^']*)'\s*,?\s*\)",
    re.DOTALL,
)
_SHOW_CUE_RE = re.compile(
    r"_showCaptionCue\(\s*rec\s*,\s*cap\s*,\s*(kDesktopDemoCaptions|kMobileDemoCaptions)\s*,\s*'([^']+)'\s*,?\s*\)",
    re.DOTALL,
)
_CAPTION_BAR_HEIGHT_RE = re.compile(
    r"const\s+double\s+kDemoCaptionBarHeight\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*;"
)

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


class DemoMp4Error(RuntimeError):
    """Raised when encoding, MP4 box parsing, ffprobe audit, or frame audit fails."""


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
    """Build the universally decodable full-range 60 fps H.264 High@L4.2 MP4 ffmpeg command."""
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
        "slow",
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


def compute_image_max_stddev(image_path: Path, ffmpeg_bin: str = "ffmpeg") -> float:
    """Return max RGB channel stddev using Pillow when available, or ffmpeg raw RGB24 fallback."""
    if Image is not None and ImageStat is not None:
        with Image.open(image_path) as img:
            return float(max(ImageStat.Stat(img.convert("RGB")).stddev))
    return _rgb24_max_stddev(_decode_rgb24(image_path, ffmpeg_bin=ffmpeg_bin))


def compute_image_mean_abs_diff(
    first_path: Path, second_path: Path, ffmpeg_bin: str = "ffmpeg"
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

    raw_a = _decode_rgb24(first_path, ffmpeg_bin=ffmpeg_bin)
    raw_b = _decode_rgb24(second_path, ffmpeg_bin=ffmpeg_bin)
    if len(raw_a) != len(raw_b) or not raw_a:
        raise DemoMp4Error(
            f"Loop wrap raw RGB length mismatch: {len(raw_a)} vs {len(raw_b)}"
        )
    return sum(abs(a - b) for a, b in zip(raw_a, raw_b)) / len(raw_a)


def _dedupe_consecutive(items: Sequence[str]) -> list[str]:
    out: list[str] = []
    for item in items:
        if not out or out[-1] != item:
            out.append(item)
    return out


def extract_demo_captions(
    dart_source: str,
) -> tuple[dict[str, list[tuple[str, str]]], dict[str, list[str]]]:
    """Parse desktop/mobile DemoCaptionCue lists and invoked _showCaptionCue order from demo_capture.dart."""
    declared: dict[str, list[tuple[str, str]]] = {}
    for list_name, body in _CAPTION_LIST_RE.findall(dart_source):
        cues = [(m.group(1), m.group(2)) for m in _CAPTION_CUE_RE.finditer(body)]
        declared[list_name] = cues

    invoked: dict[str, list[str]] = {
        "kDesktopDemoCaptions": [],
        "kMobileDemoCaptions": [],
    }
    for list_name, scene_id in _SHOW_CUE_RE.findall(dart_source):
        invoked[list_name].append(scene_id)
    return declared, invoked


def load_theme_l10n_labels(catalog_path: Path) -> dict[str, str]:
    """Load English theme display names (`dayTheme`, `nightTheme`) from the app l10n catalog."""
    payload = json.loads(catalog_path.read_text(encoding="utf-8"))
    entries = payload.get("entries", payload)
    if not isinstance(entries, dict):
        raise DemoMp4Error(f"{catalog_path}: unexpected l10n catalog structure")

    def _msg(key: str) -> str:
        entry = entries.get(key)
        if not isinstance(entry, dict) or not isinstance(entry.get("message"), str):
            raise DemoMp4Error(f"{catalog_path}: missing string message for {key!r}")
        value = entry["message"].strip()
        if not value:
            raise DemoMp4Error(f"{catalog_path}: empty message for {key!r}")
        return value

    return {
        "dayTheme": _msg("shell.theme.day"),
        "nightTheme": _msg("shell.theme.night"),
    }


def resolve_caption_template(
    text: str, theme_labels: Mapping[str, str] | None = None
) -> str:
    """Resolve `{dayTheme}` and `{nightTheme}` placeholders using app l10n labels."""
    if not theme_labels:
        return text
    resolved = text
    for key, value in theme_labels.items():
        resolved = resolved.replace("{" + key + "}", value)
    return resolved


def validate_caption_text(
    text: str, *, label: str = "caption"
) -> list[str]:
    """Validate a single demo subtitle against technical writing, em-dash, and buzzword rules."""
    violations: list[str] = []
    stripped = text.strip()
    if not stripped:
        return [f"{label}: caption text is empty"]
    if stripped != text or "\n" in text or "\r" in text:
        violations.append(f"{label}: caption must be single-line without outer whitespace")
    if "{" in stripped or "}" in stripped:
        violations.append(f"{label}: unresolved template placeholder in {stripped!r}")
    if len(stripped) > MAX_CAPTION_CHARS:
        violations.append(
            f"{label}: length {len(stripped)} exceeds {MAX_CAPTION_CHARS}-char 36 dp bar budget ({stripped!r})"
        )
    if EM_DASH in stripped or any(tok in stripped for tok in ESCAPED_EM_DASH_TOKENS):
        violations.append(f"{label}: forbidden U+2014 em dash in {stripped!r}")

    lower = stripped.lower()
    for term in BANNED_CAPTION_BUZZWORDS:
        if re.search(rf"(?<!\w){re.escape(term)}(?!\w)", lower):
            violations.append(f"{label}: banned buzzword {term!r} in {stripped!r}")
    for outdated in OUTDATED_CAPTION_TERMS:
        if outdated in lower:
            violations.append(f"{label}: outdated UI term {outdated!r} in {stripped!r}")

    first_word = re.match(r"([A-Za-z]+)", stripped)
    if first_word is None or first_word.group(1).lower() not in ACTIVE_CAPTION_VERBS:
        violations.append(
            f"{label}: must start with a direct active verb (got {stripped!r})"
        )
    return violations


def validate_demo_captions(
    dart_source: str,
    overlay_source: str | None = None,
    *,
    l10n_catalog: Path | None = None,
    theme_labels: Mapping[str, str] | None = None,
) -> list[str]:
    """Validate all desktop and mobile demo subtitles, scene ordering, l10n theme sync, and 36 dp bar config."""
    violations: list[str] = []
    resolved_theme_labels: dict[str, str] | None = (
        dict(theme_labels) if theme_labels is not None else None
    )
    if resolved_theme_labels is None and l10n_catalog is not None:
        try:
            resolved_theme_labels = load_theme_l10n_labels(l10n_catalog)
        except (OSError, json.JSONDecodeError, DemoMp4Error) as exc:
            violations.append(f"l10n_catalog: {exc}")

    declared, invoked = extract_demo_captions(dart_source)

    for list_name in ("kDesktopDemoCaptions", "kMobileDemoCaptions"):
        cues = declared.get(list_name)
        if not cues:
            violations.append(f"{list_name}: missing or empty DemoCaptionCue list")
            continue

        seen_ids: set[str] = set()
        declared_ids: list[str] = []
        for scene_id, text in cues:
            if scene_id in seen_ids:
                violations.append(f"{list_name}: duplicate scene_id {scene_id!r}")
            seen_ids.add(scene_id)
            declared_ids.append(scene_id)

            required_placeholders = THEME_SCENE_PLACEHOLDERS.get(scene_id, ())
            for placeholder in required_placeholders:
                if placeholder not in text:
                    violations.append(
                        f"{list_name}[{scene_id}]: must source theme label via "
                        f"{placeholder} placeholder instead of hardcoding ({text!r})"
                    )

            resolved_text = resolve_caption_template(text, resolved_theme_labels)
            violations.extend(
                validate_caption_text(
                    resolved_text, label=f"{list_name}[{scene_id}]"
                )
            )

        actual_order = _dedupe_consecutive(invoked.get(list_name, []))
        if actual_order != declared_ids:
            violations.append(
                f"{list_name}: invoked scene order {actual_order!r} does not match "
                f"declared cues {declared_ids!r}"
            )

    if overlay_source is not None:
        match = _CAPTION_BAR_HEIGHT_RE.search(overlay_source)
        if match is None:
            violations.append(
                "demo_caption_overlay.dart: missing kDemoCaptionBarHeight constant"
            )
        else:
            height = float(match.group(1))
            if height != EXPECTED_CAPTION_BAR_HEIGHT_DP:
                violations.append(
                    f"demo_caption_overlay.dart: kDemoCaptionBarHeight={height} "
                    f"(expected {EXPECTED_CAPTION_BAR_HEIGHT_DP})"
                )
    return violations


def validate_caption_manifest(
    manifest_path: Path,
    *,
    expected_frame_count: int | None = None,
    l10n_catalog: Path | None = None,
    theme_labels: Mapping[str, str] | None = None,
) -> list[str]:
    """Validate a captured captions.json timeline manifest for monotonic spans and l10n theme sync."""
    violations: list[str] = []
    resolved_theme_labels: dict[str, str] | None = (
        dict(theme_labels) if theme_labels is not None else None
    )
    if resolved_theme_labels is None and l10n_catalog is not None:
        try:
            resolved_theme_labels = load_theme_l10n_labels(l10n_catalog)
        except (OSError, json.JSONDecodeError, DemoMp4Error) as exc:
            violations.append(f"l10n_catalog: {exc}")

    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"{manifest_path}: failed to read manifest ({exc})"]

    total_frames = payload.get("total_frames")
    if not isinstance(total_frames, int) or total_frames <= 0:
        violations.append(f"{manifest_path}: invalid total_frames={total_frames!r}")
    elif expected_frame_count is not None and total_frames != expected_frame_count:
        violations.append(
            f"{manifest_path}: total_frames={total_frames} != frame_count={expected_frame_count}"
        )

    spans = payload.get("captions")
    if not isinstance(spans, list) or not spans:
        violations.append(f"{manifest_path}: captions list is missing or empty")
        return violations

    prev_end = 0
    for idx, span in enumerate(spans):
        if not isinstance(span, dict):
            violations.append(f"{manifest_path}[{idx}]: entry must be an object")
            continue
        scene_id = str(span.get("scene_id", f"idx_{idx}"))
        text = str(span.get("text", ""))
        start_f = span.get("start_frame")
        end_f = span.get("end_frame")
        violations.extend(
            validate_caption_text(text, label=f"{manifest_path.name}[{scene_id}]")
        )
        if resolved_theme_labels is not None:
            for placeholder in THEME_SCENE_PLACEHOLDERS.get(scene_id, ()):
                expected_label = resolved_theme_labels[placeholder.strip("{}")]
                if expected_label not in text:
                    violations.append(
                        f"{manifest_path.name}[{scene_id}]: theme label drift, expected "
                        f"{expected_label!r} from app l10n in {text!r}"
                    )
        if not isinstance(start_f, int) or not isinstance(end_f, int):
            violations.append(
                f"{manifest_path.name}[{scene_id}]: start_frame/end_frame must be integers"
            )
            continue
        if start_f <= 0:
            violations.append(
                f"{manifest_path.name}[{scene_id}]: start_frame={start_f} must be > 0 so frame 0 stays clean"
            )
        if start_f < prev_end:
            violations.append(
                f"{manifest_path.name}[{scene_id}]: overlapping span start_frame={start_f} < prev_end={prev_end}"
            )
        if end_f - start_f < MIN_CAPTION_DWELL_FRAMES:
            violations.append(
                f"{manifest_path.name}[{scene_id}]: dwell {end_f - start_f} frames < {MIN_CAPTION_DWELL_FRAMES}"
            )
        if isinstance(total_frames, int) and end_f >= total_frames:
            violations.append(
                f"{manifest_path.name}[{scene_id}]: end_frame={end_f} must be < total_frames={total_frames} for clean loop wrap"
            )
        prev_end = end_f
    return violations


def audit_source_frames(
    frames_dir: Path,
    *,
    start_number: int,
    frame_count: int,
    check_loop_wrap: bool = True,
    max_loop_diff: float = LOOP_WRAP_DIFF_MAX,
    ffmpeg_bin: str = "ffmpeg",
) -> dict[str, Any]:
    """Audit all source PNG frames for blank frames and first/last loop wrap continuity."""
    blank_frames: list[tuple[int, float]] = []
    last_bytes: bytes | None = None
    last_stddev = 0.0

    for offset in range(frame_count):
        idx = start_number + offset
        path = frames_dir / f"frame_{idx:04d}.png"
        raw = path.read_bytes()
        if raw == last_bytes:
            stddev = last_stddev
        else:
            stddev = compute_image_max_stddev(path, ffmpeg_bin=ffmpeg_bin)
            last_bytes = raw
            last_stddev = stddev
        if stddev < BLANK_STDDEV_THRESHOLD:
            blank_frames.append((idx, stddev))

    if blank_frames:
        sample = ", ".join(f"frame_{idx:04d}.png (stddev={std:.2f})" for idx, std in blank_frames[:5])
        raise DemoMp4Error(
            f"FAIL-CLOSED: detected {len(blank_frames)} blank source frame(s) "
            f"below stddev {BLANK_STDDEV_THRESHOLD}: {sample}"
        )

    loop_diff = 0.0
    if check_loop_wrap and frame_count >= 2:
        first_path = frames_dir / f"frame_{start_number:04d}.png"
        last_path = frames_dir / f"frame_{start_number + frame_count - 1:04d}.png"
        loop_diff = compute_image_mean_abs_diff(
            first_path, last_path, ffmpeg_bin=ffmpeg_bin
        )
        if loop_diff >= max_loop_diff:
            raise DemoMp4Error(
                f"FAIL-CLOSED: source loop_wrap_diff_mean={loop_diff:.4f} >= {max_loop_diff}"
            )

    manifest_path = frames_dir / "captions.json"
    if manifest_path.is_file():
        catalog = DEFAULT_EN_L10N_CATALOG if DEFAULT_EN_L10N_CATALOG.is_file() else None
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


def write_hero_png(
    frames_dir: Path,
    hero_png_path: Path,
    *,
    start_number: int,
    frame_count: int,
    frame_frac: float = 0.0,
    ffmpeg_bin: str = "ffmpeg",
) -> Path:
    """Copy a deterministic crisp source PNG frame as the static README hero preview."""
    clamped_frac = max(0.0, min(1.0, frame_frac))
    offset = min(frame_count - 1, max(0, int(round((frame_count - 1) * clamped_frac))))
    src_path = frames_dir / f"frame_{start_number + offset:04d}.png"
    stddev = compute_image_max_stddev(src_path, ffmpeg_bin=ffmpeg_bin)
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
    """Audit source frames and encode frame_%04d.png to full-range H.264 High@L4.2 MP4 at CRF 1."""
    start_num, frame_count = discover_frame_sequence(frames_dir)
    source_audit = audit_source_frames(
        frames_dir,
        start_number=start_num,
        frame_count=frame_count,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        ffmpeg_bin=ffmpeg_bin,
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
        ffprobe_bin,
        "-v",
        "error",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        str(mp4_path),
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
    exact_width: int | None = None,
    exact_height: int | None = None,
    min_width: int | None = None,
    min_height: int | None = None,
) -> list[str]:
    """Return a list of contract violations for the probed video stream and dimensions."""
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
    """Return deterministic (label, frame_index) triples for start, mid-transition, and settled."""
    if total_frames <= 0:
        raise DemoMp4Error(f"total_frames must be positive, got {total_frames}")
    return [("start", 0), ("mid", total_frames // 2), ("settled", total_frames - 1)]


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
    """Extract start, mid-transition, and settled PNG keyframes and fail on blank/drift/wrap issues."""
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
    extracted_paths: dict[str, Path] = {}

    for label, frame_idx in keyframe_indices(total_frames):
        out_path = keyframes_dir / f"keyframe_{label}.png"
        cmd = [
            ffmpeg_bin,
            "-hide_banner",
            "-y",
            "-i",
            str(mp4_path),
            "-vf",
            f"select=eq(n\\,{frame_idx})",
            *passthrough_flags(supports_fps_mode),
            "-frames:v",
            "1",
            str(out_path),
        ]
        proc = _run_tool(cmd)
        if proc.returncode != 0 or not out_path.is_file():
            stderr_tail = (proc.stderr or "").strip()[-1000:]
            raise DemoMp4Error(
                f"Failed to extract {label} keyframe (index {frame_idx}): {stderr_tail}"
            )
        stddev = compute_image_max_stddev(out_path, ffmpeg_bin=ffmpeg_bin)
        results.append((label, out_path, stddev))
        extracted_paths[label] = out_path
        if stddev < BLANK_STDDEV_THRESHOLD:
            blank_frames.append((label, out_path, stddev))

        if source_frames_dir is not None:
            source_png = source_frames_dir / f"frame_{start_num + frame_idx:04d}.png"
            if source_png.is_file():
                mean_diff = compute_image_mean_abs_diff(
                    source_png, out_path, ffmpeg_bin=ffmpeg_bin
                )
                if mean_diff > MAX_KEYFRAME_MEAN_RGB_DIFF:
                    color_drifts.append(
                        f"{label} ({out_path.name} vs {source_png.name}: "
                        f"mean_rgb_diff={mean_diff:.2f})"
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

    loop_diff = 0.0
    if check_loop_wrap and total_frames >= 2:
        loop_diff = compute_image_mean_abs_diff(
            extracted_paths["start"],
            extracted_paths["settled"],
            ffmpeg_bin=ffmpeg_bin,
        )
        if loop_diff >= max_loop_diff:
            raise DemoMp4Error(
                f"FAIL-CLOSED: decoded loop_wrap_diff_mean={loop_diff:.4f} >= {max_loop_diff}"
            )

    print(
        "Extracted keyframes: "
        + ", ".join(f"{label}={path.name} (stddev={std:.2f})" for label, path, std in results)
        + f" | loop_wrap_diff_mean={loop_diff:.4f}"
    )
    return results, loop_diff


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
    """Run full ffprobe, MP4 faststart atom, resolution, and keyframe audit."""
    if not mp4_path.is_file():
        raise DemoMp4Error(f"MP4 file does not exist: {mp4_path}")

    size_bytes = mp4_path.stat().st_size
    moov_offset, mdat_offset = verify_faststart(mp4_path)
    video_stream, fmt = probe_video_stream(mp4_path, ffprobe_bin=ffprobe_bin)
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
            f"FAIL-CLOSED: MP4 audit failed for {mp4_path}:\n  - " + "\n  - ".join(violations)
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
            check_loop_wrap=check_loop_wrap,
            max_loop_diff=max_loop_diff,
            ffmpeg_bin=ffmpeg_bin,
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


def run_preset(
    preset: DemoPreset,
    *,
    keyframes_root: Path | None,
    check_loop_wrap: bool,
    max_loop_diff: float,
    ffmpeg_bin: str,
    ffprobe_bin: str,
) -> dict[str, Any]:
    """Encode at CRF 1, generate hero PNG, and fail-closed audit a desktop or mobile preset."""
    print(f"\n=== Assembling {preset.name} full-range High@L4.2 1080p60 MP4 (CRF {DEFAULT_CRF}) ===")
    encode_mp4(
        preset.frames_dir,
        preset.output_path,
        check_loop_wrap=check_loop_wrap,
        max_loop_diff=max_loop_diff,
        hero_png_path=preset.hero_png_path,
        hero_frame_frac=preset.hero_frame_frac,
        ffmpeg_bin=ffmpeg_bin,
    )
    if keyframes_root is not None:
        return audit_mp4(
            preset.output_path,
            keyframes_dir=keyframes_root / preset.name,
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

    with tempfile.TemporaryDirectory(prefix=f"bistre_{preset.name}_kf_") as tmp_dir:
        return audit_mp4(
            preset.output_path,
            keyframes_dir=Path(tmp_dir),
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

        if args.audit_only is not None:
            audit_mp4(
                args.audit_only,
                keyframes_dir=args.keyframes_dir,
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

        encode_mp4(
            args.frames_dir,
            args.output,
            check_loop_wrap=check_loop,
            max_loop_diff=args.max_loop_diff,
            hero_png_path=args.hero_png,
            hero_frame_frac=args.hero_frame_frac,
            ffmpeg_bin=args.ffmpeg,
        )
        audit_mp4(
            args.output,
            keyframes_dir=args.keyframes_dir,
            source_frames_dir=args.frames_dir,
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


if __name__ == "__main__":
    raise SystemExit(main())
