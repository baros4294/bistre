//! Relocatable `data_dir` path helpers, O(len) single-pass ID reference rewriter,
//! and Unicode case-fold-safe search snippet builder.

use std::collections::HashMap;
use std::path::{Component, Path};

use crate::path_utils::{canonicalize_existing_ancestor, normalize_windows_verbatim};
use crate::search_filter::SearchHighlightRange;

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

/// Plain-text search excerpt and UTF-16 code-unit highlight ranges for every matched query term.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchSnippet {
    pub text: String,
    pub highlight_ranges: Vec<SearchHighlightRange>,
}

/// Extracts ~80 characters of clean prose centered around the earliest case-insensitive match
/// among `terms_lower`, adding `...` only when trimmed, and returns non-overlapping UTF-16
/// code-unit highlight ranges for every matched term inside the excerpt.
#[must_use]
pub fn build_search_snippet<S: AsRef<str>>(content: &str, terms_lower: &[S]) -> SearchSnippet {
    let cleaned = strip_markdown_snippet(content);
    if cleaned.is_empty() {
        return SearchSnippet {
            text: String::new(),
            highlight_ranges: Vec::new(),
        };
    }
    let folded_terms: Vec<String> = terms_lower
        .iter()
        .map(|t| fold_search_str(t.as_ref()))
        .filter(|t| !t.is_empty())
        .collect();
    let (match_start, match_end) = find_earliest_char_range(&cleaned, &folded_terms);
    let start_char = match_start.saturating_sub(40);
    let end_char = match_end
        .saturating_add(40)
        .max(start_char.saturating_add(80));
    let mut window = String::with_capacity(96);
    let mut has_more = false;
    for (idx, ch) in cleaned.chars().enumerate() {
        if idx < start_char {
            continue;
        }
        if idx >= end_char {
            has_more = true;
            break;
        }
        window.push(ch);
    }
    let prefix_utf16 = if start_char > 0 { 3_usize } else { 0_usize };
    let highlight_ranges = find_utf16_highlight_ranges(&window, &folded_terms, prefix_utf16);
    let mut text = String::with_capacity(window.len() + 6);
    if start_char > 0 {
        text.push_str("...");
    }
    text.push_str(&window);
    if has_more {
        text.push_str("...");
    }
    SearchSnippet {
        text,
        highlight_ranges,
    }
}

fn fold_search_str(input: &str) -> String {
    if input.is_ascii() {
        return input.to_ascii_lowercase();
    }
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        push_folded_char(ch, &mut out);
    }
    out
}

fn push_folded_char(ch: char, out: &mut String) {
    match ch {
        '\u{00DF}' | '\u{1E9E}' => out.push_str("ss"),
        '\u{03C2}' => out.push('\u{03C3}'),
        _ => {
            for low in ch.to_lowercase() {
                out.push(low);
            }
        }
    }
}

fn find_earliest_char_range(content: &str, terms: &[String]) -> (usize, usize) {
    if terms.is_empty() {
        return (0, 0);
    }
    if content.is_ascii() && terms.iter().all(|t| t.is_ascii()) {
        let lowered = content.to_ascii_lowercase();
        let mut best: Option<(usize, usize)> = None;
        for term in terms {
            if let Some(at) = lowered.find(term.as_str()) {
                let cand = (at, at.saturating_add(term.len()));
                if is_better_earliest(cand, best) {
                    best = Some(cand);
                }
            }
        }
        return best.unwrap_or((0, 0));
    }
    let mut lowered = String::with_capacity(content.len());
    let mut orig_char_for_lower_byte: Vec<usize> = Vec::with_capacity(content.len());
    for (orig_char_idx, ch) in content.chars().enumerate() {
        push_folded_char(ch, &mut lowered);
        orig_char_for_lower_byte.resize(lowered.len(), orig_char_idx);
    }
    let mut best: Option<(usize, usize)> = None;
    for term in terms {
        if let Some(at_byte) = lowered.find(term.as_str()) {
            let start = orig_char_for_lower_byte.get(at_byte).copied().unwrap_or(0);
            let end_byte = at_byte.saturating_add(term.len());
            let end = end_byte
                .checked_sub(1)
                .and_then(|last| orig_char_for_lower_byte.get(last).copied())
                .map_or(start, |idx| idx.saturating_add(1));
            if is_better_earliest((start, end), best) {
                best = Some((start, end));
            }
        }
    }
    best.unwrap_or((0, 0))
}

fn is_better_earliest(cand: (usize, usize), best: Option<(usize, usize)>) -> bool {
    match best {
        None => true,
        Some(prev) => {
            cand.0 < prev.0
                || (cand.0 == prev.0
                    && cand.1.saturating_sub(cand.0) > prev.1.saturating_sub(prev.0))
        }
    }
}

fn find_utf16_highlight_ranges(
    window: &str,
    terms: &[String],
    offset_utf16: usize,
) -> Vec<SearchHighlightRange> {
    if window.is_empty() || terms.is_empty() {
        return Vec::new();
    }
    let mut lowered = String::with_capacity(window.len());
    let mut orig_start_cu: Vec<usize> = Vec::with_capacity(window.len());
    let mut orig_end_cu: Vec<usize> = Vec::with_capacity(window.len());
    let mut cu_pos = 0_usize;
    for ch in window.chars() {
        let cu_next = cu_pos.saturating_add(ch.len_utf16());
        push_folded_char(ch, &mut lowered);
        orig_start_cu.resize(lowered.len(), cu_pos);
        orig_end_cu.resize(lowered.len(), cu_next);
        cu_pos = cu_next;
    }
    let mut ranges = Vec::new();
    let mut cursor = 0_usize;
    let mut last_orig_end = 0_usize;
    while let Some(tail) = lowered.get(cursor..) {
        if tail.is_empty() {
            break;
        }
        let Some((rel, best_len)) = find_next_term(tail, terms) else {
            break;
        };
        let f_start = cursor.saturating_add(rel);
        let f_end = f_start.saturating_add(best_len);
        let o_start = orig_start_cu.get(f_start).copied().unwrap_or(0);
        let o_end = f_end
            .checked_sub(1)
            .and_then(|last| orig_end_cu.get(last).copied())
            .unwrap_or(o_start);
        if o_end > o_start && o_start >= last_orig_end {
            ranges.push(SearchHighlightRange {
                start: u32::try_from(offset_utf16.saturating_add(o_start)).unwrap_or(u32::MAX),
                end: u32::try_from(offset_utf16.saturating_add(o_end)).unwrap_or(u32::MAX),
            });
            last_orig_end = o_end;
        }
        cursor = f_end;
        while orig_start_cu
            .get(cursor)
            .is_some_and(|&start| start < last_orig_end)
        {
            cursor += 1;
        }
        while cursor < lowered.len() && !lowered.is_char_boundary(cursor) {
            cursor += 1;
        }
    }
    ranges
}

fn find_next_term(tail: &str, terms: &[String]) -> Option<(usize, usize)> {
    let mut best: Option<(usize, usize)> = None;
    for term in terms {
        if let Some(rel) = tail.find(term.as_str()) {
            let len = term.len();
            let better = match best {
                None => true,
                Some((prev_rel, prev_len)) => rel < prev_rel || (rel == prev_rel && len > prev_len),
            };
            if better {
                best = Some((rel, len));
            }
        }
    }
    best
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

    fn utf16_slice(s: &str, range: SearchHighlightRange) -> String {
        let units: Vec<u16> = s.encode_utf16().collect();
        let start = usize::try_from(range.start).unwrap_or(0);
        let end = usize::try_from(range.end).unwrap_or(0);
        String::from_utf16_lossy(units.get(start..end).unwrap_or_default())
    }

    #[test]
    fn strip_markdown_snippet_normalizes_latex_and_preserves_currency() {
        let math = concat!(
            "Throughput $\\tau$ and $\\Delta t = 16\\text{ms}$:\n\n",
            "$$\nT_{\\text{frame}} = \\frac{C_{\\text{layout}} + C_{\\text{paint}}}{\\sqrt{N_{\\text{slivers}}}}\n$$\n\n",
            "Inline \\(\\alpha + \\mathrm{beta}\\) and \\[\\sqrt{x} \\le \\infty\\]. ",
            "Price is $10 to $20 for snake_case_id."
        );
        let stripped = strip_markdown_snippet(math);
        assert_eq!(
            stripped,
            concat!(
                "Throughput \u{03C4} and \u{0394} t = 16ms: ",
                "T_frame = C_layout + C_paint / sqrt(N_slivers) \u{00B7} ",
                "Inline \u{03B1} + beta and sqrt(x) \u{2264} \u{221E}. ",
                "Price is $10 to $20 for snake_case_id."
            )
        );
        assert!(!stripped.contains("\\text"));
        assert!(!stripped.contains("\\frac"));
        assert!(!stripped.contains("$$"));
    }

    #[test]
    fn build_search_snippet_centers_multi_term_and_emits_utf16_ranges() {
        let md = "## Clean **WAL** Pattern\n\nUse `wal_checkpoint`.";
        let s1 = build_search_snippet(md, &["wal"]);
        assert_eq!(s1.text, "Clean WAL Pattern \u{00B7} Use wal_checkpoint.");
        assert!(!s1.text.contains('['));
        let matched1: Vec<String> = s1
            .highlight_ranges
            .iter()
            .map(|&r| utf16_slice(&s1.text, r))
            .collect();
        assert_eq!(matched1, vec!["WAL", "wal"]);

        let turkish = "## **İstanbul** Notes\n\nCheck `snake_case_id` target.";
        let s2 = build_search_snippet(turkish, &["target"]);
        assert_eq!(
            s2.text,
            "İstanbul Notes \u{00B7} Check snake_case_id target."
        );
        assert_eq!(
            s2.highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&s2.text, r))
                .collect::<Vec<_>>(),
            vec!["target"]
        );

        let emoji = "Prefix \u{1F525} \u{0130}stanbul \u{1F680} launch";
        let s3 = build_search_snippet(emoji, &["\u{1F680}", "\u{0130}stanbul"]);
        assert_eq!(
            s3.highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&s3.text, r))
                .collect::<Vec<_>>(),
            vec!["\u{0130}stanbul", "\u{1F680}"]
        );

        let long_doc = format!(
            "{}SQLite checkpoint tuning{}",
            "a ".repeat(40),
            " b".repeat(40)
        );
        let s4 = build_search_snippet(&long_doc, &["missing", "checkpoint"]);
        assert!(s4.text.starts_with("..."));
        assert!(s4.text.ends_with("..."));
        assert_eq!(
            s4.highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&s4.text, r))
                .collect::<Vec<_>>(),
            vec!["checkpoint"]
        );

        let cjk = build_search_snippet("## 設計メモ\n\n**API設計**の詳細", &["api設計"]);
        assert_eq!(cjk.text, "設計メモ \u{00B7} API設計の詳細");
        assert_eq!(
            cjk.highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&cjk.text, r))
                .collect::<Vec<_>>(),
            vec!["API設計"]
        );
        assert_eq!(build_search_snippet("```\n```", &["x"]).text, "");
        assert_eq!(build_search_snippet("", &["x"]).text, "");
    }

    #[test]
    fn strip_markdown_snippet_strips_gfm_tables_and_thematic_breaks_with_exact_utf16_ranges() {
        let report = concat!(
            "## Benchmarks\n\n",
            "| Layer | Engine | Target |\n",
            "| :--- | :---: | ---: |\n",
            "| Daemon | **Rust Tokio** | <= 30 MB |\n",
            "| Storage | `SQLite WAL` | p95 <= 15 ms |\n\n",
            "---\n\n",
            "Frame budget stays under 16ms."
        );
        let stripped = strip_markdown_snippet(report);
        assert_eq!(
            stripped,
            concat!(
                "Benchmarks \u{00B7} ",
                "Layer, Engine, Target \u{00B7} ",
                "Daemon, Rust Tokio, <= 30 MB \u{00B7} ",
                "Storage, SQLite WAL, p95 <= 15 ms \u{00B7} ",
                "Frame budget stays under 16ms."
            )
        );
        assert!(!stripped.contains('|'));
        assert!(!stripped.contains("---"));

        let s_ascii = build_search_snippet(report, &["wal"]);
        assert!(!s_ascii.text.contains('|'));
        assert_eq!(
            s_ascii
                .highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&s_ascii.text, r))
                .collect::<Vec<_>>(),
            vec!["WAL"]
        );

        let mixed = concat!(
            "***\n",
            "___\n",
            "| 地域 | Status | Note |\n",
            "| --- | --- | --- |\n",
            "| 東京 \u{1F680} | **İstanbul** | `a | b` and x\\|y |\n"
        );
        let s_uni = build_search_snippet(mixed, &["\u{1F680}", "İstanbul", "東京"]);
        assert_eq!(
            s_uni.text,
            "地域, Status, Note \u{00B7} 東京 \u{1F680}, İstanbul, a | b and x|y"
        );
        assert_eq!(
            s_uni
                .highlight_ranges
                .iter()
                .map(|&r| utf16_slice(&s_uni.text, r))
                .collect::<Vec<_>>(),
            vec!["東京", "\u{1F680}", "İstanbul"]
        );

        // Rust closures and logical OR outside table syntax are preserved.
        let code = "conn.query_row(sql, [], |r| r.get(0)) || fallback";
        assert_eq!(strip_markdown_snippet(code), code);
    }
}
