//! Static prompt assembly and lazy per-thread nested rule injection for workspace file tools.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::tools::ToolExecutionOutput;
use crate::tools::rules::{
    KV_THREAD_INJECTED_RULES_PREFIX, MAX_STATIC_INSTRUCTIONS_BYTES,
    discover_nested_and_scoped_rules, discover_user_global_instructions,
    external_user_dirs_enabled, normalize_rule_rel,
};
use crate::tools::skills;

type InjectedRulesCache = HashMap<(PathBuf, String), HashSet<String>>;
static INJECTED_RULES_CACHE: LazyLock<Mutex<InjectedRulesCache>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Maximum total bytes of lazy nested/scoped rules appended to a single tool result.
const MAX_NESTED_RULES_BYTES: usize = 16 * 1024;
/// Maximum touched file paths extracted from `grep`/`glob` tool output.
const MAX_EXTRACTED_PATHS: usize = 64;
/// Maximum injected nested rule keys tracked per thread.
const MAX_INJECTED_RULES_PER_THREAD: usize = 256;

/// Assembles the static instructions block (user-global first, then workspace roots) wrapped in
/// `<untrusted_workspace_file>` tags and bounded to `MAX_STATIC_INSTRUCTIONS_BYTES`.
pub(crate) fn build_static_instructions_block(
    storage: &StorageHandle,
    roots: &[PathBuf],
    home_dir: Option<&Path>,
) -> String {
    let data_dir = storage.db_path().parent();
    let include_external = external_user_dirs_enabled(storage);
    let mut instr = String::new();
    for (label, text) in discover_user_global_instructions(data_dir, home_dir, include_external) {
        append_wrapped_instruction(&mut instr, &label, &text);
    }
    for root in roots {
        for (path, text) in skills::discover_workspace_instructions(root) {
            let label = path.strip_prefix(root).map_or_else(
                |_| {
                    path.file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("AGENTS.md")
                        .to_owned()
                },
                |r| r.to_string_lossy().replace('\\', "/"),
            );
            append_wrapped_instruction(&mut instr, &label, &text);
        }
    }
    truncate_utf8(instr, MAX_STATIC_INSTRUCTIONS_BYTES)
}

fn append_wrapped_instruction(dst: &mut String, label: &str, text: &str) {
    if !dst.is_empty() {
        dst.push_str("\n\n");
    }
    dst.push_str(&skills::format_untrusted_instruction(label, text));
}

fn truncate_utf8(mut text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let cut = text.floor_char_boundary(max_bytes);
    text.truncate(cut);
    text.push_str("\n[...truncated...]");
    text
}

/// Discovers unseen nested ancestor and path-scoped `.claude/rules/*.md` files touched by a
/// workspace file tool (`read`, `edit`, `write`, `grep`, `glob`) and appends them once per thread
/// to `out.output_text` inside `<untrusted_workspace_file>` tags.
pub(crate) fn append_lazy_rules_for_tool(
    storage: &StorageHandle,
    roots: &[PathBuf],
    thread_id: &str,
    tool_name: &str,
    args: &Value,
    out: &mut ToolExecutionOutput,
) {
    let Some((root, touched)) = extract_touched_paths(roots, tool_name, args, &out.output_text)
    else {
        return;
    };
    if touched.is_empty() {
        return;
    }
    let discovered = discover_nested_and_scoped_rules(root, &touched);
    if discovered.is_empty() {
        return;
    }
    let root_tag =
        std::fs::canonicalize(root).map_or_else(|_| root.to_path_buf(), normalize_windows_verbatim);
    let root_hash = blake3::hash(root_tag.to_string_lossy().as_bytes()).to_hex();
    let prefix = root_hash.as_str().get(..12).unwrap_or(root_hash.as_str());

    let keys: Vec<String> = discovered
        .iter()
        .map(|(rel, _)| format!("{prefix}:{rel}"))
        .collect();
    let claimed: HashSet<String> = claim_unseen_rules(storage, thread_id, &keys)
        .into_iter()
        .collect();
    if claimed.is_empty() {
        return;
    }

    let mut block = String::new();
    for ((rel, text), key) in discovered.into_iter().zip(keys) {
        if claimed.contains(&key) {
            append_wrapped_instruction(&mut block, &rel, &text);
        }
    }
    if block.is_empty() {
        return;
    }
    let bounded = truncate_utf8(block, MAX_NESTED_RULES_BYTES);
    if !out.output_text.is_empty() {
        out.output_text.push_str("\n\n");
    }
    out.output_text.push_str(&bounded);
}

fn extract_touched_paths<'a>(
    roots: &'a [PathBuf],
    tool_name: &str,
    args: &'a Value,
    output_text: &str,
) -> Option<(&'a Path, Vec<String>)> {
    let primary = roots.first()?;
    match tool_name {
        "read" | "edit" | "write" | "fs_write" | "fs_multi_edit" => {
            let raw = args.get("path").and_then(Value::as_str)?;
            let (root, rel) =
                crate::agent_context::resolve_root_and_path(roots, raw).unwrap_or((primary, raw));
            Some((root, vec![normalize_rule_rel(rel)]))
        }
        "grep" => {
            let (root, mut paths) = if let Some(sub) = args.get("subpath").and_then(Value::as_str) {
                let (r, rel) = crate::agent_context::resolve_root_and_path(roots, sub)
                    .unwrap_or((primary, sub));
                (r, vec![normalize_rule_rel(rel)])
            } else {
                (primary.as_path(), Vec::new())
            };
            extract_grep_output_paths(output_text, &mut paths);
            Some((root, paths))
        }
        "glob" => {
            let pattern = args.get("pattern").and_then(Value::as_str)?;
            let (root, pat) = crate::agent_context::resolve_root_and_path(roots, pattern)
                .unwrap_or((primary, pattern));
            let mut paths = Vec::new();
            if let Some(dir_prefix) = static_glob_dir_prefix(pat) {
                paths.push(dir_prefix);
            }
            extract_glob_output_paths(output_text, &mut paths);
            Some((root, paths))
        }
        _ => None,
    }
}

fn static_glob_dir_prefix(pattern: &str) -> Option<String> {
    let norm = normalize_rule_rel(pattern);
    let mut prefix_parts = Vec::new();
    for seg in norm.split('/') {
        if seg.contains(['*', '?', '[', '{']) {
            break;
        }
        prefix_parts.push(seg);
    }
    (!prefix_parts.is_empty()).then(|| prefix_parts.join("/"))
}

fn extract_grep_output_paths(output_text: &str, out: &mut Vec<String>) {
    let mut seen: HashSet<String> = out.iter().cloned().collect();
    for line in output_text.lines() {
        if out.len() >= MAX_EXTRACTED_PATHS {
            break;
        }
        let Some((path_part, rest)) = line.split_once(':') else {
            continue;
        };
        let has_line_num = rest
            .split_once(':')
            .is_some_and(|(num, _)| !num.is_empty() && num.bytes().all(|b| b.is_ascii_digit()));
        if !has_line_num {
            continue;
        }
        let clean = normalize_rule_rel(path_part);
        if !clean.is_empty() && seen.insert(clean.clone()) {
            out.push(clean);
        }
    }
}

fn extract_glob_output_paths(output_text: &str, out: &mut Vec<String>) {
    let mut seen: HashSet<String> = out.iter().cloned().collect();
    for line in output_text.lines() {
        if out.len() >= MAX_EXTRACTED_PATHS {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('[') || trimmed.starts_with('(') {
            continue;
        }
        let clean = normalize_rule_rel(trimmed);
        if !clean.is_empty() && seen.insert(clean.clone()) {
            out.push(clean);
        }
    }
}

fn claim_unseen_rules(
    storage: &StorageHandle,
    thread_id: &str,
    candidates: &[String],
) -> Vec<String> {
    let mut guard = bistre_protocol::lock_or_recover(&INJECTED_RULES_CACHE, "injected_rules");
    let kv_key = format!("{KV_THREAD_INJECTED_RULES_PREFIX}{thread_id}");
    let cache_key = (storage.db_path().to_path_buf(), thread_id.to_owned());
    let entry = guard
        .entry(cache_key)
        .or_insert_with(|| match storage.get_kv_meta(&kv_key) {
            Ok(Some(raw)) => match serde_json::from_str::<Vec<String>>(&raw) {
                Ok(list) => list.into_iter().collect(),
                Err(err) => {
                    tracing::warn!(%err, "malformed injected_rules metadata; starting empty");
                    HashSet::new()
                }
            },
            Ok(None) => HashSet::new(),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "injected_rules metadata unreadable; starting empty"
                );
                HashSet::new()
            }
        });
    let mut newly_claimed = Vec::new();
    for key in candidates {
        if entry.len() >= MAX_INJECTED_RULES_PER_THREAD {
            break;
        }
        if entry.insert(key.clone()) {
            newly_claimed.push(key.clone());
        }
    }
    if !newly_claimed.is_empty() {
        let mut sorted: Vec<String> = entry.iter().cloned().collect();
        sorted.sort();
        match serde_json::to_string(&sorted) {
            Ok(encoded) => {
                if let Err(err) = storage.set_kv_meta(kv_key, encoded) {
                    tracing::warn!(
                        key = err.key.as_key(),
                        "failed to persist injected_rules metadata"
                    );
                }
            }
            Err(err) => {
                tracing::warn!(%err, "failed to serialize injected_rules metadata");
            }
        }
    }
    newly_claimed
}
