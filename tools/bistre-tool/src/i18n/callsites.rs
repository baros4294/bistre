//! Dart localization call-site placeholder validation.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;

use super::codegen::key_to_dart_ident;
use super::collect_dart_lib_files;
use super::dart_lexer::{
    ParsedMapLiteral, find_matching_delim, is_ident_byte, line_number_at, parse_map_literal_at,
    scan_ident_end, skip_comment_or_string, skip_ws_and_comments, split_top_level_commas,
    split_top_level_ternary, strip_outer_parens,
};

type IdentPlaceholderMap<'a> = BTreeMap<String, (&'a str, &'a BTreeSet<String>)>;

/// Validates that Dart localization call sites under `apps/bistre_app/lib/` pass
/// placeholder maps matching the ICU placeholders defined in `en_placeholders`.
pub fn check_callsite_placeholders(
    repo_root: &Path,
    en_placeholders: &BTreeMap<&str, BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    let mut by_ident: IdentPlaceholderMap<'_> = BTreeMap::new();
    for (&key, placeholders) in en_placeholders {
        by_ident.insert(key_to_dart_ident(key), (key, placeholders));
    }

    for path in collect_dart_lib_files(repo_root) {
        let Some(src) = read_string_opt(&path) else {
            continue;
        };
        let rel = path.strip_prefix(repo_root).map_or_else(
            |_| path.to_string_lossy().into_owned(),
            |stripped| crate::normalize_posix_rel(&stripped.to_string_lossy()),
        );
        scan_dart_callsites(&rel, &src, &by_ident, findings);
    }
}

fn scan_dart_callsites(
    rel: &str,
    src: &str,
    by_ident: &IdentPlaceholderMap<'_>,
    findings: &mut Vec<Finding>,
) {
    let mut checked_key_spans: Vec<(usize, usize)> = Vec::new();
    scan_direct_t_calls(rel, src, by_ident, &mut checked_key_spans, findings);
    scan_helper_map_calls(rel, src, by_ident, &checked_key_spans, findings);
}

fn scan_direct_t_calls(
    rel: &str,
    src: &str,
    by_ident: &IdentPlaceholderMap<'_>,
    checked_key_spans: &mut Vec<(usize, usize)>,
    findings: &mut Vec<Finding>,
) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let Some(open_paren) = match_direct_t_call(bytes, i) else {
            i += 1;
            continue;
        };
        let Some(close_paren) = find_matching_delim(bytes, open_paren, b'(', b')') else {
            i = open_paren + 1;
            continue;
        };
        let Some(inner) = src.get(open_paren + 1..close_paren) else {
            i = open_paren + 1;
            continue;
        };
        let args = split_top_level_commas(inner);
        if let Some(&arg0) = args.first()
            && let Some(idents) = extract_key_expr_idents(arg0)
        {
            checked_key_spans.push((open_paren + 1, close_paren));
            let line = line_number_at(src, i);
            validate_direct_t_args(rel, line, &idents, args.get(1).copied(), by_ident, findings);
        }
        i = open_paren + 1;
    }
}

fn scan_helper_map_calls(
    rel: &str,
    src: &str,
    by_ident: &IdentPlaceholderMap<'_>,
    checked_key_spans: &[(usize, usize)],
    findings: &mut Vec<Finding>,
) {
    let bytes = src.as_bytes();
    let marker = b"L10nKey.";
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        if bytes.get(i..i + marker.len()) != Some(marker) {
            i += 1;
            continue;
        }
        let ident_start = i + marker.len();
        let ident_end = scan_ident_end(bytes, ident_start);
        if ident_end == ident_start
            || checked_key_spans
                .iter()
                .any(|&(s, e)| i >= s && ident_end <= e)
        {
            i = ident_end.max(i + 1);
            continue;
        }
        let Some(ident) = src.get(ident_start..ident_end) else {
            i = ident_end;
            continue;
        };
        if matches!(ident, "tryFromKey" | "values") {
            i = ident_end;
            continue;
        }
        let after_ident = skip_ws_and_comments(bytes, ident_end);
        if bytes.get(after_ident) != Some(&b',') {
            i = ident_end;
            continue;
        }
        let mut arg_pos = skip_ws_and_comments(bytes, after_ident + 1);
        let is_named_args = strip_named_args_prefix(bytes, arg_pos);
        if let Some(after_named) = is_named_args {
            arg_pos = skip_ws_and_comments(bytes, after_named);
        }
        if let Some((mut parsed, _end)) = parse_map_literal_at(src, arg_pos) {
            if is_named_args.is_some()
                && is_show_toast_call(src, i)
                && parsed.unconditional.remove("durationMs")
            {
                parsed.unconditional.insert("duration".to_owned());
            }
            let line = line_number_at(src, i);
            validate_keys_against_map(rel, line, &[ident.to_owned()], &parsed, by_ident, findings);
        }
        i = ident_end;
    }
}

fn validate_direct_t_args(
    rel: &str,
    line: usize,
    idents: &[String],
    arg1: Option<&str>,
    by_ident: &IdentPlaceholderMap<'_>,
    findings: &mut Vec<Finding>,
) {
    let Some(second) = arg1 else {
        for ident in idents {
            if let Some(&(key, expected)) = by_ident.get(ident.as_str())
                && !expected.is_empty()
            {
                findings.push(Finding::error(
                    rel,
                    line,
                    "i18n-callsite-placeholders",
                    format!(
                        "Call to `L10nKey.{ident}` (`{key}`) omits required placeholder(s) {expected:?}."
                    ),
                    "Pass a placeholder map containing every required ICU placeholder name.",
                ));
            }
        }
        return;
    };

    let trimmed = second.trim();
    if let Some((parsed, _)) = parse_map_literal_at(trimmed, 0) {
        validate_keys_against_map(rel, line, idents, &parsed, by_ident, findings);
        return;
    }

    let all_zero = idents.iter().all(|id| {
        by_ident
            .get(id.as_str())
            .is_some_and(|(_, ph)| ph.is_empty())
    });
    if all_zero
        && let Some((first_ident, &(key, _))) = idents
            .first()
            .and_then(|id| by_ident.get(id.as_str()).map(|info| (id, info)))
    {
        findings.push(Finding::error(
            rel,
            line,
            "i18n-callsite-placeholders",
            format!(
                "Call to zero-placeholder key `L10nKey.{first_ident}` (`{key}`) passes unexpected placeholder arguments."
            ),
            "Remove the second argument when calling a zero-placeholder localization key.",
        ));
    }
}

fn validate_keys_against_map(
    rel: &str,
    line: usize,
    idents: &[String],
    parsed: &ParsedMapLiteral,
    by_ident: &IdentPlaceholderMap<'_>,
    findings: &mut Vec<Finding>,
) {
    let resolved: Vec<(&str, &str, &BTreeSet<String>)> = idents
        .iter()
        .filter_map(|id| {
            by_ident
                .get(id.as_str())
                .map(|&(k, ph)| (id.as_str(), k, ph))
        })
        .collect();
    if resolved.is_empty() {
        return;
    }

    if resolved.iter().all(|(_, _, ph)| ph.is_empty()) {
        if let Some(&(ident, key, _)) = resolved.first() {
            findings.push(Finding::error(
                rel,
                line,
                "i18n-callsite-placeholders",
                format!(
                    "Call to zero-placeholder key `L10nKey.{ident}` (`{key}`) passes an unexpected placeholder map."
                ),
                "Remove the placeholder map argument for zero-placeholder localization keys.",
            ));
        }
        return;
    }

    if parsed.is_dynamic {
        return;
    }

    let provided = parsed.all_keys();
    let (union, intersection) =
        report_missing_placeholders(rel, line, &resolved, &provided, findings);
    let unexpected = find_unexpected_placeholders(parsed, &provided, &union, intersection);
    if !unexpected.is_empty()
        && let Some(&(ident, key, expected)) = resolved.first()
    {
        findings.push(Finding::error(
            rel,
            line,
            "i18n-callsite-placeholders",
            format!(
                "Call to `L10nKey.{ident}` (`{key}`) passes unknown/extra placeholder(s) {unexpected:?} (provided {provided:?}, expected {expected:?})."
            ),
            "Remove extra or misspelled placeholder keys so they match l10n/catalog/en.bistre-l10n.json.",
        ));
    }
}

fn report_missing_placeholders(
    rel: &str,
    line: usize,
    resolved: &[(&str, &str, &BTreeSet<String>)],
    provided: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) -> (BTreeSet<String>, Option<BTreeSet<String>>) {
    let mut union: BTreeSet<String> = BTreeSet::new();
    let mut intersection: Option<BTreeSet<String>> = None;

    for &(ident, key, expected) in resolved {
        for ph in expected {
            union.insert(ph.clone());
        }
        intersection = Some(match intersection {
            None => expected.clone(),
            Some(acc) => acc.intersection(expected).cloned().collect(),
        });
        let missing: Vec<&str> = expected
            .iter()
            .filter(|ph| !provided.contains(ph.as_str()))
            .map(String::as_str)
            .collect();
        if !missing.is_empty() {
            findings.push(Finding::error(
                rel,
                line,
                "i18n-callsite-placeholders",
                format!(
                    "Call to `L10nKey.{ident}` (`{key}`) is missing placeholder(s) {missing:?} (provided {provided:?}, expected {expected:?})."
                ),
                "Align the call-site placeholder map keys with l10n/catalog/en.bistre-l10n.json.",
            ));
        }
    }

    (union, intersection)
}

fn find_unexpected_placeholders<'a>(
    parsed: &'a ParsedMapLiteral,
    provided: &'a BTreeSet<String>,
    union: &BTreeSet<String>,
    intersection: Option<BTreeSet<String>>,
) -> Vec<&'a str> {
    let extra: Vec<&str> = provided
        .iter()
        .filter(|k| !union.contains(k.as_str()))
        .map(String::as_str)
        .collect();
    if !extra.is_empty() {
        return extra;
    }
    intersection.map_or_else(Vec::new, |inter| {
        parsed
            .unconditional
            .iter()
            .filter(|k| !inter.contains(k.as_str()) && union.contains(k.as_str()))
            .map(String::as_str)
            .collect()
    })
}

fn match_direct_t_call(bytes: &[u8], i: usize) -> Option<usize> {
    let b = *bytes.get(i)?;
    if b != b't' {
        return None;
    }
    let prev = i.checked_sub(1).and_then(|p| bytes.get(p).copied());
    let name_end = if prev == Some(b'.') {
        i + 1
    } else if prev.is_some_and(is_ident_byte) {
        return None;
    } else if bytes.get(i + 1) == Some(&b'r') {
        i + 2
    } else {
        i + 1
    };
    if bytes.get(name_end).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, name_end);
    (bytes.get(after) == Some(&b'(')).then_some(after)
}

fn strip_named_args_prefix(bytes: &[u8], i: usize) -> Option<usize> {
    if bytes.get(i..i + 4) != Some(b"args") {
        return None;
    }
    if bytes.get(i + 4).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, i + 4);
    (bytes.get(after) == Some(&b':')).then_some(after + 1)
}

fn is_show_toast_call(src: &str, key_pos: usize) -> bool {
    let start = key_pos.saturating_sub(64);
    src.get(start..key_pos)
        .is_some_and(|prefix| prefix.contains("showToast("))
}

fn extract_key_expr_idents(expr: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    collect_key_expr_idents(expr, &mut out).then_some(out)
}

fn collect_key_expr_idents(expr: &str, out: &mut Vec<String>) -> bool {
    let trimmed = strip_outer_parens(expr.trim());
    if let Some(ident) = trimmed.strip_prefix("L10nKey.")
        && !ident.is_empty()
        && !matches!(ident, "tryFromKey" | "values")
        && ident.bytes().all(is_ident_byte)
    {
        out.push(ident.to_owned());
        return true;
    }
    let Some((_cond, then_branch, else_branch)) = split_top_level_ternary(trimmed) else {
        return false;
    };
    collect_key_expr_idents(then_branch, out) && collect_key_expr_idents(else_branch, out)
}
