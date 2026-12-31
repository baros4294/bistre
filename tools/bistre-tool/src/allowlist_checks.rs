//! Verifies static file-path allowlists and live rule suppressions in `bistre-tool`
//! and `tools/bistre_lints/lib/src/*.dart`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::io_util;
use crate::scan_util::{count_newlines, skip_c_comment};
use crate::workspace::{WorkspaceIndex, is_integration_test_path};
use crate::{
    AUDITED_UNSAFE_FILES, Finding, host_guards, host_guards_dart, json_dom_checks,
    rust_boundary_checks, text_checks, visitor,
};

/// Live rule suppression hits recorded during a single-pass `bistre-tool check` scan.
#[derive(Debug, Default, Clone)]
pub(crate) struct AllowlistHits {
    pub(crate) audited_unsafe_files: BTreeSet<String>,
    pub(crate) audited_protocol_parse_types: BTreeSet<(String, String)>,
    pub(crate) presets_baseline_allowlist: BTreeSet<String>,
    pub(crate) self_files: BTreeSet<String>,
    pub(crate) escaped_em_dash_files: BTreeSet<String>,
    pub(crate) allowed_json_dom_files: BTreeSet<String>,
    pub(crate) working_set_trim_files: BTreeSet<String>,
    pub(crate) default_desktop_host_files: BTreeSet<String>,
}

impl AllowlistHits {
    pub(crate) fn record_audited_unsafe(&mut self, rel: &str) {
        self.audited_unsafe_files.insert(rel.to_owned());
    }

    pub(crate) fn record_protocol_parse(&mut self, rel: &str, ty_name: &str) {
        self.audited_protocol_parse_types
            .insert((rel.to_owned(), ty_name.to_owned()));
    }

    pub(crate) fn record_presets_baseline(&mut self, rel: &str) {
        self.presets_baseline_allowlist.insert(rel.to_owned());
    }

    pub(crate) fn record_self_file(&mut self, rel: &str) {
        self.self_files.insert(rel.to_owned());
    }

    pub(crate) fn record_escaped_em_dash(&mut self, rel: &str) {
        self.escaped_em_dash_files.insert(rel.to_owned());
    }

    pub(crate) fn record_allowed_json_dom(&mut self, rel: &str) {
        self.allowed_json_dom_files.insert(rel.to_owned());
    }

    pub(crate) fn record_working_set_trim(&mut self, rel: &str) {
        self.working_set_trim_files.insert(rel.to_owned());
    }

    pub(crate) fn record_default_desktop_host(&mut self, file_name: &str) {
        self.default_desktop_host_files.insert(file_name.to_owned());
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.audited_unsafe_files.is_empty()
            && self.audited_protocol_parse_types.is_empty()
            && self.presets_baseline_allowlist.is_empty()
            && self.self_files.is_empty()
            && self.escaped_em_dash_files.is_empty()
            && self.allowed_json_dom_files.is_empty()
            && self.working_set_trim_files.is_empty()
            && self.default_desktop_host_files.is_empty()
    }

    pub(crate) fn merge(&mut self, other: Self) {
        self.audited_unsafe_files.extend(other.audited_unsafe_files);
        self.audited_protocol_parse_types
            .extend(other.audited_protocol_parse_types);
        self.presets_baseline_allowlist
            .extend(other.presets_baseline_allowlist);
        self.self_files.extend(other.self_files);
        self.escaped_em_dash_files
            .extend(other.escaped_em_dash_files);
        self.allowed_json_dom_files
            .extend(other.allowed_json_dom_files);
        self.working_set_trim_files
            .extend(other.working_set_trim_files);
        self.default_desktop_host_files
            .extend(other.default_desktop_host_files);
    }
}

/// Verifies every static file-path entry in `bistre-tool`'s own guard allowlists exists under
/// `idx.repo_root`, suppresses at least one live rule hit, and verifies Dart lint allowlists.
pub fn check_stale_guard_allowlists(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let hits = collect_allowlist_hits_for_index(idx);
    check_stale_guard_allowlists_with_hits(idx, &hits, findings);
}

pub(crate) fn check_stale_guard_allowlists_with_hits(
    idx: &WorkspaceIndex,
    hits: &AllowlistHits,
    findings: &mut Vec<Finding>,
) {
    check_static_allowlists(&idx.repo_root, hits, findings);
    check_dart_lint_allowlists(idx, findings);
}

fn collect_allowlist_hits_for_index(idx: &WorkspaceIndex) -> AllowlistHits {
    let mut hits = AllowlistHits::default();
    let mut ignored_findings = Vec::new();

    for rel in text_checks::SELF_FILES
        .iter()
        .chain(text_checks::AUDITED_ESCAPED_EM_DASH_FILES.iter())
        .chain(std::iter::once(&host_guards::AUDITED_WORKING_SET_TRIM_FILE))
    {
        if let Some(text) = idx.get(rel) {
            text_checks::scan_text_file_with_hits(rel, text, &mut ignored_findings, &mut hits);
        }
    }

    let mut rust_paths: BTreeSet<&str> = BTreeSet::new();
    rust_paths.extend(AUDITED_UNSAFE_FILES.iter().copied());
    rust_paths.extend(
        rust_boundary_checks::AUDITED_PROTOCOL_PARSE_TYPES
            .iter()
            .map(|&(p, _)| p),
    );
    rust_paths.extend(
        rust_boundary_checks::PRESETS_BASELINE_ALLOWLIST
            .iter()
            .copied(),
    );
    rust_paths.extend(json_dom_checks::ALLOWED_JSON_DOM_FILES.iter().copied());

    for rel in rust_paths {
        if let Some(src) = idx.get(rel)
            && let Ok(ast) = syn::parse_file(src)
        {
            let is_test = is_integration_test_path(rel) || idx.crate_test_modules.contains(rel);
            visitor::lint_file(rel, src, &ast, is_test, &mut ignored_findings, &mut hits);
        }
    }

    let mut dart_consts = BTreeMap::new();
    for (rel, src) in &idx.files {
        if rel.starts_with("apps/bistre_app/lib/")
            && Path::new(rel)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
            && !rel.ends_with("_test.dart")
        {
            let toks = crate::host_guards_native::tokenize_code(src, true);
            crate::host_guards_native::parse_const_string_decls(&toks, &mut dart_consts);
        }
    }
    let mut ignored_invocations = Vec::new();
    for name in host_guards_dart::DEFAULT_DESKTOP_HOST_FILES {
        let rel = format!("apps/bistre_app/lib/platform/{name}");
        if let Some(src) = idx.get(&rel) {
            host_guards_dart::parse_dart_platform_invocations(
                &rel,
                src,
                &dart_consts,
                &mut ignored_invocations,
                &mut hits,
            );
        }
    }

    hits
}

pub(crate) fn check_dart_lint_allowlists(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    for (rel, text) in &idx.files {
        if rel.starts_with("tools/bistre_lints/lib/src/")
            && Path::new(rel)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        {
            check_dart_lint_file_allowlists(&idx.repo_root, rel, text, findings);
        }
    }
}

fn check_static_allowlists(repo_root: &Path, hits: &AllowlistHits, findings: &mut Vec<Finding>) {
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/lib.rs",
        "AUDITED_UNSAFE_FILES",
        AUDITED_UNSAFE_FILES.iter().copied(),
        &hits.audited_unsafe_files,
        findings,
    );
    check_protocol_parse_allowlist_with_hits(
        repo_root,
        "tools/bistre-tool/src/rust_boundary_checks.rs",
        "AUDITED_PROTOCOL_PARSE_TYPES",
        rust_boundary_checks::AUDITED_PROTOCOL_PARSE_TYPES,
        &hits.audited_protocol_parse_types,
        findings,
    );
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/rust_boundary_checks.rs",
        "PRESETS_BASELINE_ALLOWLIST",
        rust_boundary_checks::PRESETS_BASELINE_ALLOWLIST
            .iter()
            .copied(),
        &hits.presets_baseline_allowlist,
        findings,
    );
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/text_checks/mod.rs",
        "SELF_FILES",
        text_checks::SELF_FILES.iter().copied(),
        &hits.self_files,
        findings,
    );
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/text_checks/mod.rs",
        "AUDITED_ESCAPED_EM_DASH_FILES",
        text_checks::AUDITED_ESCAPED_EM_DASH_FILES.iter().copied(),
        &hits.escaped_em_dash_files,
        findings,
    );
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/json_dom_checks.rs",
        "ALLOWED_JSON_DOM_FILES",
        json_dom_checks::ALLOWED_JSON_DOM_FILES.iter().copied(),
        &hits.allowed_json_dom_files,
        findings,
    );
    check_allowlist_entries_with_hits(
        repo_root,
        "tools/bistre-tool/src/host_guards.rs",
        "AUDITED_WORKING_SET_TRIM_FILE",
        [host_guards::AUDITED_WORKING_SET_TRIM_FILE],
        &hits.working_set_trim_files,
        findings,
    );
    let mut seen_desktop = BTreeSet::new();
    for &name in host_guards_dart::DEFAULT_DESKTOP_HOST_FILES {
        if !seen_desktop.insert(name) {
            continue;
        }
        let rel = format!("apps/bistre_app/lib/platform/{name}");
        if !io_util::path_is_file(&repo_root.join(&rel)) {
            findings.push(Finding::error(
                "tools/bistre-tool/src/host_guards_dart.rs",
                1,
                "stale-guard-allowlist",
                format!(
                    "Stale guard allowlist: `DEFAULT_DESKTOP_HOST_FILES` references missing file `{rel}`."
                ),
                format!(
                    "Remove stale `{rel}` from `DEFAULT_DESKTOP_HOST_FILES` in `tools/bistre-tool/src/host_guards_dart.rs` or update it to the moved path (see `docs/CI_RELEASE.md`)."
                ),
            ));
        } else if !hits.default_desktop_host_files.contains(name) {
            findings.push(Finding::error(
                "tools/bistre-tool/src/host_guards_dart.rs",
                1,
                "stale-guard-allowlist",
                format!(
                    "Unused guard allowlist entry: `DEFAULT_DESKTOP_HOST_FILES` lists `{rel}`, which did not rely on the default desktop host channel."
                ),
                format!(
                    "Remove `{name}` from `DEFAULT_DESKTOP_HOST_FILES` in `tools/bistre-tool/src/host_guards_dart.rs` (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}

fn check_protocol_parse_allowlist_with_hits(
    repo_root: &Path,
    owner_file: &str,
    list_name: &str,
    entries: &[(&str, &str)],
    live_hits: &BTreeSet<(String, String)>,
    findings: &mut Vec<Finding>,
) {
    let mut seen_missing = BTreeSet::new();
    let mut seen_pairs = BTreeSet::new();
    for &(rel, ty_name) in entries {
        if !seen_pairs.insert((rel, ty_name)) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(rel)) {
            if seen_missing.insert(rel) {
                findings.push(Finding::error(
                    owner_file,
                    1,
                    "stale-guard-allowlist",
                    format!(
                        "Stale guard allowlist: `{list_name}` references missing file `{rel}`."
                    ),
                    format!(
                        "Remove stale `{rel}` from `{list_name}` in `{owner_file}` or update it to the moved path (see `docs/CI_RELEASE.md`)."
                    ),
                ));
            }
        } else if !live_hits.contains(&(rel.to_owned(), ty_name.to_owned())) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!(
                    "Unused guard allowlist entry: `{list_name}` lists `({rel}, {ty_name})`, which did not suppress any `rust-protocol-silent-parse` hit."
                ),
                format!(
                    "Remove stale `({rel}, {ty_name})` from `{list_name}` in `{owner_file}` (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}

pub(crate) fn check_allowlist_entries_with_hits<'a>(
    repo_root: &Path,
    owner_file: &str,
    list_name: &str,
    paths: impl IntoIterator<Item = &'a str>,
    live_hits: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for rel in paths {
        if !seen.insert(rel) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(rel)) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!("Stale guard allowlist: `{list_name}` references missing file `{rel}`."),
                format!(
                    "Remove stale `{rel}` from `{list_name}` in `{owner_file}` or update it to the moved path (see `docs/CI_RELEASE.md`)."
                ),
            ));
        } else if !live_hits.contains(rel) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!(
                    "Unused guard allowlist entry: `{list_name}` lists `{rel}`, which did not suppress any rule hit."
                ),
                format!(
                    "Remove stale `{rel}` from `{list_name}` in `{owner_file}` (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}

fn check_dart_lint_file_allowlists(
    repo_root: &Path,
    owner_file: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for (line_num, rel) in extract_dart_app_file_paths(text) {
        if !seen.insert(rel.clone()) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(&rel)) {
            findings.push(Finding::error(
                owner_file,
                line_num,
                "stale-guard-allowlist",
                format!(
                    "Stale guard allowlist: Dart lint `{owner_file}` references missing file `{rel}`."
                ),
                format!(
                    "Remove stale `{rel}` from `{owner_file}` or update it to the moved path (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}

#[cfg(test)]
pub(crate) fn check_allowlist_paths<'a>(
    repo_root: &Path,
    owner_file: &str,
    list_name: &str,
    paths: impl IntoIterator<Item = &'a str>,
    findings: &mut Vec<Finding>,
) {
    let mut seen = BTreeSet::new();
    for rel in paths {
        if !seen.insert(rel) {
            continue;
        }
        if !io_util::path_is_file(&repo_root.join(rel)) {
            findings.push(Finding::error(
                owner_file,
                1,
                "stale-guard-allowlist",
                format!(
                    "Stale guard allowlist: `{list_name}` references missing file `{rel}`."
                ),
                format!(
                    "Remove stale `{rel}` from `{list_name}` in `{owner_file}` or update it to the moved path (see `docs/CI_RELEASE.md`)."
                ),
            ));
        }
    }
}

fn extract_dart_app_file_paths(text: &str) -> Vec<(usize, String)> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut line_num = 1usize;
    let mut i = 0;

    while let Some(&b) = bytes.get(i) {
        let next = skip_c_comment(bytes, i);
        if next > i {
            line_num += bytes.get(i..next).map_or(0, count_newlines);
            i = next;
            continue;
        }
        if b == b'\n' {
            line_num += 1;
            i += 1;
            continue;
        }
        if b == b'\'' || b == b'"' {
            let quote = b;
            let start_line = line_num;
            let start = i + 1;
            i = start;
            while let Some(&ch) = bytes.get(i) {
                if ch == b'\\' && i + 1 < bytes.len() {
                    if bytes.get(i + 1) == Some(&b'\n') {
                        line_num += 1;
                    }
                    i += 2;
                    continue;
                }
                if ch == b'\n' {
                    line_num += 1;
                }
                if ch == quote {
                    if let Some(lit) = text.get(start..i).and_then(parse_dart_app_file_literal) {
                        out.push((start_line, lit.to_owned()));
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        i += 1;
    }

    out
}

fn parse_dart_app_file_literal(literal: &str) -> Option<&str> {
    let candidate = literal.strip_prefix('/').unwrap_or(literal);
    if !candidate.starts_with("apps/bistre_app/")
        || !Path::new(candidate)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
    {
        return None;
    }
    if candidate.len() <= "apps/bistre_app/.dart".len()
        || candidate
            .bytes()
            .any(|b| b.is_ascii_whitespace() || matches!(b, b'*' | b'$' | b'{' | b'}'))
    {
        return None;
    }
    Some(candidate)
}
