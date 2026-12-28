#!/usr/bin/env python3
"""Parse Android `dumpsys meminfo <package>` output into per-category PSS attribution."""

from __future__ import annotations

import re

CATEGORY_ORDER: tuple[tuple[str, str], ...] = (
    ("native_heap_kb", "Native Heap"),
    ("dalvik_heap_kb", "Dalvik Heap"),
    ("dalvik_other_kb", "Dalvik Other"),
    ("so_mmap_kb", ".so mmap"),
    ("dex_oat_mmap_kb", ".dex/.oat mmap"),
    ("apk_mmap_kb", ".apk mmap"),
    ("ttf_mmap_kb", ".ttf mmap"),
    ("art_mmap_kb", ".art mmap"),
    ("other_mmap_kb", "Other mmap"),
    ("graphics_egl_gl_kb", "Graphics/EGL/GL"),
    ("stack_kb", "Stack"),
    ("ashmem_kb", "Ashmem"),
    ("unknown_kb", "Unknown"),
    ("other_kb", "Other"),
    ("total_pss_kb", "Total PSS"),
)

_ROW_RE = re.compile(r"^\s*([A-Za-z.][A-Za-z0-9. /_-]*?)\s{2,}(\d+)\b")
_TOTAL_PSS_RE = re.compile(r"TOTAL\s+PSS:\s*(\d+)")
_TOTAL_ROW_RE = re.compile(r"^\s*TOTAL\s+(\d+)\b")
_APP_SUMMARY_GRAPHICS_RE = re.compile(r"^\s*Graphics:\s*(\d+)\b")


def _median_int(values: list[int]) -> int:
    s = sorted(values)
    n = len(s)
    mid = n // 2
    if n % 2 == 1:
        return s[mid]
    return (s[mid - 1] + s[mid]) // 2


def parse_meminfo_pss(text: str) -> dict[str, int | None]:
    """Extract canonical per-category PSS values (in KB) from `dumpsys meminfo` text.

    When a full meminfo table is present, every canonical category is populated as an int
    (with absent rows defaulting to 0). When only a minimal `TOTAL PSS: <N>` line is present,
    category entries are `None` and `total_pss_kb` holds the parsed total.
    """
    raw_rows: dict[str, int] = {}
    total_pss_kb: int | None = None
    in_main_table = True
    app_summary_graphics_kb: int | None = None

    for line in text.splitlines():
        m_total_pss = _TOTAL_PSS_RE.search(line)
        if m_total_pss:
            total_pss_kb = int(m_total_pss.group(1))
            in_main_table = False
            continue

        if in_main_table:
            m_total_row = _TOTAL_ROW_RE.match(line)
            if m_total_row:
                if total_pss_kb is None:
                    total_pss_kb = int(m_total_row.group(1))
                in_main_table = False
                continue

            m_row = _ROW_RE.match(line)
            if m_row:
                label = m_row.group(1).strip()
                if label.startswith("---") or label in ("Pss", "Total"):
                    continue
                raw_rows[label] = raw_rows.get(label, 0) + int(m_row.group(2))
        else:
            m_gfx = _APP_SUMMARY_GRAPHICS_RE.match(line)
            if m_gfx and app_summary_graphics_kb is None:
                app_summary_graphics_kb = int(m_gfx.group(1))

    if not raw_rows:
        return {
            "native_heap_kb": None,
            "dalvik_heap_kb": None,
            "dalvik_other_kb": None,
            "so_mmap_kb": None,
            "dex_oat_mmap_kb": None,
            "apk_mmap_kb": None,
            "ttf_mmap_kb": None,
            "art_mmap_kb": None,
            "other_mmap_kb": None,
            "graphics_egl_gl_kb": app_summary_graphics_kb,
            "stack_kb": None,
            "ashmem_kb": None,
            "unknown_kb": None,
            "other_kb": None,
            "total_pss_kb": total_pss_kb,
        }

    native_heap_kb = raw_rows.pop("Native Heap", 0)
    dalvik_heap_kb = raw_rows.pop("Dalvik Heap", 0)
    dalvik_other_kb = raw_rows.pop("Dalvik Other", 0)
    so_mmap_kb = raw_rows.pop(".so mmap", 0)
    dex_mmap_kb = raw_rows.pop(".dex mmap", 0)
    oat_mmap_kb = raw_rows.pop(".oat mmap", 0)
    dex_oat_mmap_kb = dex_mmap_kb + oat_mmap_kb
    apk_mmap_kb = raw_rows.pop(".apk mmap", 0)
    ttf_mmap_kb = raw_rows.pop(".ttf mmap", 0)
    art_mmap_kb = raw_rows.pop(".art mmap", 0)
    other_mmap_kb = raw_rows.pop("Other mmap", 0)

    has_gfx_rows = any(k in raw_rows for k in ("Gfx dev", "EGL mtrack", "GL mtrack"))
    gfx_dev_kb = raw_rows.pop("Gfx dev", 0)
    egl_mtrack_kb = raw_rows.pop("EGL mtrack", 0)
    gl_mtrack_kb = raw_rows.pop("GL mtrack", 0)
    if has_gfx_rows:
        graphics_egl_gl_kb = gfx_dev_kb + egl_mtrack_kb + gl_mtrack_kb
    elif app_summary_graphics_kb is not None:
        graphics_egl_gl_kb = app_summary_graphics_kb
    else:
        graphics_egl_gl_kb = 0

    stack_kb = raw_rows.pop("Stack", 0)
    ashmem_kb = raw_rows.pop("Ashmem", 0)
    unknown_kb = raw_rows.pop("Unknown", 0)
    other_kb = sum(raw_rows.values())

    if total_pss_kb is None:
        total_pss_kb = (
            native_heap_kb
            + dalvik_heap_kb
            + dalvik_other_kb
            + so_mmap_kb
            + dex_oat_mmap_kb
            + apk_mmap_kb
            + ttf_mmap_kb
            + art_mmap_kb
            + other_mmap_kb
            + graphics_egl_gl_kb
            + stack_kb
            + ashmem_kb
            + unknown_kb
            + other_kb
        )

    return {
        "native_heap_kb": native_heap_kb,
        "dalvik_heap_kb": dalvik_heap_kb,
        "dalvik_other_kb": dalvik_other_kb,
        "so_mmap_kb": so_mmap_kb,
        "dex_oat_mmap_kb": dex_oat_mmap_kb,
        "apk_mmap_kb": apk_mmap_kb,
        "ttf_mmap_kb": ttf_mmap_kb,
        "art_mmap_kb": art_mmap_kb,
        "other_mmap_kb": other_mmap_kb,
        "graphics_egl_gl_kb": graphics_egl_gl_kb,
        "stack_kb": stack_kb,
        "ashmem_kb": ashmem_kb,
        "unknown_kb": unknown_kb,
        "other_kb": other_kb,
        "total_pss_kb": total_pss_kb,
    }


def summarize_meminfo_runs(runs: list[dict[str, int | None]]) -> dict[str, int | None]:
    """Compute per-category median PSS (in KB) across a list of parsed meminfo runs."""
    out: dict[str, int | None] = {}
    for key, _label in CATEGORY_ORDER:
        vals = [r[key] for r in runs if isinstance(r.get(key), int)]
        out[key] = _median_int(vals) if vals else None
    return out


def kb_to_mib_str(kb: int | None) -> str:
    if not isinstance(kb, int):
        return "n/a"
    return f"{kb / 1024.0:.1f}MiB"


def format_meminfo_stdout(median_kb: dict[str, int | None]) -> str:
    """Format a compact single-line per-category PSS summary for CI stdout."""
    parts: list[str] = []
    for key, label in CATEGORY_ORDER:
        val = median_kb.get(key)
        if isinstance(val, int):
            parts.append(f"{label}={val}KB ({val / 1024.0:.1f}MiB)")
        else:
            parts.append(f"{label}=n/a")
    return " | ".join(parts)


def format_meminfo_markdown(
    median_kb: dict[str, int | None],
    baseline_median_kb: dict[str, int | None] | None = None,
) -> str:
    """Format a Markdown table of per-category median PSS for GitHub Actions summaries."""
    if baseline_median_kb is not None:
        lines = [
            "| PSS Category | Bistre (KB) | Bistre (MiB) | ColoredBox (KB) | Delta (KB) |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
        for key, label in CATEGORY_ORDER:
            val = median_kb.get(key)
            base_val = baseline_median_kb.get(key)
            val_kb_str = f"`{val}`" if isinstance(val, int) else "`n/a`"
            val_mib_str = f"`{val / 1024.0:.1f}`" if isinstance(val, int) else "`n/a`"
            base_str = f"`{base_val}`" if isinstance(base_val, int) else "`n/a`"
            if isinstance(val, int) and isinstance(base_val, int):
                delta_str = f"`{val - base_val:+d}`"
            else:
                delta_str = "`n/a`"
            lines.append(
                f"| `{label}` | {val_kb_str} | {val_mib_str} | {base_str} | {delta_str} |"
            )
        return "\n".join(lines) + "\n"
    lines = [
        "| PSS Category | Median (KB) | Median (MiB) |",
        "| --- | ---: | ---: |",
    ]
    for key, label in CATEGORY_ORDER:
        val = median_kb.get(key)
        if isinstance(val, int):
            lines.append(f"| `{label}` | `{val}` | `{val / 1024.0:.1f}` |")
        else:
            lines.append(f"| `{label}` | `n/a` | `n/a` |")
    return "\n".join(lines) + "\n"
