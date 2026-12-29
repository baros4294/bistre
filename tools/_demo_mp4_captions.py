"""Demo walkthrough caption extraction, l10n label loading, and validation."""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Mapping, Sequence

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
    "warm paper",
    "warm charcoal",
    "warm dark",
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


class DemoMp4Error(RuntimeError):
    """Raised when encoding, MP4 box parsing, ffprobe audit, or frame audit fails."""


def _dedupe_consecutive(items: Sequence[str]) -> list[str]:
    out: list[str] = []
    for item in items:
        if not out or out[-1] != item:
            out.append(item)
    return out


def _resolve_theme_labels(
    l10n_catalog: Path | None,
    theme_labels: Mapping[str, str] | None,
    violations: list[str],
) -> dict[str, str] | None:
    if theme_labels is not None:
        return dict(theme_labels)
    if l10n_catalog is None:
        return None
    try:
        return load_theme_l10n_labels(l10n_catalog)
    except (OSError, json.JSONDecodeError, DemoMp4Error) as exc:
        violations.append(f"l10n_catalog: {exc}")
        return None


def extract_demo_captions(
    dart_source: str,
) -> tuple[dict[str, list[tuple[str, str]]], dict[str, list[str]]]:
    """Parse desktop and mobile DemoCaptionCue lists and _showCaptionCue call order."""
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
    """Load English theme display names (`dayTheme`, `nightTheme`) from the l10n catalog."""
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
    """Validate a single demo subtitle against writing, em-dash, and buzzword rules."""
    violations: list[str] = []
    stripped = text.strip()
    if not stripped:
        return [f"{label}: caption text is empty"]
    if stripped != text or "\n" in text or "\r" in text:
        violations.append(
            f"{label}: caption must be single-line without outer whitespace"
        )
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
    """Validate desktop and mobile demo subtitles, scene order, l10n theme sync, and bar height."""
    violations: list[str] = []
    resolved_theme_labels = _resolve_theme_labels(
        l10n_catalog, theme_labels, violations
    )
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

            for placeholder in THEME_SCENE_PLACEHOLDERS.get(scene_id, ()):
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
    """Validate a captured captions.json manifest for monotonic spans and l10n theme sync."""
    violations: list[str] = []
    resolved_theme_labels = _resolve_theme_labels(
        l10n_catalog, theme_labels, violations
    )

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
