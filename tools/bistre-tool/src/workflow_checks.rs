//! Deterministic check ensuring `docs/CI_AND_RELEASE.md` never lists `main`-only
//! or nightly-only workflow jobs as `pull_request` checks.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::doc_checks::extract_inline_code_spans;
use crate::io_util::read_string_opt;

const CI_DOC_REL: &str = "docs/CI_AND_RELEASE.md";
const FALLBACK_NON_PR_CHECKS: &[&str] = &["codeql", "mutation testing", "cargo-mutants"];

#[derive(Default)]
struct WorkflowInventory {
    pr_job_ids: BTreeSet<String>,
    non_pr_job_ids: BTreeSet<String>,
    pr_display_names: BTreeSet<String>,
    non_pr_display_names: BTreeSet<String>,
}

/// Verifies `docs/CI_AND_RELEASE.md` does not list `main`-only, nightly-only,
/// release-only, or absent security/mutation jobs in its `pull_request` sections.
pub fn check_workflow_doc_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(doc_text) = read_string_opt(&repo_root.join(CI_DOC_REL)) else {
        return;
    };
    let inventory = collect_workflow_inventory(repo_root);
    let non_pr_ids: BTreeSet<String> = inventory
        .non_pr_job_ids
        .difference(&inventory.pr_job_ids)
        .cloned()
        .collect();
    let mut non_pr_names: BTreeSet<String> = inventory
        .non_pr_display_names
        .difference(&inventory.pr_display_names)
        .cloned()
        .collect();
    for &fallback in FALLBACK_NON_PR_CHECKS {
        if !inventory.pr_display_names.contains(fallback)
            && !inventory.pr_job_ids.contains(fallback)
        {
            non_pr_names.insert(fallback.to_owned());
        }
    }
    scan_ci_doc_pr_sections(&doc_text, &non_pr_ids, &non_pr_names, findings);
}

fn collect_workflow_inventory(repo_root: &Path) -> WorkflowInventory {
    let mut inv = WorkflowInventory::default();
    let wf_dir = repo_root.join(".github/workflows");
    let Ok(entries) = std::fs::read_dir(wf_dir) else {
        return inv;
    };
    let mut paths: Vec<_> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("yml") || e.eq_ignore_ascii_case("yaml"))
        })
        .collect();
    paths.sort();

    for path in paths {
        let Some(text) = read_string_opt(&path) else {
            continue;
        };
        parse_workflow_file(&text, &mut inv);
    }
    inv
}

fn parse_workflow_file(text: &str, inv: &mut WorkflowInventory) {
    let triggers_pr = workflow_triggers_pull_request(text);
    let workflow_name = parse_top_level_name(text);
    if !triggers_pr
        && let Some(ref wf_name) = workflow_name
        && wf_name.len() >= 4
    {
        inv.non_pr_display_names
            .insert(wf_name.to_ascii_lowercase());
    }

    for (job_id, job_name, if_expr) in parse_workflow_jobs(text) {
        let runs_on_pr = triggers_pr && if_expr.as_deref().is_none_or(expr_allows_pull_request);
        let norm_name = job_name.as_deref().and_then(normalize_display_name);
        if runs_on_pr {
            inv.pr_job_ids.insert(job_id);
            if let Some(name) = norm_name {
                inv.pr_display_names.insert(name);
            }
        } else {
            inv.non_pr_job_ids.insert(job_id);
            if let Some(name) = norm_name {
                inv.non_pr_display_names.insert(name);
            }
        }
    }
}

fn parse_top_level_name(text: &str) -> Option<String> {
    for line in text.lines() {
        if line.starts_with([' ', '\t']) {
            continue;
        }
        if let Some(rest) = line.strip_prefix("name:") {
            let cleaned = clean_yaml_scalar(rest);
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
        }
    }
    None
}

fn workflow_triggers_pull_request(text: &str) -> bool {
    let mut in_on = false;
    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if indent == 0 {
            if let Some(rest) = trimmed.strip_prefix("on:") {
                let inline = rest.trim();
                if inline.is_empty() || inline.starts_with('#') {
                    in_on = true;
                } else {
                    return inline.contains("pull_request");
                }
            } else {
                in_on = false;
            }
            continue;
        }
        if in_on && indent == 2 {
            if trimmed.starts_with("pull_request:") || trimmed.starts_with("pull_request_target:") {
                return true;
            }
            if let Some(item) = trimmed.strip_prefix('-') {
                let ev = clean_yaml_scalar(item);
                if ev == "pull_request" || ev == "pull_request_target" {
                    return true;
                }
            }
        }
    }
    false
}

fn parse_workflow_jobs(text: &str) -> Vec<(String, Option<String>, Option<String>)> {
    let mut jobs = Vec::new();
    let mut in_jobs = false;
    let mut current: Option<(String, Option<String>, Option<String>)> = None;
    let mut collecting_if_indent: Option<usize> = None;

    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();

        if let Some(block_indent) = collecting_if_indent {
            if indent > block_indent {
                if let Some((_, _, Some(ref mut expr))) = current {
                    if !expr.is_empty() {
                        expr.push(' ');
                    }
                    expr.push_str(trimmed);
                }
                continue;
            }
            collecting_if_indent = None;
        }

        if indent == 0 {
            if let Some(job) = current.take() {
                jobs.push(job);
            }
            in_jobs = trimmed == "jobs:" || trimmed.starts_with("jobs: #");
            continue;
        }
        if !in_jobs {
            continue;
        }
        if indent == 2
            && let Some(job_id) = trimmed.strip_suffix(':')
            && is_yaml_job_id(job_id)
        {
            if let Some(job) = current.take() {
                jobs.push(job);
            }
            current = Some((job_id.to_owned(), None, None));
            continue;
        }
        if indent == 4
            && let Some((_, ref mut name, ref mut if_expr)) = current
        {
            if let Some(rest) = trimmed.strip_prefix("name:") {
                let cleaned = clean_yaml_scalar(rest);
                if !cleaned.is_empty() {
                    *name = Some(cleaned);
                }
            } else if let Some(rest) = trimmed.strip_prefix("if:") {
                let val = rest.trim();
                if matches!(val, ">" | ">-" | "|" | "|-") {
                    *if_expr = Some(String::new());
                    collecting_if_indent = Some(indent);
                } else {
                    *if_expr = Some(clean_yaml_scalar(val));
                }
            }
        }
    }
    if let Some(job) = current {
        jobs.push(job);
    }
    jobs
}

fn is_yaml_job_id(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn normalize_display_name(raw: &str) -> Option<String> {
    let base = raw.split("${{").next().unwrap_or(raw);
    let cleaned = base.trim().trim_end_matches('(').trim();
    if cleaned.len() >= 4 {
        Some(cleaned.to_ascii_lowercase())
    } else {
        None
    }
}

/// Evaluates whether a GitHub Actions job `if:` expression can be true on `pull_request`.
pub(crate) fn expr_allows_pull_request(expr: &str) -> bool {
    let unwrapped = unwrap_gha_expr(expr.trim());
    let trimmed = strip_outer_parens(unwrapped);
    let or_parts = split_top_level(trimmed, "||");
    if or_parts.len() > 1 {
        return or_parts.iter().any(|p| expr_allows_pull_request(p));
    }
    let and_parts = split_top_level(trimmed, "&&");
    if and_parts.len() > 1 {
        return and_parts.iter().all(|p| expr_allows_pull_request(p));
    }
    if let Some(negated) = trimmed.strip_prefix('!') {
        let inner_compact: String = strip_outer_parens(negated.trim())
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect();
        if matches_event_eq(&inner_compact, "pull_request")
            || matches_event_eq(&inner_compact, "pull_request_target")
        {
            return false;
        }
    }
    atom_allows_pull_request(trimmed)
}

fn unwrap_gha_expr(s: &str) -> &str {
    if let Some(rest) = s.strip_prefix("${{")
        && let Some(inner) = rest.strip_suffix("}}")
    {
        return inner.trim();
    }
    s
}

fn strip_quotes(s: &str) -> &str {
    s.trim_matches(['\'', '"'])
}

fn matches_event_eq(compact: &str, event: &str) -> bool {
    if let Some(rhs) = compact.strip_prefix("github.event_name==") {
        return strip_quotes(rhs) == event;
    }
    if let Some(lhs) = compact.strip_suffix("==github.event_name") {
        return strip_quotes(lhs) == event;
    }
    false
}

fn atom_allows_pull_request(atom: &str) -> bool {
    let compact: String = atom.chars().filter(|c| !c.is_whitespace()).collect();
    if let Some(rhs) = compact.strip_prefix("github.event_name!=") {
        let ev = strip_quotes(rhs);
        if ev == "pull_request" || ev == "pull_request_target" {
            return false;
        }
    }
    if let Some(lhs) = compact.strip_suffix("!=github.event_name") {
        let ev = strip_quotes(lhs);
        if ev == "pull_request" || ev == "pull_request_target" {
            return false;
        }
    }
    if let Some(rhs) = compact.strip_prefix("github.event_name==") {
        let ev = strip_quotes(rhs);
        return ev == "pull_request" || ev == "pull_request_target";
    }
    if let Some(lhs) = compact.strip_suffix("==github.event_name") {
        let ev = strip_quotes(lhs);
        return ev == "pull_request" || ev == "pull_request_target";
    }
    if let Some(rhs) = compact.strip_prefix("github.ref==")
        && strip_quotes(rhs) == "refs/heads/main"
    {
        return false;
    }
    if let Some(lhs) = compact.strip_suffix("==github.ref")
        && strip_quotes(lhs) == "refs/heads/main"
    {
        return false;
    }
    if let Some(rhs) = compact.strip_prefix("github.ref_name==")
        && strip_quotes(rhs) == "main"
    {
        return false;
    }
    if let Some(lhs) = compact.strip_suffix("==github.ref_name")
        && strip_quotes(lhs) == "main"
    {
        return false;
    }
    !(compact == "startsWith(github.ref,'refs/tags/')"
        || compact == "startsWith(github.ref,\"refs/tags/\")"
        || compact == "startsWith(github.ref,'refs/heads/main')"
        || compact == "startsWith(github.ref,\"refs/heads/main\")")
}

fn strip_outer_parens(mut s: &str) -> &str {
    loop {
        if !(s.starts_with('(') && s.ends_with(')')) {
            return s;
        }
        let mut depth = 0usize;
        let mut wraps_all = true;
        for (idx, b) in s.bytes().enumerate() {
            match b {
                b'(' => depth += 1,
                b')' => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 && idx + 1 < s.len() {
                        wraps_all = false;
                        break;
                    }
                }
                _ => {}
            }
        }
        if wraps_all {
            s = s.get(1..s.len().saturating_sub(1)).unwrap_or(s).trim();
        } else {
            return s;
        }
    }
}

fn split_top_level<'a>(s: &'a str, op: &str) -> Vec<&'a str> {
    let bytes = s.as_bytes();
    let op_bytes = op.as_bytes();
    let mut parts = Vec::new();
    let mut depth = 0usize;
    let mut in_single = false;
    let mut in_double = false;
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes.get(i).copied().unwrap_or_default();
        if b == b'\'' && !in_double {
            in_single = !in_single;
        } else if b == b'"' && !in_single {
            in_double = !in_double;
        } else if !in_single && !in_double {
            if b == b'(' {
                depth += 1;
            } else if b == b')' {
                depth = depth.saturating_sub(1);
            } else if depth == 0 && bytes.get(i..i + op_bytes.len()) == Some(op_bytes) {
                if let Some(seg) = s.get(start..i) {
                    parts.push(seg.trim());
                }
                i += op_bytes.len();
                start = i;
                continue;
            }
        }
        i += 1;
    }
    if let Some(tail) = s.get(start..) {
        parts.push(tail.trim());
    }
    parts
}

fn scan_ci_doc_pr_sections(
    doc_text: &str,
    non_pr_ids: &BTreeSet<String>,
    non_pr_names: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut in_fence = false;
    let mut in_pr_heading = false;
    let mut in_pr_item = false;

    for (idx, line) in doc_text.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        if trimmed.is_empty() {
            in_pr_item = false;
            continue;
        }
        if trimmed.starts_with('#') {
            in_pr_heading = is_pr_scope_label(trimmed.trim_start_matches('#'));
            in_pr_item = false;
            continue;
        }
        if let Some(item_body) = strip_list_marker(trimmed) {
            let label = item_body.split(':').next().unwrap_or(item_body);
            in_pr_item = is_pr_scope_label(label);
        } else if !line.starts_with([' ', '\t']) {
            in_pr_item = false;
        }

        if in_pr_heading || in_pr_item {
            check_pr_line(line_no, line, non_pr_ids, non_pr_names, findings);
        }
    }
}

fn strip_list_marker(trimmed: &str) -> Option<&str> {
    if let Some(rest) = trimmed
        .strip_prefix("- ")
        .or_else(|| trimmed.strip_prefix("* "))
    {
        return Some(rest);
    }
    let digits = trimmed.bytes().take_while(u8::is_ascii_digit).count();
    if digits > 0
        && let Some(after) = trimmed.get(digits..)
        && let Some(rest) = after.strip_prefix(". ")
    {
        return Some(rest);
    }
    None
}

fn is_pr_scope_label(label: &str) -> bool {
    let lower = label.to_ascii_lowercase();
    let mentions_pr = lower.contains("pull request") || lower.contains("pull_request");
    let mentions_other = lower.contains("push to")
        || lower.contains("nightly")
        || lower.contains("schedule")
        || lower.contains("release");
    mentions_pr && !mentions_other
}

fn check_pr_line(
    line_no: usize,
    line: &str,
    non_pr_ids: &BTreeSet<String>,
    non_pr_names: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut reported = BTreeSet::new();
    for span in extract_inline_code_spans(line) {
        if span.contains(['/', '.', ' ', '\t']) {
            continue;
        }
        if non_pr_ids.contains(span) && reported.insert(span.to_ascii_lowercase()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                line_no,
                "workflow-doc-sync",
                format!("Non-PR workflow job `{span}` is listed in a `pull_request` section."),
                format!(
                    "Move `{span}` out of the `pull_request` tier into the `main`, nightly, or release tier in `{CI_DOC_REL}` (see `.github/workflows/`)."
                ),
            ));
        }
    }
    for name in non_pr_names {
        if contains_phrase_ci(line, name) && reported.insert(name.clone()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                line_no,
                "workflow-doc-sync",
                format!("Non-PR workflow check `{name}` is listed in a `pull_request` section."),
                format!(
                    "Move `{name}` out of the `pull_request` tier into the `main`, nightly, or release tier in `{CI_DOC_REL}` (see `.github/workflows/`)."
                ),
            ));
        }
    }
}

fn contains_phrase_ci(haystack: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return false;
    }
    let lower = haystack.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut offset = 0usize;
    while let Some(pos) = lower.get(offset..).and_then(|s| s.find(needle_lower)) {
        let start = offset + pos;
        let end = start + needle_lower.len();
        let left_ok = start
            .checked_sub(1)
            .and_then(|i| bytes.get(i))
            .is_none_or(|b| !b.is_ascii_alphanumeric() && *b != b'_' && *b != b'-');
        let right_ok = bytes
            .get(end)
            .is_none_or(|b| !b.is_ascii_alphanumeric() && *b != b'_' && *b != b'-');
        if left_ok && right_ok {
            return true;
        }
        offset = start + 1;
    }
    false
}
