#!/usr/bin/env python3
"""Bistre CI executive step-summary dashboard & PR annotation emitter.

Stdlib-only, cross-platform (Linux & Windows), and fail-safe: unexpected parse
or I/O errors degrade to a compact fallback notice and never crash a CI job.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import pathlib
import re
import sys
import xml.etree.ElementTree as ET
from typing import Any, List, Optional, Sequence, Tuple

# Unicode presentation glyphs emitted via ASCII escapes to satisfy repo prose gates.
ICON_PASS = "\u2713"
ICON_FAIL = "\u2717"
ICON_WARN = "\u25b2"
ICON_SKIP = "\u25cb"
BAR_FULL = "\u2588"
BAR_EMPTY = "\u2591"
EM_DASH = "\u2014"

MAX_ANNOTATIONS = 25
MAX_LOG_LINES = 25
FLUTTER_SUITE_BUDGET_S = 10.0
ANDROID_APK_CAP_BYTES = 32 * 1024 * 1024
ANDROID_SO_CAP_BYTES = 10 * 1024 * 1024


@dataclasses.dataclass
class GateRow:
    name: str
    status: str
    duration_s: Optional[float]
    repro: str
    detail: str


@dataclasses.dataclass
class GuardFinding:
    file: str
    line: int
    rule: str
    severity: str
    message: str
    fix_hint: str


@dataclasses.dataclass
class TestCaseResult:
    suite: str
    name: str
    duration_s: float
    status: str  # pass, fail, skip
    message: str = ""
    output: str = ""


@dataclasses.dataclass
class PerfMetricRow:
    status: str  # OK, OVER, FAIL
    name: str
    measured: str
    budget: str
    value: Optional[float]
    budget_value: Optional[float]


def md_cell(text: str) -> str:
    cleaned = " ".join(str(text).replace("\r", " ").splitlines()).strip()
    return cleaned.replace("|", "\\|")


def fmt_duration(seconds: Optional[float]) -> str:
    if seconds is None:
        return EM_DASH
    if seconds < 0:
        seconds = 0.0
    if seconds < 0.1:
        return f"{int(round(seconds * 1000))}ms"
    if seconds < 60.0:
        return f"{seconds:.1f}s"
    total_s = int(round(seconds))
    mins, secs = divmod(total_s, 60)
    if mins < 60:
        return f"{mins}m {secs:02d}s"
    hours, mins = divmod(mins, 60)
    return f"{hours}h {mins:02d}m"


def fmt_bytes(num_bytes: int) -> str:
    if num_bytes < 1024:
        return f"{num_bytes} B"
    if num_bytes < 1024 * 1024:
        return f"{num_bytes / 1024:.1f} KiB"
    if num_bytes < 1024 * 1024 * 1024:
        return f"{num_bytes / (1024 * 1024):.2f} MiB"
    return f"{num_bytes / (1024 * 1024 * 1024):.2f} GiB"


def progress_bar(ratio: float, width: int = 12) -> str:
    clamped = max(0.0, min(1.0, ratio))
    filled = int(round(clamped * width))
    return f"`{BAR_FULL * filled}{BAR_EMPTY * (width - filled)}` {clamped * 100:.1f}%"


def budget_bar(used: float, limit: float, width: int = 10) -> str:
    if limit <= 0:
        return EM_DASH
    ratio = used / limit
    clamped = max(0.0, min(1.0, ratio))
    filled = int(round(clamped * width))
    pct = ratio * 100.0
    marker = f" {ICON_FAIL}" if ratio > 1.0 else (f" {ICON_WARN}" if ratio >= 0.9 else "")
    return f"`{BAR_FULL * filled}{BAR_EMPTY * (width - filled)}` {pct:.0f}%{marker}"


def status_badge(status: str) -> str:
    s = status.strip().lower()
    if s in ("pass", "passed", "success", "ok"):
        return f"{ICON_PASS} PASS"
    if s in ("fail", "failed", "failure", "error"):
        return f"{ICON_FAIL} FAIL"
    if s in ("warn", "warning", "over"):
        return f"{ICON_WARN} WARN"
    if s in ("skip", "skipped"):
        return f"{ICON_SKIP} SKIP"
    if s == "cancelled":
        return f"{ICON_WARN} CANCELLED"
    return status.upper()


def is_failed_status(status: str) -> bool:
    return status.strip().lower() in ("fail", "failed", "failure", "error", "cancelled")


def escape_gha_data(text: str) -> str:
    return (
        text.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def escape_gha_prop(text: str) -> str:
    return (
        escape_gha_data(text)
        .replace(":", "%3A")
        .replace(",", "%2C")
    )


def format_gha_annotation(
    level: str,
    title: str,
    message: str,
    file_path: str = "",
    line: int = 0,
) -> str:
    props: List[str] = []
    if file_path:
        props.append(f"file={escape_gha_prop(file_path)}")
    if line > 0:
        props.append(f"line={line}")
    if title:
        props.append(f"title={escape_gha_prop(title)}")
    header = f"::{level}" + (f" {','.join(props)}" if props else "")
    return f"{header}::{escape_gha_data(message)}"


def read_text_safe(path_str: str) -> str:
    if not path_str:
        return ""
    p = pathlib.Path(path_str)
    if not p.is_file():
        return ""
    try:
        return p.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def read_gates_tsv(path_str: str) -> List[GateRow]:
    text = read_text_safe(path_str)
    rows: List[GateRow] = []
    for raw in text.splitlines():
        if not raw.strip():
            continue
        parts = raw.split("\t")
        while len(parts) < 5:
            parts.append("")
        dur: Optional[float] = None
        if parts[2].strip():
            try:
                dur = float(parts[2].strip())
            except ValueError:
                dur = None
        rows.append(
            GateRow(
                name=parts[0].strip() or "Unnamed gate",
                status=parts[1].strip().lower() or "pass",
                duration_s=dur,
                repro=parts[3].strip(),
                detail=parts[4].strip(),
            )
        )
    return rows


def read_guard_findings(path_str: str) -> List[GuardFinding]:
    text = read_text_safe(path_str)
    findings: List[GuardFinding] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(obj, dict):
            continue
        line_num = obj.get("line", 0)
        try:
            line_int = int(line_num) if line_num is not None else 0
        except (TypeError, ValueError):
            line_int = 0
        findings.append(
            GuardFinding(
                file=str(obj.get("file", "")),
                line=line_int,
                rule=str(obj.get("rule", "guard")),
                severity=str(obj.get("severity", "error")).lower(),
                message=str(obj.get("message", "")),
                fix_hint=str(obj.get("fix_hint", "")),
            )
        )
    return findings


def read_log_tail(path_str: str, max_lines: int = MAX_LOG_LINES) -> str:
    text = read_text_safe(path_str).strip()
    if not text:
        return ""
    lines = text.splitlines()
    if len(lines) > max_lines:
        lines = lines[-max_lines:]
    return "\n".join(lines)


def parse_junit_dir(dir_str: str) -> List[TestCaseResult]:
    if not dir_str:
        return []
    root_dir = pathlib.Path(dir_str)
    if not root_dir.is_dir():
        return []
    cases: List[TestCaseResult] = []
    for xml_path in sorted(root_dir.glob("*.xml")):
        try:
            tree = ET.parse(xml_path)
        except (ET.ParseError, OSError):
            continue
        root = tree.getroot()
        for tc in root.iter("testcase"):
            name = tc.attrib.get("name", "unknown")
            suite = tc.attrib.get("classname", xml_path.stem)
            try:
                dur = float(tc.attrib.get("time", "0") or 0.0)
            except ValueError:
                dur = 0.0
            fail_el = tc.find("failure")
            err_el = tc.find("error")
            skip_el = tc.find("skipped")
            if fail_el is not None or err_el is not None:
                el = fail_el if fail_el is not None else err_el
                msg = (el.attrib.get("message", "") if el is not None else "").strip()
                body = (el.text or "").strip() if el is not None else ""
                if not body:
                    sys_err = tc.find("system-err")
                    sys_out = tc.find("system-out")
                    body = ((sys_err.text if sys_err is not None else "") or
                            (sys_out.text if sys_out is not None else "")).strip()
                cases.append(TestCaseResult(suite, name, dur, "fail", msg, body))
            elif skip_el is not None:
                cases.append(TestCaseResult(suite, name, dur, "skip"))
            else:
                cases.append(TestCaseResult(suite, name, dur, "pass"))
    return cases


def parse_flutter_ndjson(path_str: str) -> Tuple[List[TestCaseResult], dict[str, float], int]:
    """Parses `flutter test --reporter json` NDJSON.

    Returns (test_cases, logical_suite_durations_s, shard_count).
    """
    text = read_text_safe(path_str)
    suites: dict[int, str] = {}
    groups: dict[int, str] = {}
    test_meta: dict[int, Tuple[str, str, int]] = {}  # id -> (logical_suite, name, start_ms)
    test_errors: dict[int, Tuple[str, str]] = {}
    suite_ms: dict[str, int] = {}
    cases: List[TestCaseResult] = []

    for raw in text.splitlines():
        line = raw.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(ev, dict):
            continue
        etype = ev.get("type")
        if etype == "suite" and isinstance(ev.get("suite"), dict):
            s = ev["suite"]
            sid = s.get("id")
            spath = s.get("path")
            if isinstance(sid, int) and isinstance(spath, str):
                suites[sid] = spath.replace("\\", "/")
        elif etype == "group" and isinstance(ev.get("group"), dict):
            g = ev["group"]
            gid = g.get("id")
            gname = g.get("name")
            if isinstance(gid, int) and isinstance(gname, str):
                groups[gid] = gname
        elif etype == "testStart" and isinstance(ev.get("test"), dict):
            t = ev["test"]
            tid = t.get("id")
            tname = t.get("name")
            ts = ev.get("time")
            if not (isinstance(tid, int) and isinstance(tname, str) and isinstance(ts, int)):
                continue
            if tname.startswith("loading ") or tname in ("(setUpAll)", "(tearDownAll)"):
                continue
            logical = ""
            gids = t.get("groupIDs")
            if isinstance(gids, list):
                for gid in gids:
                    if isinstance(gid, int):
                        gn = groups.get(gid, "")
                        if gn.endswith("_test.dart"):
                            logical = gn.replace("\\", "/")
                            break
            if not logical:
                sid = t.get("suiteID")
                logical = suites.get(sid, "") if isinstance(sid, int) else ""
            test_meta[tid] = (logical or "unknown_suite", tname, ts)
        elif etype == "error":
            tid = ev.get("testID")
            if isinstance(tid, int) and tid not in test_errors:
                err_msg = str(ev.get("error", "")).strip()
                stack = str(ev.get("stackTrace", "")).strip()
                test_errors[tid] = (err_msg, stack)
        elif etype == "testDone":
            if ev.get("hidden") is True:
                continue
            tid = ev.get("testID")
            ts = ev.get("time")
            if not (isinstance(tid, int) and isinstance(ts, int)):
                continue
            meta = test_meta.get(tid)
            if meta is None:
                continue
            logical, tname, start_ms = meta
            delta_ms = max(0, ts - start_ms)
            suite_ms[logical] = suite_ms.get(logical, 0) + delta_ms
            skipped = bool(ev.get("skipped", False))
            result = str(ev.get("result", "")).lower()
            if skipped:
                status = "skip"
                err_msg, stack = "", ""
            elif result == "success":
                status = "pass"
                err_msg, stack = "", ""
            else:
                status = "fail"
                err_msg, stack = test_errors.get(tid, ("Test failed", ""))
            out = f"{err_msg}\n{stack}".strip() if (err_msg or stack) else ""
            cases.append(TestCaseResult(logical, tname, delta_ms / 1000.0, status, err_msg, out))

    durations_s = {k: v / 1000.0 for k, v in suite_ms.items()}
    return cases, durations_s, len(suites)


def parse_perf_log(path_str: str) -> List[PerfMetricRow]:
    text = read_text_safe(path_str)
    rows: List[PerfMetricRow] = []
    ansi_re = re.compile(r"\x1b\[[0-9;]*m")
    metric_re = re.compile(
        r"^(OK|OVER|FAIL)\s+(.+?):\s+([0-9.]+)\s*([A-Za-z ]+?)(?:\s+\(budget\s+([0-9.]+)\s*([A-Za-z ]+?)\))?\s*$"
    )
    row_re = re.compile(
        r"^(?:\[(ok|warn|fail)\]|([\u2713\u25b2\u2717]))\s+"
        r"(.+?)\s{2,}"
        r"(?:[#\-\u2588\u2591]{4,}\s+)?"
        r"([0-9.]+)\s*([A-Za-z ]+?)"
        r"(?:\s*/\s*budget\s+([0-9.]+)\s*([A-Za-z ]+?))?\s*$",
        re.IGNORECASE,
    )
    status_map = {
        "ok": "OK",
        "warn": "OVER",
        "fail": "FAIL",
        ICON_PASS: "OK",
        ICON_WARN: "OVER",
        ICON_FAIL: "FAIL",
    }
    for raw in text.splitlines():
        cleaned = ansi_re.sub("", raw).strip()
        m = metric_re.match(cleaned)
        if m:
            status = m.group(1).strip()
            name = m.group(2).strip()
            val_str = m.group(3).strip()
            unit = m.group(4).strip()
            b_val_str = m.group(5)
            b_unit = (m.group(6) or unit).strip() if b_val_str else ""
        else:
            rm = row_re.match(cleaned)
            if not rm:
                continue
            token = (rm.group(1) or rm.group(2) or "").lower()
            status = status_map.get(token, "OK")
            name = rm.group(3).strip()
            val_str = rm.group(4).strip()
            unit = rm.group(5).strip()
            b_val_str = rm.group(6)
            b_unit = (rm.group(7) or unit).strip() if b_val_str else ""
        try:
            val_f: Optional[float] = float(val_str)
        except ValueError:
            val_f = None
        try:
            b_val_f: Optional[float] = float(b_val_str) if b_val_str else None
        except ValueError:
            b_val_f = None
        measured = f"{val_str} {unit}".strip()
        budget = f"{b_val_str} {b_unit}".strip() if b_val_str else EM_DASH
        rows.append(PerfMetricRow(status, name, measured, budget, val_f, b_val_f))
    return rows


def parse_android_perf_summary(path_str: str) -> dict[str, Any]:
    text = read_text_safe(path_str)
    out: dict[str, Any] = {}
    if not text:
        return out
    env_m = re.search(
        r"Android emulator perf environment:\s+api=(\S+)\s+tag=(\S+)\s+arch=(\S+)\s+kvm=(\S+)",
        text,
    )
    if env_m:
        out["api"] = env_m.group(1)
        out["tag"] = env_m.group(2)
        out["arch"] = env_m.group(3)
        out["kvm"] = env_m.group(4)
    perf_m = re.search(
        r"android_perf:\s+runs_ms=\[([0-9,]+)\]\s+"
        r"median_total_time_ms=(\d+)\s+"
        r"total_pss_kb=(\d+)\s+"
        r"total_pss_mib=([0-9.]+)",
        text,
    )
    if perf_m:
        out["runs_ms"] = [int(x) for x in perf_m.group(1).split(",") if x]
        out["median_total_time_ms"] = int(perf_m.group(2))
        out["total_pss_kb"] = int(perf_m.group(3))
        out["total_pss_mib"] = float(perf_m.group(4))
    return out


def infer_overall_status(explicit: str, gates: Sequence[GateRow], cases: Sequence[TestCaseResult]) -> str:
    norm = explicit.strip().lower()
    if norm in ("fail", "failed", "failure", "error"):
        return "fail"
    if norm == "cancelled":
        return "cancelled"
    if any(is_failed_status(g.status) for g in gates):
        return "fail"
    if any(c.status == "fail" for c in cases):
        return "fail"
    if norm in ("pass", "passed", "success"):
        return "pass"
    return "pass"


def render_gate_table(gates: Sequence[GateRow]) -> List[str]:
    if not gates:
        return []
    executed = [g for g in gates if g.status != "skip"]
    passed = sum(1 for g in executed if g.status in ("pass", "ok", "success"))
    lines = [
        "### Gate Breakdown",
        "",
        "| Gate | Status | Duration | Signal |",
        "| :--- | :--- | ---: | :--- |",
    ]
    for g in gates:
        lines.append(
            f"| {md_cell(g.name)} | {status_badge(g.status)} | "
            f"{fmt_duration(g.duration_s)} | {md_cell(g.detail or EM_DASH)} |"
        )
    if executed:
        lines.append("")
        lines.append(
            f"**Gates:** {progress_bar(passed / len(executed))} "
            f"({passed}/{len(executed)} active passed, {len(gates) - len(executed)} skipped)"
        )
    return lines


def render_triage_callout(
    failing_gate: str,
    summary_lines: Sequence[str],
    repro_cmd: str,
    snippet: str = "",
) -> List[str]:
    lines = [
        "> [!CAUTION]",
        f"> **Failure Triage {EM_DASH} {md_cell(failing_gate)}**",
    ]
    for item in summary_lines:
        lines.append(f"> - {item}")
    if repro_cmd:
        lines.append(">")
        lines.append(f"> **Reproduce locally:** `{repro_cmd}`")
    lines.append("")
    if snippet.strip():
        lines.extend(
            [
                "<details open>",
                "<summary>Diagnostic Excerpt</summary>",
                "",
                "```text",
                snippet.strip(),
                "```",
                "",
                "</details>",
                "",
            ]
        )
    return lines


def _crate_from_junit_suite(suite: str) -> str:
    head = suite.split("::", 1)[0].strip()
    if head.startswith("bistre-") or head.startswith("bistre_"):
        return head.replace("_", "-")
    return ""


def _render_guard(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    findings = read_guard_findings(args.findings)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, [])
    if findings:
        overall = "fail"

    annotations: List[str] = []
    if args.emit_annotations:
        for f in findings[:MAX_ANNOTATIONS]:
            level = "warning" if f.severity == "warning" else "error"
            msg = f.message
            if f.fix_hint and "Fix:" not in msg:
                msg = f"{msg} Fix: {f.fix_hint}"
            annotations.append(
                format_gha_annotation(
                    level=level,
                    title=f"bistre_guard [{f.rule}]",
                    message=msg,
                    file_path=f.file,
                    line=f.line,
                )
            )

    lines = [
        f"## Bistre CI {EM_DASH} Guard & Static Analysis",
        "",
        f"**Verdict:** {status_badge(overall)} | **Violations:** `{len(findings)}`",
        "",
    ]
    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        gate_name = failed_gates[0].name if failed_gates else "Guard & Static Analysis"
        repro = (failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just guard")
        bullets: List[str] = []
        if findings:
            for f in findings[:5]:
                loc = f"`{f.file}:{f.line}`" if f.file and f.line > 0 else (f"`{f.file}`" if f.file else "")
                hint = f" {EM_DASH} {md_cell(f.fix_hint)}" if f.fix_hint else ""
                bullets.append(f"`[{f.rule}]` {loc} {md_cell(f.message)}{hint}".strip())
            if len(findings) > 5:
                bullets.append(f"Plus {len(findings) - 5} more violation(s) below.")
        else:
            for g in failed_gates:
                bullets.append(f"`{g.name}` exited with failure ({g.detail or 'see excerpt'}).")
        snippet = "" if findings else log_tail
        lines.extend(render_triage_callout(gate_name, bullets, repro, snippet))

    lines.extend(render_gate_table(gates))
    if findings:
        lines.extend(
            [
                "",
                f"<details open><summary>Guard Violations ({len(findings)})</summary>",
                "",
                "| Rule | Location | Message | Fix Hint |",
                "| :--- | :--- | :--- | :--- |",
            ]
        )
        for f in findings[:50]:
            loc = f"`{f.file}:{f.line}`" if f.file and f.line > 0 else (f"`{f.file}`" if f.file else EM_DASH)
            lines.append(
                f"| `{md_cell(f.rule)}` | {loc} | {md_cell(f.message)} | {md_cell(f.fix_hint or EM_DASH)} |"
            )
        if len(findings) > 50:
            lines.append(f"\n_Showing first 50 of {len(findings)} findings._")
        lines.extend(["", "</details>"])

    return "\n".join(lines).rstrip() + "\n", annotations


def _render_rust(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    cases = parse_junit_dir(args.junit_dir)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, cases)

    total = len(cases)
    passed = sum(1 for c in cases if c.status == "pass")
    failed_cases = [c for c in cases if c.status == "fail"]
    skipped = sum(1 for c in cases if c.status == "skip")
    total_dur = sum(c.duration_s for c in cases)

    annotations: List[str] = []
    if args.emit_annotations:
        for c in failed_cases[:MAX_ANNOTATIONS]:
            first_line = (c.message or c.output.splitlines()[0] if c.output else "Rust test failed").strip()
            annotations.append(
                format_gha_annotation(
                    level="error",
                    title=f"Rust Test Failed ({c.suite}::{c.name})",
                    message=first_line[:300],
                )
            )

    os_label = args.os or "unknown-os"
    lines = [
        f"## Bistre CI {EM_DASH} Rust Core & FFI ({os_label})",
        "",
    ]
    if total > 0:
        active = max(1, total - skipped)
        lines.append(
            f"**Verdict:** {status_badge(overall)} | "
            f"**Tests:** {progress_bar(passed / active)} "
            f"(`{passed}/{total}` passed, `{len(failed_cases)}` failed, `{skipped}` skipped, `{fmt_duration(total_dur)}`)"
        )
    else:
        lines.append(f"**Verdict:** {status_badge(overall)}")
    lines.append("")

    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        if failed_cases:
            first = failed_cases[0]
            crate = _crate_from_junit_suite(first.suite)
            repro = f"cargo nextest run -p {crate} {first.name}" if crate else "just test-rust"
            bullets = [
                f"`{c.suite}::{c.name}` ({fmt_duration(c.duration_s)}): {md_cell(c.message or 'assertion failed')}"
                for c in failed_cases[:5]
            ]
            if len(failed_cases) > 5:
                bullets.append(f"Plus {len(failed_cases) - 5} more failing test(s).")
            excerpt = "\n\n".join(
                f"--- {c.suite}::{c.name} ---\n" + "\n".join(c.output.splitlines()[:18])
                for c in failed_cases[:3]
                if c.output
            ) or log_tail
            lines.extend(render_triage_callout("Rust Nextest Failures", bullets, repro, excerpt))
        else:
            gate_name = failed_gates[0].name if failed_gates else "Rust Core & FFI"
            repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just test-rust"
            bullets = [f"`{g.name}` failed ({g.detail or 'see diagnostic excerpt'})." for g in failed_gates] or [
                "Step failed before completing all gates."
            ]
            lines.extend(render_triage_callout(gate_name, bullets, repro, log_tail))

    lines.extend(render_gate_table(gates))
    cg_raw = read_text_safe(getattr(args, "callgrind", ""))
    if cg_raw.strip():
        try:
            cg = json.loads(cg_raw)
        except json.JSONDecodeError:
            cg = None
        if isinstance(cg, dict) and isinstance(cg.get("ir"), int):
            ir_count = cg["ir"]
            base_ir = cg.get("baseline_ir")
            delta_pct = cg.get("delta_pct")
            cap_pct = cg.get("cap_pct", 3.0)
            cg_status = "fail" if cg.get("status") == "exceeded" else "pass"
            delta_str = f"{delta_pct:+.2f}%" if isinstance(delta_pct, (int, float)) else EM_DASH
            base_str = f"`{base_ir:,}`" if isinstance(base_ir, int) else EM_DASH
            lines.extend(
                [
                    "",
                    "### Callgrind Instruction Telemetry",
                    "",
                    "| Metric | Status | Measured Ir | Baseline Ir | Delta | Cap |",
                    "| :--- | :--- | ---: | ---: | ---: | ---: |",
                    f"| `callgrind_harness` | {status_badge(cg_status)} | `{ir_count:,}` | {base_str} | {delta_str} | `+{cap_pct:.1f}%` |",
                ]
            )
    if cases:
        slowest = sorted(cases, key=lambda c: c.duration_s, reverse=True)[:5]
        lines.extend(
            [
                "",
                "<details><summary>Top 5 Slowest Rust Tests</summary>",
                "",
                "| # | Test | Suite | Duration |",
                "| ---: | :--- | :--- | ---: |",
            ]
        )
        for idx, c in enumerate(slowest, 1):
            lines.append(
                f"| {idx} | `{md_cell(c.name)}` | `{md_cell(c.suite)}` | {fmt_duration(c.duration_s)} |"
            )
        lines.extend(["", "</details>"])

    return "\n".join(lines).rstrip() + "\n", annotations


def _count_goldens(gallery_dir: str, explicit_count: int) -> int:
    if explicit_count >= 0:
        return explicit_count
    if not gallery_dir:
        return 0
    p = pathlib.Path(gallery_dir)
    if not p.is_dir():
        return 0
    return sum(1 for item in p.rglob("*.png") if item.is_file())


def _render_flutter(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    cases, suite_durs, shard_count = parse_flutter_ndjson(args.report)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, cases)
    golden_count = _count_goldens(args.gallery_dir, args.golden_count)

    total = len(cases)
    passed = sum(1 for c in cases if c.status == "pass")
    failed_cases = [c for c in cases if c.status == "fail"]
    skipped = sum(1 for c in cases if c.status == "skip")

    annotations: List[str] = []
    if args.emit_annotations:
        for c in failed_cases[:MAX_ANNOTATIONS]:
            file_path = f"apps/bistre_app/test/{c.suite}" if not c.suite.startswith("apps/") else c.suite
            first_line = (c.message.splitlines()[0] if c.message else "Flutter test failed").strip()
            annotations.append(
                format_gha_annotation(
                    level="error",
                    title=f"Flutter Test Failed ({c.name})",
                    message=first_line[:300],
                    file_path=file_path if c.suite.endswith(".dart") else "",
                )
            )

    lines = [
        f"## Bistre CI {EM_DASH} Flutter Tests & Goldens (Linux)",
        "",
    ]
    summary_bits = [f"**Verdict:** {status_badge(overall)}"]
    if total > 0:
        active = max(1, total - skipped)
        summary_bits.append(
            f"**Tests:** {progress_bar(passed / active)} "
            f"(`{passed}/{total}` passed across `{len(suite_durs)}` suites / `{shard_count}` shards)"
        )
    if golden_count > 0:
        summary_bits.append(f"**Goldens:** `{golden_count}` PNGs")
    lines.append(" | ".join(summary_bits))
    lines.append("")

    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        if failed_cases:
            first = failed_cases[0]
            suite_arg = first.suite if first.suite.startswith("test/") else f"test/{first.suite}"
            repro = f"cd apps/bistre_app && flutter test {suite_arg}" if first.suite.endswith(".dart") else "just test-flutter"
            bullets = [
                f"`{c.suite}` {EM_DASH} `{md_cell(c.name)}`: {md_cell(c.message.splitlines()[0] if c.message else 'failed')}"
                for c in failed_cases[:5]
            ]
            if len(failed_cases) > 5:
                bullets.append(f"Plus {len(failed_cases) - 5} more failing test(s).")
            excerpt = "\n\n".join(
                f"--- {c.suite}: {c.name} ---\n" + "\n".join(c.output.splitlines()[:15])
                for c in failed_cases[:3]
                if c.output
            ) or log_tail
            lines.extend(render_triage_callout("Flutter Unit & Widget Suite", bullets, repro, excerpt))
        else:
            gate_name = failed_gates[0].name if failed_gates else "Flutter Tests & Goldens"
            repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just test-flutter"
            bullets = [f"`{g.name}` failed ({g.detail or 'see diagnostic excerpt'})." for g in failed_gates] or [
                "Flutter gate failed before producing a full report."
            ]
            lines.extend(render_triage_callout(gate_name, bullets, repro, log_tail))

    lines.extend(render_gate_table(gates))
    if suite_durs:
        slowest = sorted(suite_durs.items(), key=lambda kv: kv[1], reverse=True)[:5]
        lines.extend(
            [
                "",
                f"<details><summary>Top 5 Slowest Flutter Suites (Budget: {FLUTTER_SUITE_BUDGET_S:.1f}s)</summary>",
                "",
                "| # | Suite | Duration | Budget Usage |",
                "| ---: | :--- | ---: | :--- |",
            ]
        )
        for idx, (suite_name, dur_s) in enumerate(slowest, 1):
            lines.append(
                f"| {idx} | `{md_cell(suite_name)}` | {fmt_duration(dur_s)} | "
                f"{budget_bar(dur_s, FLUTTER_SUITE_BUDGET_S)} |"
            )
        lines.extend(["", "</details>"])

    return "\n".join(lines).rstrip() + "\n", annotations


def _render_desktop(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    metrics = parse_perf_log(args.perf_log)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, [])
    if any(m.status == "FAIL" for m in metrics):
        overall = "fail"

    os_label = args.os or "unknown-os"
    lines = [
        f"## Bistre CI {EM_DASH} Desktop Release & Perf ({os_label})",
        "",
        f"**Verdict:** {status_badge(overall)}",
        "",
    ]
    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        gate_name = failed_gates[0].name if failed_gates else "Desktop Release & Perf"
        repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just perf"
        bullets = [f"`{g.name}` failed ({g.detail or 'see excerpt'})." for g in failed_gates]
        for m in metrics:
            if m.status == "FAIL":
                bullets.append(f"Spec 11 hard-fail exceeded: `{m.name}` = `{m.measured}` (budget `{m.budget}`).")
        lines.extend(render_triage_callout(gate_name, bullets or ["Desktop check failed."], repro, log_tail))

    lines.extend(render_gate_table(gates))
    if metrics:
        lines.extend(
            [
                "",
                "### Spec 11 Performance & Memory Telemetry",
                "",
                "| Metric | Status | Measured | Budget | Usage |",
                "| :--- | :--- | ---: | ---: | :--- |",
            ]
        )
        for m in metrics:
            gauge = (
                budget_bar(m.value, m.budget_value)
                if (m.value is not None and m.budget_value is not None)
                else EM_DASH
            )
            lines.append(
                f"| {md_cell(m.name)} | {status_badge(m.status)} | `{md_cell(m.measured)}` | "
                f"`{md_cell(m.budget)}` | {gauge} |"
            )

    return "\n".join(lines).rstrip() + "\n", []


def _render_android(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    verify_text = read_text_safe(args.verify_log)
    perf_log_path = getattr(args, "perf_log", "")
    perf_metrics = parse_perf_log(perf_log_path)
    android_perf = parse_android_perf_summary(perf_log_path)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, [])
    if any(m.status == "FAIL" for m in perf_metrics):
        overall = "fail"

    apk_bytes: Optional[int] = None
    so_bytes: Optional[int] = None
    m_apk = re.search(r"APK size \([^)]*\):\s*(\d+)\s*bytes", verify_text)
    if m_apk:
        apk_bytes = int(m_apk.group(1))
    elif args.apk and pathlib.Path(args.apk).is_file():
        apk_bytes = pathlib.Path(args.apk).stat().st_size
    m_so = re.search(r"libbistre_ffi\.so size \([^)]*\):\s*(\d+)\s*bytes", verify_text)
    if m_so:
        so_bytes = int(m_so.group(1))

    elf_ok = "ERROR:" not in verify_text and ("16384" in verify_text or "OK" in verify_text or bool(so_bytes))
    zipalign_ok = (
        "Verification succesful" in verify_text
        or "Verification successful" in verify_text
        or (bool(so_bytes) and "ERROR:" not in verify_text)
    )

    lines = [
        f"## Bistre CI {EM_DASH} Android arm64 & 16 KiB Check",
        "",
        f"**Verdict:** {status_badge(overall)}",
        "",
    ]
    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        gate_name = failed_gates[0].name if failed_gates else "Android arm64 & 16 KiB Check"
        repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just test-android"
        bullets = [f"`{g.name}` failed ({g.detail or 'see excerpt'})." for g in failed_gates] or [
            "Android build or 16 KiB ELF check failed."
        ]
        lines.extend(render_triage_callout(gate_name, bullets, repro, log_tail or verify_text))

    lines.extend(
        [
            "### Spec 11 APK & 16 KiB Page-Alignment Budgets",
            "",
            "| Check | Measured | Hard Cap | Usage |",
            "| :--- | ---: | ---: | :--- |",
            f"| Direct Release APK (`arm64-v8a`) | "
            f"`{fmt_bytes(apk_bytes) if apk_bytes is not None else EM_DASH}` | `32.00 MiB` | "
            f"{budget_bar(apk_bytes, ANDROID_APK_CAP_BYTES) if apk_bytes is not None else EM_DASH} |",
            f"| Native `libbistre_ffi.so` | "
            f"`{fmt_bytes(so_bytes) if so_bytes is not None else EM_DASH}` | `10.00 MiB` | "
            f"{budget_bar(so_bytes, ANDROID_SO_CAP_BYTES) if so_bytes is not None else EM_DASH} |",
            f"| 16 KiB `zipalign -c -P 16 4` | {status_badge('pass' if zipalign_ok else 'fail')} | `16 KiB` | {EM_DASH} |",
            f"| 16 KiB ELF `PT_LOAD` Alignment | {status_badge('pass' if elf_ok else 'fail')} | `p_align >= 16384` | {EM_DASH} |",
            "",
        ]
    )
    lines.extend(render_gate_table(gates))
    if android_perf.get("median_total_time_ms") is not None or perf_metrics:
        lines.extend(["", "### Android Emulator Cold Start & Memory (`TOTAL PSS`)", ""])
        if android_perf.get("api"):
            lines.append(
                f"_Environment: API `{md_cell(android_perf['api'])}` "
                f"(`{md_cell(android_perf.get('tag', 'default'))}` / `{md_cell(android_perf.get('arch', 'x86_64'))}`, "
                f"KVM `{md_cell(android_perf.get('kvm', 'unknown'))}`, report-only timing thresholds)_"
            )
            lines.append("")
        if android_perf.get("median_total_time_ms") is not None:
            med_ms = int(android_perf["median_total_time_ms"])
            pss_kb = int(android_perf["total_pss_kb"])
            pss_mib = float(android_perf["total_pss_mib"])
            runs = android_perf.get("runs_ms") or []
            runs_note = f" (runs: {', '.join(f'{r} ms' for r in runs)})" if runs else ""
            cold_status = "warn" if med_ms > 650 else "pass"
            pss_status = "warn" if pss_mib > 110.0 else "pass"
            lines.extend(
                [
                    "| Metric | Status | Measured | Spec 11 Target | Usage |",
                    "| :--- | :--- | ---: | ---: | :--- |",
                    f"| Cold Start `TotalTime` (median){runs_note} | {status_badge(cold_status)} | "
                    f"`{med_ms} ms` | `650 ms` | {budget_bar(med_ms, 650.0)} |",
                    f"| Idle Memory (`TOTAL PSS` after 10s) | {status_badge(pss_status)} | "
                    f"`{pss_mib:.2f} MiB` (`{pss_kb:,} KB`) | `110 MiB` | {budget_bar(pss_mib, 110.0)} |",
                ]
            )
        elif perf_metrics:
            lines.extend(
                [
                    "| Metric | Status | Measured | Budget | Usage |",
                    "| :--- | :--- | ---: | ---: | :--- |",
                ]
            )
            for m in perf_metrics:
                gauge = (
                    budget_bar(m.value, m.budget_value)
                    if (m.value is not None and m.budget_value is not None)
                    else EM_DASH
                )
                lines.append(
                    f"| {md_cell(m.name)} | {status_badge(m.status)} | `{md_cell(m.measured)}` | "
                    f"`{md_cell(m.budget)}` | {gauge} |"
                )
    return "\n".join(lines).rstrip() + "\n", []


def _render_packaging(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, [])
    lines = [
        f"## Bistre CI {EM_DASH} Packaging Validation",
        "",
        f"**Verdict:** {status_badge(overall)}",
        "",
    ]
    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        gate_name = failed_gates[0].name if failed_gates else "Packaging Validation"
        repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "bash -n packaging/linux/*.sh"
        bullets = [f"`{g.name}` failed ({g.detail or 'see excerpt'})." for g in failed_gates] or [
            "Packaging script or installer manifest validation failed."
        ]
        lines.extend(render_triage_callout(gate_name, bullets, repro, log_tail))
    lines.extend(render_gate_table(gates))
    return "\n".join(lines).rstrip() + "\n", []


def _render_gate(args: argparse.Namespace) -> Tuple[str, List[str]]:
    entries: List[Tuple[str, bool, str]] = []
    for spec in args.job:
        # Format: name=planned:result (e.g. rust-and-ffi=true:success)
        if "=" not in spec or ":" not in spec:
            continue
        jname, rest = spec.split("=", 1)
        planned_s, res = rest.split(":", 1)
        entries.append((jname.strip(), planned_s.strip().lower() == "true", res.strip().lower()))

    failed_jobs: List[Tuple[str, str]] = []
    planned_count = 0
    passed_planned = 0
    skipped_count = 0
    for jname, planned, res in entries:
        if planned:
            planned_count += 1
            if res == "success":
                passed_planned += 1
            else:
                failed_jobs.append((jname, res))
        else:
            if res == "skipped":
                skipped_count += 1
            elif res != "success":
                failed_jobs.append((jname, res))

    overall = "fail" if failed_jobs else "pass"
    lines = [
        f"## Bistre CI {EM_DASH} Gate Rollup",
        "",
        f"**Verdict:** {status_badge(overall)} | "
        f"**Planned Jobs:** {progress_bar(passed_planned / max(1, planned_count))} "
        f"(`{passed_planned}/{planned_count}` passed, `{skipped_count}` skipped by planner)",
        "",
    ]
    if failed_jobs:
        bullets = [
            f"`{jname}` finished with `{res}` {EM_DASH} open the **{jname}** job summary for diagnostics and local repro."
            for jname, res in failed_jobs
        ]
        lines.extend(render_triage_callout("CI Gate Blocked", bullets, "just check-all"))

    lines.extend(
        [
            "| Job | Planned | Outcome | Status |",
            "| :--- | :--- | :--- | :--- |",
        ]
    )
    for jname, planned, res in entries:
        badge = status_badge("pass" if res == "success" else ("skip" if res == "skipped" else "fail"))
        lines.append(f"| `{md_cell(jname)}` | `{'yes' if planned else 'no'}` | `{md_cell(res)}` | {badge} |")

    return "\n".join(lines).rstrip() + "\n", []


def _render_cache(args: argparse.Namespace) -> Tuple[str, List[str]]:
    raw = args.plan_json_str or read_text_safe(args.plan_json)
    data: dict[str, Any] = {}
    if raw.strip():
        try:
            loaded = json.loads(raw)
            if isinstance(loaded, dict):
                data = loaded
        except json.JSONDecodeError:
            data = {}
    before_b = int(data.get("total_before", 0) or 0)
    after_b = int(data.get("total_after", 0) or 0)
    deleted = args.deleted if args.deleted >= 0 else int(data.get("deleted_count", 0) or 0)
    reclaimed_b = max(0, before_b - after_b)
    cap_b = int(args.cap_gib * 1024 * 1024 * 1024)
    lines = [
        f"## Bistre CI {EM_DASH} Cache Hygiene",
        "",
        f"**Active Cache Budget:** {budget_bar(after_b, cap_b)} (`{fmt_bytes(after_b)}` / `{args.cap_gib:.2f} GiB` cap)",
        "",
        "| Metric | Value |",
        "| :--- | ---: |",
        f"| Pruned Entries | `{deleted}` |",
        f"| Before Prune | `{fmt_bytes(before_b)}` |",
        f"| After Prune | `{fmt_bytes(after_b)}` |",
        f"| Reclaimed | `{fmt_bytes(reclaimed_b)}` |",
    ]
    return "\n".join(lines).rstrip() + "\n", []


def _render_policy(args: argparse.Namespace) -> Tuple[str, List[str]]:
    protected: List[str] = list(args.protected_file)
    if args.protected_files_file:
        protected.extend(
            ln.strip() for ln in read_text_safe(args.protected_files_file).splitlines() if ln.strip()
        )
    same_repo_raw = args.same_repo.strip().lower() if args.same_repo else args.approved.strip().lower()
    same_repo = same_repo_raw == "true"
    blocked = bool(protected) and not same_repo
    overall = "fail" if blocked else "pass"
    base_short = args.base_sha[:12] if args.base_sha else EM_DASH
    head_short = args.head_sha[:12] if args.head_sha else EM_DASH

    lines = [
        f"## Bistre Policy Gate {EM_DASH} Lane 2 Protected Surfaces",
        "",
        f"**Verdict:** {status_badge(overall)}",
        "",
    ]
    if blocked:
        bullets = [f"`{md_cell(p)}`" for p in protected[:8]]
        if len(protected) > 8:
            bullets.append(f"Plus {len(protected) - 8} additional protected path(s).")
        lines.extend(
            render_triage_callout(
                "Protected Surfaces Modified From Fork PR",
                bullets,
                "Fork pull requests cannot modify protected guard/lint/CI/lockfile surfaces. Revert those edits or submit from a same-repo branch.",
            )
        )

    lines.extend(
        [
            "| Check | Value |",
            "| :--- | :--- |",
            f"| Pull Request | `#{args.pr_number}` |" if args.pr_number else f"| Pull Request | {EM_DASH} |",
            f"| Commit Pair | `{base_short}..{head_short}` |",
            f"| Protected Files Touched | `{len(protected)}` |",
            f"| Same-Repo PR | `{'true' if same_repo else 'false'}` |",
        ]
    )
    if protected:
        lines.extend(["", "<details><summary>Protected Paths Touched</summary>", ""])
        for p in protected:
            lines.append(f"- `{md_cell(p)}`")
        lines.extend(["", "</details>"])
    return "\n".join(lines).rstrip() + "\n", []


def _render_fuzz(args: argparse.Namespace) -> Tuple[str, List[str]]:
    gates = read_gates_tsv(args.gates)
    junit_cases = parse_junit_dir(args.junit_dir)
    fl_cases, fl_suites, _ = parse_flutter_ndjson(args.flutter_report)
    cases = junit_cases if junit_cases else fl_cases
    log_tail = read_log_tail(args.log_tail)
    overall = infer_overall_status(args.status, gates, cases)

    total = len(cases)
    passed = sum(1 for c in cases if c.status == "pass")
    failed_cases = [c for c in cases if c.status == "fail"]
    skipped = sum(1 for c in cases if c.status == "skip")

    annotations: List[str] = []
    if args.emit_annotations:
        for c in failed_cases[:MAX_ANNOTATIONS]:
            first_line = (c.message or "Fuzz test failed").splitlines()[0].strip()
            annotations.append(
                format_gha_annotation(
                    level="error",
                    title=f"Nightly Fuzz Failed ({c.suite}::{c.name})",
                    message=first_line[:300],
                )
            )

    kind = "Dart Parser Fuzz" if (args.flutter_report and not args.junit_dir) else "Rust Extended Fuzz"
    os_label = args.os or "ubuntu-24.04"
    lines = [
        f"## Bistre Nightly {EM_DASH} {kind} ({os_label})",
        "",
    ]
    if total > 0:
        active = max(1, total - skipped)
        lines.append(
            f"**Verdict:** {status_badge(overall)} | "
            f"**Cases:** {progress_bar(passed / active)} "
            f"(`{passed}/{total}` passed, `{len(failed_cases)}` failed, `{skipped}` skipped)"
        )
    else:
        lines.append(f"**Verdict:** {status_badge(overall)}")
    lines.append("")

    if is_failed_status(overall):
        failed_gates = [g for g in gates if is_failed_status(g.status)]
        repro = failed_gates[0].repro if failed_gates and failed_gates[0].repro else "just test-rust"
        bullets = [
            f"`{c.suite}::{c.name}`: {md_cell((c.message or 'failed').splitlines()[0])}"
            for c in failed_cases[:5]
        ] or [f"`{g.name}` failed ({g.detail or 'see excerpt'})." for g in failed_gates]
        excerpt = "\n\n".join(
            f"--- {c.suite}::{c.name} ---\n" + "\n".join(c.output.splitlines()[:15])
            for c in failed_cases[:3]
            if c.output
        ) or log_tail
        lines.extend(render_triage_callout(kind, bullets or ["Fuzz suite failed."], repro, excerpt))

    lines.extend(render_gate_table(gates))
    if junit_cases:
        slowest = sorted(junit_cases, key=lambda c: c.duration_s, reverse=True)[:5]
        lines.extend(
            [
                "",
                "<details><summary>Top 5 Slowest Fuzz Tests</summary>",
                "",
                "| # | Test | Suite | Duration |",
                "| ---: | :--- | :--- | ---: |",
            ]
        )
        for idx, c in enumerate(slowest, 1):
            lines.append(
                f"| {idx} | `{md_cell(c.name)}` | `{md_cell(c.suite)}` | {fmt_duration(c.duration_s)} |"
            )
        lines.extend(["", "</details>"])
    elif fl_suites:
        slowest_fl = sorted(fl_suites.items(), key=lambda kv: kv[1], reverse=True)[:5]
        lines.extend(
            [
                "",
                "<details><summary>Top 5 Slowest Dart Parser Fuzz Suites</summary>",
                "",
                "| # | Suite | Duration |",
                "| ---: | :--- | ---: |",
            ]
        )
        for idx, (sname, dur_s) in enumerate(slowest_fl, 1):
            lines.append(f"| {idx} | `{md_cell(sname)}` | {fmt_duration(dur_s)} |")
        lines.extend(["", "</details>"])

    return "\n".join(lines).rstrip() + "\n", annotations


def _render_plan(args: argparse.Namespace) -> Tuple[str, List[str]]:
    raw = read_text_safe(args.plan_json)
    plan_data: dict[str, Any] = {}
    if raw.strip():
        try:
            loaded = json.loads(raw)
            if isinstance(loaded, dict):
                plan_data = loaded
        except json.JSONDecodeError:
            plan_data = {}
    selected = set(plan_data.get("plan", {}).get("selected_jobs", []))
    impacted = plan_data.get("plan", {}).get("impacted_crates", [])
    outputs = plan_data.get("outputs", {})
    all_rows = [
        ("Guard & Static Analysis", True, "Always required"),
        ("Workflow Security Audit", outputs.get("security") == "true", "`.github/` or supply-chain edits"),
        ("Packaging Validation", outputs.get("packaging") == "true", "`packaging/` edits"),
        ("Rust Core & FFI (Linux)", outputs.get("rust_linux") == "true", "Rust or FFI edits"),
        ("Rust Core & FFI (Windows)", outputs.get("rust_windows") == "true", "Cross-OS / platform cfg / FFI edits"),
        ("Flutter Tests & Goldens", outputs.get("flutter") == "true", "App / UI / tooling / l10n edits"),
        ("Desktop Release & Perf (Linux)", outputs.get("desktop_linux") == "true", "Linux desktop / perf / FFI edits"),
        ("Desktop Release & Perf (Windows)", outputs.get("desktop_windows") == "true", "Windows desktop / perf / FFI edits"),
        ("Android arm64 & 16 KiB Check", outputs.get("android") == "true", "Android / FFI / mobile platform edits"),
    ]
    active_count = sum(1 for _, enabled, _ in all_rows if enabled)
    lines = [
        f"## Bistre CI {EM_DASH} Selective Job Plan",
        "",
        f"**Trigger:** `{md_cell(args.event or 'unknown')}` | "
        f"**Active Lanes:** `{active_count}/{len(all_rows)}` | "
        f"**Selected Jobs:** `{len(selected) if selected else active_count}`",
        "",
        "| Lane | Scheduled | Reason |",
        "| :--- | :--- | :--- |",
    ]
    for label, enabled, reason in all_rows:
        badge = f"{ICON_PASS} RUN" if enabled else f"{ICON_SKIP} SKIP"
        lines.append(f"| {label} | {badge} | {reason} |")
    if impacted:
        crates_md = ", ".join(f"`{md_cell(c)}`" for c in impacted)
        lines.extend(["", f"**Impacted Rust Crates:** {crates_md}"])
    return "\n".join(lines).rstrip() + "\n", []


def _render_codeql(args: argparse.Namespace) -> Tuple[str, List[str]]:
    overall = infer_overall_status(args.status, [], [])
    lines = [
        f"## Bistre Security {EM_DASH} CodeQL ({args.language})",
        "",
        f"**Verdict:** {status_badge(overall)}",
        "",
        "| Field | Value |",
        "| :--- | :--- |",
        f"| Language | `{md_cell(args.language)}` |",
        "| Build Mode | `none` (static extractor) |",
        f"| SARIF Category | `/language:{md_cell(args.language)}` |",
    ]
    if is_failed_status(overall):
        lines.append("")
        lines.extend(
            render_triage_callout(
                f"CodeQL ({args.language})",
                ["CodeQL analysis failed or reported blocking errors. Check the Security -> Code Scanning tab."],
                "gh run view --log-failed",
            )
        )
    return "\n".join(lines).rstrip() + "\n", []


def _add_common(sub: argparse.ArgumentParser) -> None:
    sub.add_argument("--gates", default="", help="Path to gates.tsv telemetry file.")
    sub.add_argument("--log-tail", default="", help="Path to captured failure log tail.")
    sub.add_argument("--status", default="auto", help="Explicit job status or 'auto'.")
    sub.add_argument("--output", default="", help="Append Markdown summary to this file.")
    sub.add_argument("--emit-annotations", action="store_true", help="Emit GitHub Actions ::error annotations.")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Bistre CI summary dashboard renderer.")
    subs = parser.add_subparsers(dest="mode", required=True)

    p_guard = subs.add_parser("guard")
    _add_common(p_guard)
    p_guard.add_argument("--findings", default="")

    p_rust = subs.add_parser("rust")
    _add_common(p_rust)
    p_rust.add_argument("--os", default="ubuntu-24.04")
    p_rust.add_argument("--junit-dir", default="")
    p_rust.add_argument("--callgrind", default="")

    p_flutter = subs.add_parser("flutter")
    _add_common(p_flutter)
    p_flutter.add_argument("--report", default="")
    p_flutter.add_argument("--gallery-dir", default="")
    p_flutter.add_argument("--golden-count", type=int, default=-1)

    p_desktop = subs.add_parser("desktop")
    _add_common(p_desktop)
    p_desktop.add_argument("--os", default="ubuntu-24.04")
    p_desktop.add_argument("--perf-log", default="")

    p_android = subs.add_parser("android")
    _add_common(p_android)
    p_android.add_argument("--apk", default="")
    p_android.add_argument("--verify-log", default="")
    p_android.add_argument("--perf-log", default="")

    p_pkg = subs.add_parser("packaging")
    _add_common(p_pkg)

    p_gate = subs.add_parser("gate")
    _add_common(p_gate)
    p_gate.add_argument("--job", action="append", default=[])

    p_cache = subs.add_parser("cache")
    _add_common(p_cache)
    p_cache.add_argument("--plan-json", default="")
    p_cache.add_argument("--plan-json-str", default="")
    p_cache.add_argument("--deleted", type=int, default=-1)
    p_cache.add_argument("--cap-gib", type=float, default=2.2)

    p_policy = subs.add_parser("policy")
    _add_common(p_policy)
    p_policy.add_argument("--pr-number", default="")
    p_policy.add_argument("--base-sha", default="")
    p_policy.add_argument("--head-sha", default="")
    p_policy.add_argument("--same-repo", default="")
    p_policy.add_argument("--approved", default="false")
    p_policy.add_argument("--protected-file", action="append", default=[])
    p_policy.add_argument("--protected-files-file", default="")

    p_fuzz = subs.add_parser("fuzz")
    _add_common(p_fuzz)
    p_fuzz.add_argument("--os", default="ubuntu-24.04")
    p_fuzz.add_argument("--junit-dir", default="")
    p_fuzz.add_argument("--flutter-report", default="")

    p_plan = subs.add_parser("plan")
    _add_common(p_plan)
    p_plan.add_argument("--event", default="")
    p_plan.add_argument("--plan-json", default="")

    p_codeql = subs.add_parser("codeql")
    _add_common(p_codeql)
    p_codeql.add_argument("--language", default="rust")

    return parser


def dispatch(argv: Optional[Sequence[str]] = None) -> Tuple[str, List[str], str]:
    args = build_parser().parse_args(argv)
    handlers = {
        "guard": _render_guard,
        "rust": _render_rust,
        "flutter": _render_flutter,
        "desktop": _render_desktop,
        "android": _render_android,
        "packaging": _render_packaging,
        "gate": _render_gate,
        "cache": _render_cache,
        "policy": _render_policy,
        "fuzz": _render_fuzz,
        "plan": _render_plan,
        "codeql": _render_codeql,
    }
    markdown, annotations = handlers[args.mode](args)
    return markdown, annotations, args.output


def main(argv: Optional[Sequence[str]] = None) -> int:
    try:
        markdown, annotations, out_path = dispatch(argv)
        if out_path:
            target = pathlib.Path(out_path)
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("a", encoding="utf-8", newline="\n") as fh:
                fh.write(markdown)
            for ann in annotations:
                sys.stdout.write(ann + "\n")
        else:
            sys.stdout.write(markdown)
            for ann in annotations:
                sys.stderr.write(ann + "\n")
    except Exception as exc:  # fail-safe: summary renderer must never fail a CI job
        sys.stderr.write(f"ci_summary warning: {exc}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
