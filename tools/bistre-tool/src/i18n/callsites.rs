//! Dart localization call-site placeholder validation.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;
use crate::workspace::WorkspaceIndex;

use super::codegen::key_to_dart_ident;
use super::collect_dart_lib_files;
use super::dart_lexer::{
    ParsedMapLiteral, extract_key_expr_idents, find_matching_delim, is_ident_byte,
    is_show_toast_call, line_number_at, match_direct_t_call, parse_map_literal_at, scan_ident_end,
    skip_comment_or_string, skip_ws_and_comments, split_top_level_commas, strip_named_args_prefix,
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

/// Cached variant reusing Dart sources from [`WorkspaceIndex`].
pub(super) fn check_callsite_placeholders_with_index(
    idx: &WorkspaceIndex,
    en_placeholders: &BTreeMap<&str, BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    let mut by_ident: IdentPlaceholderMap<'_> = BTreeMap::new();
    for (&key, placeholders) in en_placeholders {
        by_ident.insert(key_to_dart_ident(key), (key, placeholders));
    }
    for (rel, src) in idx.dart_lib_files() {
        scan_dart_callsites(rel, src, &by_ident, findings);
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
    scan_forbidden_l10n_key_name(rel, src, findings);
}

fn has_dot_name(bytes: &[u8], pos: usize) -> bool {
    bytes.get(pos..pos + 5) == Some(b".name")
        && !bytes.get(pos + 5).is_some_and(|&c| is_ident_byte(c))
}

fn scan_forbidden_l10n_key_name(rel: &str, src: &str, findings: &mut Vec<Finding>) {
    let bytes = src.as_bytes();
    let l10n_vars = collect_l10n_key_vars(src);
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let prev = i.checked_sub(1).and_then(|p| bytes.get(p).copied());
        let prev_is_ident = prev.is_some_and(is_ident_byte);
        if bytes.get(i..i + 8) == Some(b"L10nKey.") && !prev_is_ident {
            let end = scan_ident_end(bytes, i + 8);
            if has_dot_name(bytes, end) {
                findings.push(Finding::error(
                    rel,
                    line_number_at(src, i),
                    "i18n-no-enum-name",
                    "Accessing `.name` on `L10nKey` prevents Dart AOT enum name tree-shaking.",
                    "Use a static fallback string or numeric `key.index` instead of `.name`.",
                ));
            }
            i = end.max(i + 1);
            continue;
        }
        if bytes.get(i).is_some_and(|&c| is_ident_byte(c)) && !prev_is_ident && prev != Some(b'.') {
            let end = scan_ident_end(bytes, i);
            if let Some(ident) = src.get(i..end)
                && l10n_vars.contains(ident)
                && has_dot_name(bytes, end)
            {
                findings.push(Finding::error(
                    rel,
                    line_number_at(src, i),
                    "i18n-no-enum-name",
                    format!("Accessing `.name` on `L10nKey` variable `{ident}` prevents Dart AOT enum name tree-shaking."),
                    "Use a static fallback string or numeric `key.index` instead of `.name`.",
                ));
            }
            i = end;
            continue;
        }
        i += 1;
    }
}

fn collect_l10n_key_vars(src: &str) -> BTreeSet<&str> {
    let bytes = src.as_bytes();
    let mut vars = BTreeSet::new();
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let prev_ok = i
            .checked_sub(1)
            .and_then(|p| bytes.get(p).copied())
            .is_none_or(|c| !is_ident_byte(c));
        let next_ok = !bytes
            .get(i + 7)
            .is_some_and(|&c| is_ident_byte(c) || c == b'.');
        if prev_ok && next_ok && bytes.get(i..i + 7) == Some(b"L10nKey") {
            let mut pos = i + 7 + usize::from(bytes.get(i + 7) == Some(&b'?'));
            pos = skip_ws_and_comments(bytes, pos);
            let var_end = scan_ident_end(bytes, pos);
            if let Some(var) = (var_end > pos).then(|| src.get(pos..var_end)).flatten()
                && !matches!(var, "values" | "tryFromKey")
            {
                vars.insert(var);
            }
            i = var_end.max(i + 7);
            continue;
        }
        i += 1;
    }
    vars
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
