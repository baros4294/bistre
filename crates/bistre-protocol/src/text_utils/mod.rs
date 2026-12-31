//! Relocatable `data_dir` path helpers, O(len) single-pass ID reference rewriter,
//! HTML escaping, `RUST_LOG` level parsing, and Unicode case-fold-safe search snippet builder.

mod snippet;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::path::{Component, Path};

use crate::path_utils::{canonicalize_existing_ancestor, normalize_windows_verbatim};

pub use crate::snippet_markdown::strip_markdown_snippet;
pub use snippet::{SearchSnippet, build_search_snippet};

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

fn is_uuid_36(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.get(8) == Some(&b'-')
        && b.get(13) == Some(&b'-')
        && b.get(18) == Some(&b'-')
        && b.get(23) == Some(&b'-')
}

fn is_lower_hex_byte(b: u8) -> bool {
    matches!(b, b'0'..=b'9' | b'a'..=b'f')
}

fn is_hex64(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 64 && b.iter().all(|&c| is_lower_hex_byte(c))
}

/// Owned, incrementally populated single-pass ID reference rewriter (`O(len)` for 36-byte
/// hyphenated UUIDs and 64-byte lowercase BLAKE3 hex IDs with zero allocations on misses, plus
/// a fallback list for non-standard keys).
#[derive(Debug, Default)]
pub struct IdRefRewriter {
    uuid_map: HashMap<String, String>,
    hex64_map: HashMap<String, String>,
    fallback_pairs: Vec<(String, String)>,
}

impl IdRefRewriter {
    /// Creates an empty rewriter without allocating any map or vector capacity.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns `true` when no replacement mappings have been inserted.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.uuid_map.is_empty() && self.hex64_map.is_empty() && self.fallback_pairs.is_empty()
    }

    /// Inserts an `(old_id, new_id)` replacement pair into the matching length/format bucket.
    pub fn insert(&mut self, old: impl Into<String>, new: impl Into<String>) {
        let old = old.into();
        let new = new.into();
        if old.is_empty() || old == new {
            return;
        }
        if is_hex64(&old) {
            self.hex64_map.insert(old, new);
        } else if is_uuid_36(&old) {
            self.uuid_map.insert(old, new);
        } else if let Some((_, existing_new)) =
            self.fallback_pairs.iter_mut().find(|(k, _)| *k == old)
        {
            *existing_new = new;
        } else {
            self.fallback_pairs.push((old, new));
        }
    }

    #[must_use]
    pub fn rewrite(&self, mut text: String) -> String {
        if text.is_empty() || self.is_empty() {
            return text;
        }
        let has_hex64 = !self.hex64_map.is_empty() && text.len() >= 64;
        let has_uuid = !self.uuid_map.is_empty() && text.len() >= 36;
        if has_hex64 || has_uuid {
            text = self.rewrite_fixed_ids(text, has_hex64, has_uuid);
        }
        if !self.fallback_pairs.is_empty() {
            for (old, new) in &self.fallback_pairs {
                if text.contains(old.as_str()) {
                    text = text.replace(old.as_str(), new.as_str());
                }
            }
        }
        text
    }

    fn rewrite_fixed_ids(&self, text: String, has_hex64: bool, has_uuid: bool) -> String {
        let bytes = text.as_bytes();
        let min_len = if has_uuid { 36 } else { 64 };
        let Some(last_start) = bytes.len().checked_sub(min_len) else {
            return text;
        };
        let mut out: Option<String> = None;
        let (mut copied_until, mut i, mut hex_run_end) = (0_usize, 0_usize, 0_usize);
        while i <= last_start {
            if has_hex64
                && i + 64 <= bytes.len()
                && bytes.get(i).is_some_and(|&b| is_lower_hex_byte(b))
            {
                if hex_run_end <= i {
                    hex_run_end = i + 1;
                    while bytes
                        .get(hex_run_end)
                        .is_some_and(|&b| is_lower_hex_byte(b))
                    {
                        hex_run_end += 1;
                    }
                }
                if hex_run_end >= i + 64
                    && let Some(cand) = text.get(i..i + 64)
                    && let Some(repl) = self.hex64_map.get(cand)
                {
                    let buf = out.get_or_insert_with(|| String::with_capacity(text.len()));
                    if let Some(prefix) = text.get(copied_until..i) {
                        buf.push_str(prefix);
                    }
                    buf.push_str(repl);
                    i += 64;
                    copied_until = i;
                    continue;
                }
                if !has_uuid && hex_run_end - i < 64 {
                    i = hex_run_end + 1;
                    continue;
                }
            }
            if has_uuid
                && i + 36 <= bytes.len()
                && bytes.get(i + 8) == Some(&b'-')
                && bytes.get(i + 13) == Some(&b'-')
                && bytes.get(i + 18) == Some(&b'-')
                && bytes.get(i + 23) == Some(&b'-')
                && let Some(cand) = text.get(i..i + 36)
                && let Some(repl) = self.uuid_map.get(cand)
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
