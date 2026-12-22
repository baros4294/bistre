//! Layered hierarchical project rules, user-global instructions, `.claude/rules/*.md` `paths:`
//! glob matching, and lazy per-thread nested rule injection for workspace file tools.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, normalize_windows_verbatim};
use bistre_storage::StorageHandle;
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use globset::GlobBuilder;
use serde_json::Value;

use crate::tools::secret_paths::is_forbidden_secret_path;
use crate::tools::skills::{
    MAX_INSTRUCTION_READ_BYTES, has_reparse_component, read_confined_utf8_capped,
};

pub(crate) use crate::tools::rules_inject::{
    append_lazy_rules_for_tool, build_static_instructions_block,
};

/// Deterministic precedence order for root and nested directory instruction files.
pub(crate) const RULE_FILENAMES: &[&str] = &[
    "AGENTS.md",
    "CLAUDE.md",
    "AGENTS.override.md",
    "CLAUDE.local.md",
];

/// Opt-in external `$HOME` instruction files checked in deterministic order.
pub(crate) const EXTERNAL_USER_RULE_PATHS: &[&str] = &[
    ".codex/AGENTS.md",
    ".claude/CLAUDE.md",
    concat!(".config/open", "code/AGENTS.md"),
    ".pi/agent/AGENTS.md",
];

/// `kv_meta` key enabling opt-in reading of external `$HOME` rule and skill directories.
pub const EXTERNAL_USER_DIRS_META_KEY: &str = "agent.external_user_dirs";

/// `kv_meta` prefix storing per-thread injected nested rule keys (JSON array of strings).
pub(crate) const KV_THREAD_INJECTED_RULES_PREFIX: &str = "rules.thread_injected:";

/// Maximum total bytes of static instructions injected into the frozen system prompt.
pub(crate) const MAX_STATIC_INSTRUCTIONS_BYTES: usize = 16 * 1024;
/// Maximum `.claude/rules/**/*.md` files scanned per workspace root.
const MAX_CLAUDE_RULE_FILES: usize = 64;
/// Maximum directory depth under `.claude/rules/`.
const MAX_CLAUDE_RULE_DEPTH: usize = 6;

/// Returns `true` only when the user explicitly opted in to scanning external `$HOME` rule and
/// skill directories (`kv_meta["agent.external_user_dirs"]` = `"1"`/`"true"` or
/// `settings.ui_prefs.externalUserDirsEnabled == true`). Fails closed (`false`) on error.
#[must_use]
pub fn external_user_dirs_enabled(storage: &StorageHandle) -> bool {
    match storage.get_kv_meta(EXTERNAL_USER_DIRS_META_KEY) {
        Ok(Some(raw)) => {
            let clean = raw.trim();
            if clean.eq_ignore_ascii_case("true") || clean == "1" {
                return true;
            }
            if clean.eq_ignore_ascii_case("false") || clean == "0" {
                return false;
            }
        }
        Ok(None) => {}
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "external_user_dirs setting unreadable; staying disabled"
            );
            return false;
        }
    }
    match storage.get_kv_meta("settings.ui_prefs") {
        Ok(Some(raw)) if !raw.trim().is_empty() => match serde_json::from_str::<Value>(&raw) {
            Ok(v) => v
                .get("externalUserDirsEnabled")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            Err(err) => {
                tracing::warn!(%err, "ui_prefs json unreadable; external user dirs stay disabled");
                false
            }
        },
        Ok(_) => false,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "ui_prefs unreadable; external user dirs stay disabled"
            );
            false
        }
    }
}

/// Resolves the current user's home directory from `HOME` (Unix) or `USERPROFILE` (Windows).
#[must_use]
pub(crate) fn resolve_user_home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    }
}

/// Parses optional YAML frontmatter in `.claude/rules/*.md` for `paths:` glob patterns.
/// Returns `(patterns, body)`. Files without `paths:` return an empty `patterns` vec
/// (unconditional root rules).
#[must_use]
pub fn parse_rule_frontmatter(raw: &str) -> (Vec<String>, String) {
    let normalized = raw.replace("\r\n", "\n");
    let Some(rest) = normalized.strip_prefix("---\n") else {
        return (Vec::new(), raw.to_owned());
    };
    let Some((block, body_after)) = split_frontmatter_block(rest) else {
        return (Vec::new(), raw.to_owned());
    };
    let lines: Vec<&str> = block.lines().collect();
    let mut patterns = Vec::new();
    let mut idx = 0_usize;
    while idx < lines.len() {
        let line = lines.get(idx).copied().unwrap_or("");
        idx += 1;
        let trimmed = line.trim();
        let Some((k, v_raw)) = trimmed.split_once(':') else {
            continue;
        };
        if !k.trim().eq_ignore_ascii_case("paths") {
            continue;
        }
        let val = v_raw.trim();
        if val.is_empty() {
            while idx < lines.len() {
                let next = lines.get(idx).copied().unwrap_or("");
                let nt = next.trim();
                if nt.is_empty() {
                    idx += 1;
                    continue;
                }
                if !next.starts_with(' ') && !next.starts_with('\t') && !nt.starts_with('-') {
                    break;
                }
                if let Some(item) = nt.strip_prefix('-') {
                    let clean = clean_glob_item(item);
                    if !clean.is_empty() {
                        patterns.push(clean);
                    }
                }
                idx += 1;
            }
        } else {
            patterns.extend(parse_inline_globs(val));
        }
    }
    (patterns, body_after.trim_start_matches('\n').to_owned())
}

fn split_frontmatter_block(rest: &str) -> Option<(&str, &str)> {
    if let Some(after) = rest.strip_prefix("---\n") {
        return Some(("", after));
    }
    if rest == "---" {
        return Some(("", ""));
    }
    if let Some((block, after)) = rest.split_once("\n---\n") {
        return Some((block, after));
    }
    rest.strip_suffix("\n---").map(|block| (block, ""))
}

fn clean_glob_item(raw: &str) -> String {
    raw.trim()
        .trim_matches('"')
        .trim_matches('\'')
        .trim()
        .to_owned()
}

fn parse_inline_globs(raw: &str) -> Vec<String> {
    raw.trim_matches(['[', ']'])
        .split(',')
        .map(clean_glob_item)
        .filter(|s| !s.is_empty())
        .collect()
}

/// Returns `true` when any pattern in `patterns` matches any normalized path in `touched_paths`.
#[must_use]
pub fn rule_matches_any_path(patterns: &[String], touched_paths: &[String]) -> bool {
    if patterns.is_empty() || touched_paths.is_empty() {
        return false;
    }
    for raw_pat in patterns {
        let pat = raw_pat
            .trim()
            .replace('\\', "/")
            .trim_start_matches("./")
            .trim_start_matches('/')
            .to_owned();
        if pat.is_empty() {
            continue;
        }
        let Ok(glob) = GlobBuilder::new(&pat).literal_separator(false).build() else {
            tracing::debug!(pattern = %raw_pat, "invalid .claude/rules glob skipped");
            continue;
        };
        let matcher = glob.compile_matcher();
        for touched in touched_paths {
            let clean = normalize_rule_rel(touched);
            if clean.is_empty() {
                continue;
            }
            if matcher.is_match(&clean) || matcher.is_match(format!("{clean}/")) {
                return true;
            }
        }
    }
    false
}

pub(crate) fn normalize_rule_rel(raw: &str) -> String {
    raw.trim()
        .replace('\\', "/")
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect::<Vec<_>>()
        .join("/")
}

/// Discovers user-global instruction files: Bistre's app-managed `<data_dir>/AGENTS.md` by default,
/// plus opt-in external `$HOME` files when `include_external` is `true`.
#[must_use]
pub fn discover_user_global_instructions(
    data_dir: Option<&Path>,
    home_dir: Option<&Path>,
    include_external: bool,
) -> Vec<(String, String)> {
    let mut out = Vec::new();
    if let Some(dir) = data_dir
        && let Ok(canon_data) = std::fs::canonicalize(dir).map(normalize_windows_verbatim)
        && let Some((mut text, truncated)) = read_confined_utf8_capped(
            &canon_data,
            Path::new("AGENTS.md"),
            MAX_INSTRUCTION_READ_BYTES,
        )
        && !text.trim().is_empty()
    {
        if truncated {
            text.push_str("\n...[truncated]");
        }
        out.push(("user:AGENTS.md".to_owned(), text));
    }
    if !include_external {
        return out;
    }
    let Some(home) = home_dir else {
        return out;
    };
    let Ok(canon_home) = std::fs::canonicalize(home).map(normalize_windows_verbatim) else {
        return out;
    };
    for rel in EXTERNAL_USER_RULE_PATHS {
        let rel_path = Path::new(rel);
        if has_reparse_component(&canon_home, rel_path) {
            continue;
        }
        if let Some((mut text, truncated)) =
            read_confined_utf8_capped(&canon_home, rel_path, MAX_INSTRUCTION_READ_BYTES)
            && !text.trim().is_empty()
        {
            if truncated {
                text.push_str("\n...[truncated]");
            }
            out.push((format!("user:{rel}"), text));
        }
    }
    out
}

/// Discovers static workspace root instruction files in deterministic precedence order:
/// `AGENTS.md`, `CLAUDE.md`, `AGENTS.override.md`, `CLAUDE.local.md`, and unconditional
/// `.claude/rules/*.md` files.
#[must_use]
pub fn discover_workspace_static_instructions(workspace_root: &Path) -> Vec<(PathBuf, String)> {
    let Ok(canon_root) = std::fs::canonicalize(workspace_root).map(normalize_windows_verbatim)
    else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for name in RULE_FILENAMES {
        if let Some((mut text, truncated)) =
            read_confined_utf8_capped(&canon_root, Path::new(name), MAX_INSTRUCTION_READ_BYTES)
            && !text.trim().is_empty()
        {
            if truncated {
                text.push_str("\n...[truncated]");
            }
            out.push((workspace_root.join(name), text));
        }
    }
    for (rel_str, patterns, body) in collect_claude_rule_files(&canon_root) {
        if patterns.is_empty() && !body.trim().is_empty() {
            out.push((workspace_root.join(&rel_str), body));
        }
    }
    out
}

/// Discovers nested ancestor directory rule files (`AGENTS.md`, `CLAUDE.md`, `AGENTS.override.md`,
/// `CLAUDE.local.md`) and path-scoped `.claude/rules/*.md` files matching `touched_paths`.
#[must_use]
pub fn discover_nested_and_scoped_rules(
    workspace_root: &Path,
    touched_paths: &[String],
) -> Vec<(String, String)> {
    let Ok(canon_root) = std::fs::canonicalize(workspace_root).map(normalize_windows_verbatim)
    else {
        return Vec::new();
    };
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut ancestor_dirs: Vec<String> = Vec::new();
    let mut seen_dirs = HashSet::new();

    for raw in touched_paths {
        let clean = normalize_rule_rel(raw);
        if clean.is_empty() || is_forbidden_secret_path(&clean) {
            continue;
        }
        let segments: Vec<&str> = clean.split('/').collect();
        let is_dir = {
            let candidate = canon_root.join(&clean);
            !has_reparse_component(&canon_root, Path::new(&clean))
                && std::fs::symlink_metadata(&candidate).is_ok_and(|m| m.is_dir())
        };
        let depth = if is_dir {
            segments.len()
        } else {
            segments.len().saturating_sub(1)
        };
        for end in 1..=depth {
            if let Some(slice) = segments.get(..end) {
                let dir_rel = slice.join("/");
                if seen_dirs.insert(dir_rel.clone()) {
                    ancestor_dirs.push(dir_rel);
                }
            }
        }
    }

    for dir_rel in &ancestor_dirs {
        for name in RULE_FILENAMES {
            let rel_str = format!("{dir_rel}/{name}");
            if !seen.insert(rel_str.clone()) {
                continue;
            }
            if let Some((mut text, truncated)) = read_confined_utf8_capped(
                &canon_root,
                Path::new(&rel_str),
                MAX_INSTRUCTION_READ_BYTES,
            ) && !text.trim().is_empty()
            {
                if truncated {
                    text.push_str("\n...[truncated]");
                }
                out.push((rel_str, text));
            }
        }
    }

    for (rel_str, patterns, body) in collect_claude_rule_files(&canon_root) {
        if !patterns.is_empty()
            && !body.trim().is_empty()
            && rule_matches_any_path(&patterns, touched_paths)
            && seen.insert(rel_str.clone())
        {
            out.push((rel_str, body));
        }
    }
    out
}

fn collect_claude_rule_files(canon_root: &Path) -> Vec<(String, Vec<String>, String)> {
    let rules_rel = Path::new(".claude").join("rules");
    if has_reparse_component(canon_root, &rules_rel) {
        return Vec::new();
    }
    let mut rel_paths = Vec::new();
    walk_claude_rules_dir(canon_root, &rules_rel, 0, &mut rel_paths);
    rel_paths.sort();
    rel_paths.truncate(MAX_CLAUDE_RULE_FILES);

    let mut out = Vec::new();
    for rel_str in rel_paths {
        if let Some((mut raw, truncated)) =
            read_confined_utf8_capped(canon_root, Path::new(&rel_str), MAX_INSTRUCTION_READ_BYTES)
        {
            if truncated {
                raw.push_str("\n...[truncated]");
            }
            let (patterns, body) = parse_rule_frontmatter(&raw);
            out.push((rel_str, patterns, body));
        }
    }
    out
}

fn walk_claude_rules_dir(canon_root: &Path, rel_dir: &Path, depth: usize, out: &mut Vec<String>) {
    if depth > MAX_CLAUDE_RULE_DEPTH || out.len() >= MAX_CLAUDE_RULE_FILES {
        return;
    }
    let abs_dir = canon_root.join(rel_dir);
    let Ok(cap_dir) = Dir::open_ambient_dir(&abs_dir, ambient_authority()) else {
        return;
    };
    let Ok(entries) = cap_dir.entries() else {
        return;
    };
    let mut names: Vec<std::ffi::OsString> = entries.flatten().map(|e| e.file_name()).collect();
    names.sort();
    for name_os in names {
        if out.len() >= MAX_CLAUDE_RULE_FILES {
            break;
        }
        let name_str = name_os.to_string_lossy();
        if name_str.starts_with('.') {
            continue;
        }
        let child_rel = rel_dir.join(&name_os);
        let child_rel_str = child_rel.to_string_lossy().replace('\\', "/");
        if is_forbidden_secret_path(&child_rel_str) {
            continue;
        }
        let child_abs = canon_root.join(&child_rel);
        if is_path_reparse_or_symlink(&child_abs).unwrap_or(true) {
            continue;
        }
        let Ok(meta) = std::fs::symlink_metadata(&child_abs) else {
            continue;
        };
        if meta.is_dir() {
            walk_claude_rules_dir(canon_root, &child_rel, depth + 1, out);
        } else if meta.is_file()
            && Path::new(&*name_str)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("md"))
        {
            out.push(child_rel_str);
        }
    }
}

#[cfg(test)]
#[path = "rules_tests.rs"]
mod tests;
