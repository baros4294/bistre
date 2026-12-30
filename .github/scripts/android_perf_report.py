#!/usr/bin/env python3
"""Parse Android emulator perf logs and meminfo dumps, enforce gates, and emit reports."""

from __future__ import annotations

import json
import os
import pathlib
import re
import sys
from typing import Any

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
_SUMMARY_GFX_RE = re.compile(r"^\s*Graphics:\s*(\d+)\b")
_PHASE_RE = re.compile(r"\[BISTRE_PERF\].*\bphase=([a-z0-9_]+)\b.*\bepoch_ms=(\d+)")
_DUR_RE = re.compile(r"\bdur_ms=(\d+)")
_FF_RE = re.compile(r"\[BISTRE_PERF\].*\bfirst_frame_ms=(\d+)")
_LOGCAT_TS_RE = re.compile(r"^\S+\s+(\d{2}):(\d{2}):(\d{2})\.(\d{3})\b")


def median_int(values: list[int]) -> int:
    s = sorted(values)
    mid = len(s) // 2
    return s[mid] if len(s) % 2 == 1 else (s[mid - 1] + s[mid]) // 2


def parse_meminfo_pss(text: str) -> dict[str, int | None]:
    raw_rows: dict[str, int] = {}
    total_pss_kb: int | None = None
    in_main_table = True
    summary_gfx: int | None = None
    for line in text.splitlines():
        if m := _TOTAL_PSS_RE.search(line):
            total_pss_kb = int(m.group(1))
            in_main_table = False
            continue
        if in_main_table:
            if m := _TOTAL_ROW_RE.match(line):
                total_pss_kb = total_pss_kb if total_pss_kb is not None else int(m.group(1))
                in_main_table = False
            elif m := _ROW_RE.match(line):
                label = m.group(1).strip()
                if not label.startswith("---") and label not in ("Pss", "Total"):
                    raw_rows[label] = raw_rows.get(label, 0) + int(m.group(2))
        elif summary_gfx is None and (m := _SUMMARY_GFX_RE.match(line)):
            summary_gfx = int(m.group(1))

    if not raw_rows:
        out: dict[str, int | None] = {k: None for k, _ in CATEGORY_ORDER}
        out["graphics_egl_gl_kb"] = summary_gfx
        out["total_pss_kb"] = total_pss_kb
        return out

    has_gfx = any(k in raw_rows for k in ("Gfx dev", "EGL mtrack", "GL mtrack"))
    gfx_kb = sum(raw_rows.pop(k, 0) for k in ("Gfx dev", "EGL mtrack", "GL mtrack")) if has_gfx else (summary_gfx or 0)
    out = {
        "native_heap_kb": raw_rows.pop("Native Heap", 0),
        "dalvik_heap_kb": raw_rows.pop("Dalvik Heap", 0),
        "dalvik_other_kb": raw_rows.pop("Dalvik Other", 0),
        "so_mmap_kb": raw_rows.pop(".so mmap", 0),
        "dex_oat_mmap_kb": raw_rows.pop(".dex mmap", 0) + raw_rows.pop(".oat mmap", 0),
        "apk_mmap_kb": raw_rows.pop(".apk mmap", 0),
        "ttf_mmap_kb": raw_rows.pop(".ttf mmap", 0),
        "art_mmap_kb": raw_rows.pop(".art mmap", 0),
        "other_mmap_kb": raw_rows.pop("Other mmap", 0),
        "graphics_egl_gl_kb": gfx_kb,
        "stack_kb": raw_rows.pop("Stack", 0),
        "ashmem_kb": raw_rows.pop("Ashmem", 0),
        "unknown_kb": raw_rows.pop("Unknown", 0),
        "other_kb": sum(raw_rows.values()),
    }
    out["total_pss_kb"] = total_pss_kb if total_pss_kb is not None else sum(v for v in out.values() if isinstance(v, int))
    return out


def summarize_meminfo_runs(runs: list[dict[str, int | None]]) -> dict[str, int | None]:
    return {
        key: median_int(vals) if (vals := [r[key] for r in runs if isinstance(r.get(key), int)]) else None
        for key, _ in CATEGORY_ORDER
    }


def extract_display_gap_ms(trace_text: str) -> int | None:
    first_ms = disp_ms = None
    for line in trace_text.splitlines():
        m_ts = _LOGCAT_TS_RE.match(line)
        if not m_ts:
            continue
        ts_ms = (int(m_ts.group(1)) * 3600 + int(m_ts.group(2)) * 60 + int(m_ts.group(3))) * 1000 + int(m_ts.group(4))
        if first_ms is None and "[BISTRE_PERF]" in line and "first_frame_ms=" in line:
            first_ms = ts_ms
        if disp_ms is None and "Displayed dev.bistre.app/" in line:
            disp_ms = ts_ms
    if first_ms is None or disp_ms is None:
        return None
    gap = disp_ms - first_ms
    if gap < -43_200_000:
        gap += 86_400_000
    return max(0, gap)


def parse_phase_log(text: str) -> dict[str, Any]:
    epochs: dict[str, int] = {}
    ffi_dur: int | None = None
    ff_clock: int | None = None
    for line in text.splitlines():
        if m := _PHASE_RE.search(line):
            phase, epoch = m.group(1), int(m.group(2))
            if phase not in epochs:
                epochs[phase] = epoch
                if phase == "ffi_dlopen" and (dm := _DUR_RE.search(line)):
                    ffi_dur = int(dm.group(1))
        if ff_clock is None and (fm := _FF_RE.search(line)):
            ff_clock = int(fm.group(1))
    t0 = epochs.get("process_start")
    res: dict[str, Any] = {
        "process_start_ms": 0 if t0 is not None else None,
        "ffi_dlopen_ms": max(0, epochs["ffi_dlopen"] - t0) if (t0 is not None and "ffi_dlopen" in epochs) else None,
        "ffi_dlopen_dur_ms": ffi_dur,
        "dart_isolate_ready_ms": max(0, epochs["dart_isolate_ready"] - t0) if (t0 is not None and "dart_isolate_ready" in epochs) else None,
        "first_frame_ms": max(0, epochs["first_frame"] - t0) if (t0 is not None and "first_frame" in epochs) else ff_clock,
        "first_frame_from_dart_ms": ff_clock,
    }
    delta = lambda a, b: (epochs[b] - epochs[a]) if (a in epochs and b in epochs) else None
    dart_to_ff = delta("dart_isolate_ready", "first_frame")
    res["deltas_ms"] = {
        "process_start_to_ffi_dlopen_ms": delta("process_start", "ffi_dlopen"),
        "ffi_dlopen_to_dart_isolate_ready_ms": delta("ffi_dlopen", "dart_isolate_ready"),
        "dart_isolate_ready_to_first_frame_ms": dart_to_ff if dart_to_ff is not None else ff_clock,
        "process_start_to_dart_isolate_ready_ms": delta("process_start", "dart_isolate_ready"),
        "process_start_to_first_frame_ms": delta("process_start", "first_frame"),
        "ffi_dlopen_dur_ms": ffi_dur,
    }
    return res


def format_meminfo_stdout(median_kb: dict[str, int | None]) -> str:
    return " | ".join(
        f"{label}={val}KB ({val / 1024.0:.1f}MiB)" if isinstance(val := median_kb.get(key), int) else f"{label}=n/a"
        for key, label in CATEGORY_ORDER
    )


def format_meminfo_markdown(median_kb: dict[str, int | None], baseline_kb: dict[str, int | None] | None = None) -> str:
    if baseline_kb is not None:
        lines = ["| PSS Category | Bistre (KB) | Bistre (MiB) | ColoredBox (KB) | Delta (KB) |", "| --- | ---: | ---: | ---: | ---: |"]
        for key, label in CATEGORY_ORDER:
            v, bv = median_kb.get(key), baseline_kb.get(key)
            vs = f"`{v}`" if isinstance(v, int) else "`n/a`"
            vm = f"`{v / 1024.0:.1f}`" if isinstance(v, int) else "`n/a`"
            bs = f"`{bv}`" if isinstance(bv, int) else "`n/a`"
            ds = f"`{v - bv:+d}`" if isinstance(v, int) and isinstance(bv, int) else "`n/a`"
            lines.append(f"| `{label}` | {vs} | {vm} | {bs} | {ds} |")
        return "\n".join(lines) + "\n"
    lines = ["| PSS Category | Median (KB) | Median (MiB) |", "| --- | ---: | ---: |"]
    for key, label in CATEGORY_ORDER:
        v = median_kb.get(key)
        lines.append(f"| `{label}` | `{v}` | `{v / 1024.0:.1f}` |" if isinstance(v, int) else f"| `{label}` | `n/a` | `n/a` |")
    return "\n".join(lines) + "\n"


def _read_lines(path: pathlib.Path) -> list[str]:
    return [ln.strip() for ln in path.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()] if path.is_file() else []


def _summarize_phases(phase_runs: list[dict[str, Any]], med_gap: int) -> tuple[dict[str, int | None], dict[str, int | None], dict[str, Any] | None]:
    p_keys = ("process_start_ms", "ffi_dlopen_ms", "ffi_dlopen_dur_ms", "dart_isolate_ready_ms", "first_frame_ms", "first_frame_from_dart_ms")
    d_keys = (
        "process_start_to_ffi_dlopen_ms", "ffi_dlopen_to_dart_isolate_ready_ms",
        "dart_isolate_ready_to_first_frame_ms", "process_start_to_dart_isolate_ready_ms",
        "process_start_to_first_frame_ms", "ffi_dlopen_dur_ms",
    )
    phases_med = {k: median_int(vs) if (vs := [r[k] for r in phase_runs if isinstance(r.get(k), int)]) else None for k in p_keys}
    deltas_med = {k: median_int(vs) if (vs := [r["deltas_ms"][k] for r in phase_runs if isinstance(r["deltas_ms"].get(k), int)]) else None for k in d_keys}
    deltas_med["first_frame_to_displayed_ms"] = med_gap
    lazy_ffi = isinstance(deltas_med["ffi_dlopen_to_dart_isolate_ready_ms"], int) and deltas_med["ffi_dlopen_to_dart_isolate_ready_ms"] < 0
    stages = (
        [("process_start->dart_isolate_ready", deltas_med["process_start_to_dart_isolate_ready_ms"])]
        if lazy_ffi
        else [("process_start->ffi_dlopen", deltas_med["process_start_to_ffi_dlopen_ms"]), ("ffi_dlopen->dart_isolate_ready", deltas_med["ffi_dlopen_to_dart_isolate_ready_ms"])]
    ) + [("dart_isolate_ready->first_frame", deltas_med["dart_isolate_ready_to_first_frame_ms"]), ("first_frame->displayed", med_gap)]
    pos = [(n, v) for n, v in stages if isinstance(v, int) and v >= 0]
    bottleneck = {"stage": max(pos, key=lambda x: x[1])[0], "delta_ms": max(pos, key=lambda x: x[1])[1]} if pos else None
    return phases_med, deltas_med, bottleneck


def _collect_runs(phase_dir: pathlib.Path, n_runs: int, n_floor: int) -> tuple[list[dict[str, Any]], list[dict[str, int | None]], list[int], list[dict[str, int | None]]]:
    phase_runs, mem_runs, gap_samples = [], [], []
    for i in range(1, n_runs + 1):
        trace = (phase_dir / f"run_{i}.log").read_text(encoding="utf-8", errors="replace") if (phase_dir / f"run_{i}.log").is_file() else ""
        phase_runs.append(parse_phase_log(trace))
        if (gap := extract_display_gap_ms(trace)) is not None:
            gap_samples.append(gap)
        mem = (phase_dir / f"meminfo_run_{i}.txt").read_text(encoding="utf-8", errors="replace") if (phase_dir / f"meminfo_run_{i}.txt").is_file() else ""
        mem_runs.append(parse_meminfo_pss(mem))
    cb_mem_runs = [
        parse_meminfo_pss((phase_dir / f"coloredbox_meminfo_{i}.txt").read_text(encoding="utf-8", errors="replace"))
        for i in range(1, max(n_runs, n_floor) + 1)
        if (phase_dir / f"coloredbox_meminfo_{i}.txt").is_file()
    ]
    return phase_runs, mem_runs, gap_samples, cb_mem_runs


def evaluate_perf(
    *,
    cold_start_samples: list[int],
    pss_kb_samples: list[int],
    phase_dir: pathlib.Path,
    coloredbox_floor_samples: list[int] | None = None,
    coloredbox_pss_kb_samples: list[int] | None = None,
    coloredbox_floor_ms_env: int | None = None,
    cold_start_budget_ms: int = 650,
    coloredbox_delta_hard_fail_ms: int = 150,
    idle_pss_budget_mib: int = 65,
    idle_pss_hard_fail_mib: int = 80,
) -> tuple[dict[str, Any], list[str], str]:
    floor_samples, cb_pss_samples = coloredbox_floor_samples or [], coloredbox_pss_kb_samples or []
    floor_source = "env" if coloredbox_floor_ms_env is not None else "measured"
    floor_ms = coloredbox_floor_ms_env if coloredbox_floor_ms_env is not None else (median_int(floor_samples) if floor_samples else None)
    if floor_ms is None or floor_ms <= 0:
        raise ValueError("ColoredBox floor calibration missing or invalid")
    n_runs = len(cold_start_samples)
    phase_runs, mem_runs, gap_samples, cb_mem_runs = _collect_runs(phase_dir, n_runs, len(floor_samples))
    if not gap_samples:
        raise ValueError("Android runs did not emit both [BISTRE_PERF] first_frame_ms and ActivityTaskManager: Displayed timestamps")

    med_cold, med_gap, med_pss_kb = median_int(cold_start_samples), median_int(gap_samples), median_int(pss_kb_samples)
    med_pss_mib, delta_ms = (med_pss_kb + 512) // 1024, med_cold - floor_ms
    gate = f"coloredbox_delta_{coloredbox_delta_hard_fail_ms}ms"
    bd_kb = summarize_meminfo_runs(mem_runs)
    bd_kb["total_pss_kb"] = bd_kb.get("total_pss_kb") or med_pss_kb
    cb_bd_kb = summarize_meminfo_runs(cb_mem_runs) if cb_mem_runs else None
    cb_floor_kb = median_int(cb_pss_samples) if cb_pss_samples else None
    if cb_bd_kb is not None and cb_bd_kb.get("total_pss_kb") is None and cb_floor_kb is not None:
        cb_bd_kb["total_pss_kb"] = cb_floor_kb

    phases_med, deltas_med, bottleneck = _summarize_phases(phase_runs, med_gap)
    r1_imp = _read_lines(phase_dir / "impeller_run_1.log")
    r2_imp = _read_lines(phase_dir / "impeller_run_2.log") if n_runs >= 2 else []
    impeller_diag = {
        "run1_post_pm_clear": {"cold_start_ms": cold_start_samples[0], "impeller_log_count": len(r1_imp), "impeller_log_lines": r1_imp[:20]},
        "run2_retained_code_cache": {"cold_start_ms": cold_start_samples[1], "impeller_log_count": len(r2_imp), "impeller_log_lines": r2_imp[:20]} if n_runs >= 2 else None,
        "cold_start_delta_ms": cold_start_samples[1] - cold_start_samples[0] if n_runs >= 2 else None,
        "impeller_log_count_delta": len(r2_imp) - len(r1_imp) if n_runs >= 2 else None,
    }
    failures: list[str] = []
    if delta_ms > coloredbox_delta_hard_fail_ms:
        failures.append(f"FAIL: Android ColoredBox baseline delta {delta_ms}ms (median {med_cold}ms - floor {floor_ms}ms) exceeds {gate} threshold {coloredbox_delta_hard_fail_ms}ms")
    if med_pss_kb > idle_pss_hard_fail_mib * 1024:
        failures.append(f"FAIL: Android median idle_total_pss {med_pss_kb}KB ({med_pss_mib}MiB) exceeds hard-fail threshold {idle_pss_hard_fail_mib}MiB ({idle_pss_hard_fail_mib * 1024}KB)")

    payload: dict[str, Any] = {
        "gate": gate, "hardware_arm64_hard_target_ms": 900, "hardware_arm64_stretch_target_ms": 350,
        "perf_runs": n_runs, "cold_start_runs_ms": cold_start_samples, "median_cold_start_ms": med_cold,
        "cold_start_budget_ms": cold_start_budget_ms, "effective_delta_threshold_ms": coloredbox_delta_hard_fail_ms,
        "coloredbox_floor_runs_ms": floor_samples, "coloredbox_floor_source": floor_source,
        "coloredbox_floor_ms": floor_ms, "coloredbox_delta_ms": delta_ms, "coloredbox_delta_hard_fail_ms": coloredbox_delta_hard_fail_ms,
        "display_gap_runs_ms": gap_samples, "median_display_gap_ms": med_gap, "idle_pss_runs_kb": pss_kb_samples,
        "median_pss_kb": med_pss_kb, "median_pss_mib": med_pss_mib, "coloredbox_idle_pss_runs_kb": cb_pss_samples,
        "coloredbox_idle_pss_floor_kb": cb_floor_kb,
        "coloredbox_idle_pss_floor_mib": (cb_floor_kb + 512) // 1024 if cb_floor_kb is not None else None,
        "coloredbox_idle_pss_delta_kb": med_pss_kb - cb_floor_kb if cb_floor_kb is not None else None,
        "coloredbox_idle_pss_delta_mib": round((med_pss_kb - cb_floor_kb) / 1024.0, 2) if cb_floor_kb is not None else None,
        "coloredbox_idle_pss_breakdown_median_kb": cb_bd_kb, "idle_pss_budget_mib": idle_pss_budget_mib,
        "idle_pss_hard_fail_mib": idle_pss_hard_fail_mib, "idle_pss_breakdown_median_kb": bd_kb,
        "idle_pss_breakdown_runs_kb": mem_runs, "phases_median_ms": phases_med, "phase_deltas_median_ms": deltas_med,
        "bottleneck_phase": bottleneck, "phase_runs": phase_runs, "impeller_diagnostic": impeller_diag, "passed": not failures,
    }
    return payload, failures, _render_summary(payload)


def _render_summary(p: dict[str, Any]) -> str:
    fmt = lambda v: f"{v}ms" if isinstance(v, int) else "n/a"
    ph, dm = p["phases_median_ms"], p["phase_deltas_median_ms"]
    lines = [
        "### Android x86_64 Emulator Perf\n",
        f"- **Gate:** `{p['gate']}` (headless SwiftShader `ColoredBox` delta `<= {p['effective_delta_threshold_ms']} ms`; arm64 hardware `<= 900 ms` hard / `350 ms` stretch)",
        f"- **ColoredBox delta:** `{p['coloredbox_delta_ms']} ms` (median `{p['median_cold_start_ms']} ms` - floor `{p['coloredbox_floor_ms']} ms` [{p['coloredbox_floor_source']}])",
        f"- **Display gap:** `{p['median_display_gap_ms']} ms` (diagnostic)",
        f"- **Idle TOTAL PSS:** `{p['median_pss_kb']} KB` / `{p['median_pss_mib']} MiB` (hard-fail `{p['idle_pss_hard_fail_mib']} MiB`)",
        f"- **Phases:** `process_start={fmt(ph['process_start_ms'])} -> ffi_dlopen={fmt(ph['ffi_dlopen_ms'])} -> dart_isolate_ready={fmt(ph['dart_isolate_ready_ms'])} -> first_frame={fmt(ph['first_frame_ms'])}`",
    ]
    if p["bottleneck_phase"]:
        lines.append(f"- **Bottleneck:** `{p['bottleneck_phase']['stage']}` (`{p['bottleneck_phase']['delta_ms']} ms`)")
    lines += [
        "",
        "| Phase / Transition | Median (ms) |",
        "| --- | ---: |",
        f"| `process_start -> ffi_dlopen` | `{fmt(dm['process_start_to_ffi_dlopen_ms'])}` |",
        f"| `ffi_dlopen -> dart_isolate_ready` | `{fmt(dm['ffi_dlopen_to_dart_isolate_ready_ms'])}` |",
        f"| `dart_isolate_ready -> first_frame` | `{fmt(dm['dart_isolate_ready_to_first_frame_ms'])}` |",
        f"| `first_frame -> Displayed` | `{fmt(dm['first_frame_to_displayed_ms'])}` |",
        f"| `ColoredBox` delta | `{p['coloredbox_delta_ms']}ms` |",
        "",
        "#### Idle PSS Breakdown (Median)\n",
        format_meminfo_markdown(p["idle_pss_breakdown_median_kb"], p["coloredbox_idle_pss_breakdown_median_kb"]),
    ]
    return "\n".join(lines) + "\n"


def main() -> int:
    parse_list = lambda k: [int(x) for x in os.environ.get(k, "").split() if x.strip()]
    raw_floor = os.environ.get("COLOREDBOX_FLOOR_MS_ENV", "").strip()
    floor_env = int(raw_floor) if raw_floor.isdigit() and int(raw_floor) > 0 else None
    try:
        payload, failures, summary = evaluate_perf(
            cold_start_samples=parse_list("COLD_START_SAMPLES"),
            pss_kb_samples=parse_list("PSS_KB_SAMPLES"),
            phase_dir=pathlib.Path(os.environ["PHASE_DIR"]),
            coloredbox_floor_samples=parse_list("COLOREDBOX_FLOOR_SAMPLES"),
            coloredbox_pss_kb_samples=parse_list("COLOREDBOX_PSS_KB_SAMPLES"),
            coloredbox_floor_ms_env=floor_env,
            cold_start_budget_ms=int(os.environ.get("COLD_START_BUDGET_MS", "650")),
            coloredbox_delta_hard_fail_ms=int(os.environ.get("COLOREDBOX_DELTA_HARD_FAIL_MS", "150")),
            idle_pss_budget_mib=int(os.environ.get("IDLE_PSS_BUDGET_MIB", "65")),
            idle_pss_hard_fail_mib=int(os.environ.get("IDLE_PSS_HARD_FAIL_MIB", "80")),
        )
    except ValueError as err:
        sys.stderr.write(f"ERROR: {err}\n")
        return 1

    print(
        f"Android emulator perf (median of {payload['perf_runs']} runs): "
        f"cold_start={payload['median_cold_start_ms']}ms coloredbox_delta={payload['coloredbox_delta_ms']}ms "
        f"(floor {payload['coloredbox_floor_ms']}ms [{payload['coloredbox_floor_source']}], threshold {payload['effective_delta_threshold_ms']}ms) "
        f"display_gap={payload['median_display_gap_ms']}ms "
        f"idle_total_pss={payload['median_pss_kb']}KB/{payload['median_pss_mib']}MiB"
    )
    print(f"  idle_pss_breakdown: {format_meminfo_stdout(payload['idle_pss_breakdown_median_kb'])}")
    if json_out := os.environ.get("JSON_OUT", "").strip():
        jp = pathlib.Path(json_out)
        jp.parent.mkdir(parents=True, exist_ok=True)
        jp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    if summary_out := os.environ.get("SUMMARY_OUT", "").strip():
        with pathlib.Path(summary_out).open("a", encoding="utf-8") as fh:
            fh.write(summary)
    for msg in failures:
        sys.stderr.write(msg + "\n")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
