//! Relocatable `data_dir` path helpers, O(len) single-pass ID reference rewriter,
//! and Unicode case-fold-safe search snippet builder.

use std::collections::HashMap;
use std::path::{Component, Path};

use crate::path_utils::{canonicalize_existing_ancestor, normalize_windows_verbatim};

/// Sentinel prefix marking paths stored relative to the active `data_dir` so moving `data_dir`
/// preserves workspace and project bindings.
pub const DATA_DIR_PATH_PREFIX: &str = "${DATA_DIR}/";
const DATA_DIR_SENTINEL: &str = "${DATA_DIR}";
const KV_WORKSPACE_ROOT: &str = "agent.workspace_root";
const KV_WORKSPACE_FOLDERS: &str = "agent.workspace_folders";

/// Converts `raw` to `${DATA_DIR}/<rel>` when it points at or inside `data_dir`, leaving external
/// workspace folders untouched so relocating `data_dir` keeps internal paths valid.
#[must_use]
pub fn relativize_under_data_dir(data_dir: &Path, raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed == DATA_DIR_SENTINEL
        || trimmed.starts_with(DATA_DIR_PATH_PREFIX)
    {
        return trimmed.to_owned();
    }
    let base = normalize_windows_verbatim(canonicalize_existing_ancestor(data_dir));
    let candidate = normalize_windows_verbatim(canonicalize_existing_ancestor(Path::new(trimmed)));
    let Ok(rel) = candidate.strip_prefix(&base) else {
        return trimmed.to_owned();
    };
    let mut parts = Vec::new();
    for comp in rel.components() {
        if let Component::Normal(seg) = comp
            && let Some(s) = seg.to_str()
            && !s.is_empty()
        {
            parts.push(s);
        } else {
            return trimmed.to_owned();
        }
    }
    if parts.is_empty() {
        DATA_DIR_SENTINEL.to_owned()
    } else {
        format!("{DATA_DIR_PATH_PREFIX}{}", parts.join("/"))
    }
}

/// Expands a `${DATA_DIR}`-prefixed path back onto `data_dir`, rejecting traversal segments
/// fail-closed; external absolute paths pass through unchanged.
#[must_use]
pub fn resolve_under_data_dir(data_dir: &Path, stored: &str) -> String {
    let trimmed = stored.trim();
    if trimmed == DATA_DIR_SENTINEL {
        return data_dir.to_string_lossy().into_owned();
    }
    let Some(rest) = trimmed.strip_prefix(DATA_DIR_PATH_PREFIX) else {
        return trimmed.to_owned();
    };
    let mut out = data_dir.to_path_buf();
    for comp in Path::new(rest).components() {
        match comp {
            Component::Normal(seg) => out.push(seg),
            Component::CurDir => {}
            _ => return String::new(),
        }
    }
    out.to_string_lossy().into_owned()
}

/// Relativizes (`to_stored = true`) or resolves (`to_stored = false`) workspace path KV values
/// under `data_dir` so relocating `data_dir` preserves internal workspace bindings.
#[must_use]
pub fn rewrite_relocatable_kv(
    key: &str,
    value: String,
    data_dir: Option<&Path>,
    to_stored: bool,
) -> String {
    let Some(dir) = data_dir else {
        return value;
    };
    let transform = |raw: &str| -> String {
        if to_stored {
            relativize_under_data_dir(dir, raw)
        } else {
            resolve_under_data_dir(dir, raw)
        }
    };
    if key == KV_WORKSPACE_ROOT {
        return transform(&value);
    }
    if key == KV_WORKSPACE_FOLDERS
        && let Ok(paths) = serde_json::from_str::<Vec<String>>(&value)
    {
        let mapped: Vec<String> = paths.iter().map(|p| transform(p)).collect();
        if let Ok(encoded) = serde_json::to_string(&mapped) {
            return encoded;
        }
    }
    value
}

/// Reusable single-pass ID reference rewriter (`O(len)` for standard 36-byte UUID keys with
/// zero allocations when no keys match, and a safe fallback for synthetic non-UUID keys).
#[derive(Debug)]
pub struct IdRefRewriter<'a> {
    pairs: &'a [(String, String)],
    lookup: HashMap<&'a str, &'a str>,
    all_uuid: bool,
}

impl<'a> IdRefRewriter<'a> {
    #[must_use]
    pub fn new(pairs: &'a [(String, String)]) -> Self {
        let all_uuid = pairs.iter().all(|(old, _)| {
            let b = old.as_bytes();
            b.len() == 36
                && b.get(8) == Some(&b'-')
                && b.get(13) == Some(&b'-')
                && b.get(18) == Some(&b'-')
                && b.get(23) == Some(&b'-')
        });
        let lookup = pairs
            .iter()
            .map(|(old, new)| (old.as_str(), new.as_str()))
            .collect();
        Self {
            pairs,
            lookup,
            all_uuid,
        }
    }

    #[must_use]
    pub fn rewrite(&self, mut text: String) -> String {
        if text.is_empty() || self.pairs.is_empty() {
            return text;
        }
        if !self.all_uuid {
            for (old, new) in self.pairs {
                if text.contains(old.as_str()) {
                    text = text.replace(old.as_str(), new.as_str());
                }
            }
            return text;
        }
        let bytes = text.as_bytes();
        let Some(last_start) = bytes.len().checked_sub(36) else {
            return text;
        };
        let mut out: Option<String> = None;
        let (mut copied_until, mut i) = (0_usize, 0_usize);
        while i <= last_start {
            if bytes.get(i + 8) == Some(&b'-')
                && bytes.get(i + 13) == Some(&b'-')
                && bytes.get(i + 18) == Some(&b'-')
                && bytes.get(i + 23) == Some(&b'-')
                && let Some(cand) = text.get(i..i + 36)
                && let Some(&repl) = self.lookup.get(cand)
            {
                let buf = out.get_or_insert_with(|| String::with_capacity(text.len()));
                if let Some(prefix) = text.get(copied_until..i) {
                    buf.push_str(prefix);
                }
                buf.push_str(repl);
                i += 36;
                copied_until = i;
                continue;
            }
            i += 1;
        }
        match out {
            Some(mut buf) => {
                if let Some(tail) = text.get(copied_until..) {
                    buf.push_str(tail);
                }
                buf
            }
            None => text,
        }
    }
}

pub use crate::snippet_markdown::strip_markdown_snippet;

/// Extracts ~80 characters of clean prose around the first case-insensitive match of
/// `needle_lower`, immune to Unicode case-fold expansions, optionally bracketing the match with
/// `[...]`.
#[must_use]
pub fn build_search_snippet(content: &str, needle_lower: &str, bracket_match: bool) -> String {
    let cleaned = strip_markdown_snippet(content);
    if cleaned.is_empty() {
        return String::new();
    }
    let (match_start, match_end) = find_casefold_char_range(&cleaned, needle_lower);
    let start_char = match_start.saturating_sub(40);
    let end_char = match_end.saturating_add(40);
    let mut out = String::with_capacity(96);
    if bracket_match && start_char > 0 {
        out.push_str("...");
    }
    let mut has_more = false;
    for (idx, ch) in cleaned.chars().enumerate() {
        if idx < start_char {
            continue;
        }
        if idx >= end_char {
            has_more = true;
            break;
        }
        if bracket_match && match_end > match_start && idx == match_start {
            out.push('[');
        }
        out.push(ch);
        if bracket_match && match_end > match_start && idx + 1 == match_end {
            out.push(']');
        }
    }
    if bracket_match && has_more {
        out.push_str("...");
    }
    out
}

fn find_casefold_char_range(content: &str, needle_lower: &str) -> (usize, usize) {
    if needle_lower.is_empty() {
        return (0, 0);
    }
    if content.is_ascii() && needle_lower.is_ascii() {
        return content
            .to_ascii_lowercase()
            .find(needle_lower)
            .map_or((0, 0), |at| (at, at.saturating_add(needle_lower.len())));
    }
    let mut lowered = String::with_capacity(content.len());
    let mut orig_char_for_lower_byte: Vec<usize> = Vec::with_capacity(content.len());
    for (orig_char_idx, ch) in content.chars().enumerate() {
        for low_ch in ch.to_lowercase() {
            lowered.push(low_ch);
            orig_char_for_lower_byte.resize(lowered.len(), orig_char_idx);
        }
    }
    if let Some(at_byte) = lowered.find(needle_lower) {
        let start = orig_char_for_lower_byte.get(at_byte).copied().unwrap_or(0);
        let end_byte = at_byte.saturating_add(needle_lower.len());
        let end = end_byte
            .checked_sub(1)
            .and_then(|last| orig_char_for_lower_byte.get(last).copied())
            .map_or(start, |idx| idx.saturating_add(1));
        (start, end)
    } else {
        (0, 0)
    }
}

/// Escapes HTML special characters (`&`, `<`, `>`, `"`, `'`) for safe text and attribute interpolation.
#[must_use]
pub fn escape_html(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Parses a `RUST_LOG`-style level or comma-separated `target=level` directive into a max
/// `LevelFilter` without pulling `tracing-subscriber/env-filter` (`matchers` / dense DFA).
#[must_use]
pub fn parse_rust_log_level(raw: Option<&str>) -> tracing::level_filters::LevelFilter {
    use std::str::FromStr;
    use tracing::level_filters::LevelFilter;
    raw.unwrap_or_default()
        .split(',')
        .filter_map(|part| {
            let token = part.rsplit('=').next().unwrap_or(part).trim();
            match LevelFilter::from_str(token) {
                Ok(level) => Some(level),
                Err(_) => None,
            }
        })
        .max()
        .unwrap_or(LevelFilter::ERROR)
}

/// Reads `RUST_LOG` from the process environment and parses it with [`parse_rust_log_level`].
#[must_use]
pub fn rust_log_level_from_env() -> tracing::level_filters::LevelFilter {
    let raw = match std::env::var("RUST_LOG") {
        Ok(value) => Some(value),
        Err(_) => None,
    };
    parse_rust_log_level(raw.as_deref())
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    #[test]
    fn parse_rust_log_level_directives() {
        use tracing::level_filters::LevelFilter;
        assert_eq!(parse_rust_log_level(None), LevelFilter::ERROR);
        assert_eq!(parse_rust_log_level(Some("")), LevelFilter::ERROR);
        assert_eq!(parse_rust_log_level(Some("info")), LevelFilter::INFO);
        assert_eq!(parse_rust_log_level(Some("OFF")), LevelFilter::OFF);
        assert_eq!(
            parse_rust_log_level(Some("warn,bistre_core=debug")),
            LevelFilter::DEBUG
        );
        assert_eq!(
            parse_rust_log_level(Some("bistre_daemon=trace,unknown")),
            LevelFilter::TRACE
        );
    }

    #[test]
    fn data_dir_relocation_roundtrips_internal_paths_and_rejects_traversal() {
        let base_a = Path::new("/tmp/bistre_reloc_a");
        let base_b = Path::new("/tmp/bistre_reloc_b");
        let internal = base_a.join("workspaces").join("notes");
        let stored = relativize_under_data_dir(base_a, &internal.to_string_lossy());
        assert_eq!(stored, "${DATA_DIR}/workspaces/notes");
        let relocated = resolve_under_data_dir(base_b, &stored);
        assert_eq!(
            PathBuf::from(&relocated),
            base_b.join("workspaces").join("notes")
        );

        let kv_stored = rewrite_relocatable_kv(
            "agent.workspace_root",
            internal.to_string_lossy().into_owned(),
            Some(base_a),
            true,
        );
        assert_eq!(kv_stored, "${DATA_DIR}/workspaces/notes");
        let kv_reloc =
            rewrite_relocatable_kv("agent.workspace_root", kv_stored, Some(base_b), false);
        assert_eq!(
            PathBuf::from(&kv_reloc),
            base_b.join("workspaces").join("notes")
        );

        let external = "/var/opt/external_repo";
        assert_eq!(relativize_under_data_dir(base_a, external), external);
        assert_eq!(resolve_under_data_dir(base_b, external), external);
        assert_eq!(resolve_under_data_dir(base_b, "${DATA_DIR}/../escape"), "");
    }

    #[test]
    fn strip_markdown_snippet_strips_syntax_and_preserves_prose_snake_case_and_unicode() {
        let raw = concat!(
            "## Clean Single-Writer WAL Pattern\n\n",
            "Isolating **writes** with `PRAGMA wal_checkpoint` and ",
            "[SQLite docs](https://sqlite.org) keeps _fast_ reads.\n",
            "- **Writer**: `READ_WRITE` handle\n",
            "> Quoted ~~old~~ note with snake_case_id and İstanbul",
        );
        assert_eq!(
            strip_markdown_snippet(raw),
            concat!(
                "Clean Single-Writer WAL Pattern \u{00B7} ",
                "Isolating writes with PRAGMA wal_checkpoint and SQLite docs keeps fast reads. ",
                "Writer: READ_WRITE handle ",
                "Quoted old note with snake_case_id and İstanbul",
            )
        );
        assert_eq!(
            strip_markdown_snippet("```rust\nlet x = 1;\n```"),
            "let x = 1;"
        );
        assert_eq!(strip_markdown_snippet("~~~py\nprint(1)\n~~~"), "print(1)");
        assert_eq!(strip_markdown_snippet(""), "");
        assert_eq!(
            strip_markdown_snippet(
                "### Title ###\n\n1. First *item*\n2) __Second__ ![logo](img.png)"
            ),
            "Title \u{00B7} First item Second logo"
        );
        assert_eq!(
            strip_markdown_snippet("Sentence ends.\n\nNext paragraph."),
            "Sentence ends. Next paragraph."
        );
        assert_eq!(
            strip_markdown_snippet(
                "## **設計**ガイド\n\n[API設計](https://example.com)と`code_id`"
            ),
            "設計ガイド \u{00B7} API設計とcode_id"
        );
    }

    #[test]
    fn build_search_snippet_strips_markdown_before_windowing_and_bracketing() {
        let md = "## Clean **WAL** Pattern\n\nUse `wal_checkpoint`.";
        assert_eq!(
            build_search_snippet(md, "wal", true),
            "Clean [WAL] Pattern \u{00B7} Use wal_checkpoint."
        );
        let turkish = "## **İstanbul** Notes\n\nCheck `snake_case_id` target.";
        assert_eq!(
            build_search_snippet(turkish, "target", true),
            "İstanbul Notes \u{00B7} Check snake_case_id [target]."
        );
        assert_eq!(
            build_search_snippet(turkish, "snake_case_id", false),
            "İstanbul Notes \u{00B7} Check snake_case_id target."
        );
        let dense = concat!(
            "```rust\nfn ignored_fence() {}\n```\n\n",
            "## [Very Long Documentation Heading](https://example.com/very/long/url/path)\n\n",
            "Opening prose sentence before the **target** keyword appears in clean text."
        );
        let snippet = build_search_snippet(dense, "target", true);
        assert!(snippet.contains("[target]"));
        assert!(!snippet.contains("https://"));
        assert!(!snippet.contains("```"));
        assert!(!snippet.contains("**"));
        assert_eq!(
            build_search_snippet("## 設計メモ\n\n**API設計**の詳細", "api設計", true),
            "設計メモ \u{00B7} [API設計]の詳細"
        );
        assert_eq!(build_search_snippet("```\n```", "x", true), "");
        assert_eq!(build_search_snippet("", "x", true), "");
    }
}
