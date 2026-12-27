//! Static prompt assembly and lazy per-thread nested rule injection for workspace file tools.

#[cfg(feature = "desktop-host")]
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::sync::{LazyLock, Mutex};

use bistre_storage::StorageHandle;
#[cfg(feature = "desktop-host")]
use serde_json::Value;

#[cfg(feature = "desktop-host")]
use crate::tools::ToolExecutionOutput;
#[cfg(feature = "desktop-host")]
use crate::tools::rules::{
    KV_THREAD_INJECTED_RULES_PREFIX, discover_nested_and_scoped_rules, normalize_rule_rel,
};
use crate::tools::rules::{
    MAX_STATIC_INSTRUCTIONS_BYTES, discover_user_global_instructions, external_user_dirs_enabled,
};
use crate::tools::skills;

#[cfg(feature = "desktop-host")]
type InjectedRulesCache = HashMap<(PathBuf, String), HashSet<String>>;
#[cfg(feature = "desktop-host")]
static INJECTED_RULES_CACHE: LazyLock<Mutex<InjectedRulesCache>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[cfg(feature = "desktop-host")]
const MAX_NESTED_RULES_BYTES: usize = 16 * 1024;
#[cfg(feature = "desktop-host")]
const MAX_EXTRACTED_PATHS: usize = 64;
#[cfg(feature = "desktop-host")]
const MAX_INJECTED_RULES_PER_THREAD: usize = 256;

/// Assembles the static instructions block (user-global first, then workspace roots) wrapped in
/// randomized-nonce `<untrusted_data_*>` tags with raw content budgeted to
/// `MAX_STATIC_INSTRUCTIONS_BYTES` before wrapping.
pub(crate) fn build_static_instructions_block(
    storage: &StorageHandle,
    roots: &[PathBuf],
    home_dir: Option<&Path>,
) -> String {
    let mut instr = String::new();
    let mut remaining = MAX_STATIC_INSTRUCTIONS_BYTES;
    for (label, text) in discover_user_global_instructions(
        storage.db_path().parent(),
        home_dir,
        external_user_dirs_enabled(storage),
    ) {
        if !append_wrapped_budgeted(&mut instr, &label, &text, &mut remaining) {
            break;
        }
    }
    for root in roots {
        if remaining == 0 {
            break;
        }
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
            if !append_wrapped_budgeted(&mut instr, &label, &text, &mut remaining) {
                break;
            }
        }
    }
    instr
}

fn append_wrapped_budgeted(
    dst: &mut String,
    label: &str,
    text: &str,
    remaining_budget: &mut usize,
) -> bool {
    if *remaining_budget == 0 {
        return false;
    }
    let body = format!("[Workspace instructions from {label}]\n{text}");
    let consumed = body.len().min(*remaining_budget);
    let wrapped = crate::tools::untrusted::wrap_untrusted_bounded(
        &format!("workspace_file:{label}"),
        &body,
        *remaining_budget,
    );
    *remaining_budget = remaining_budget.saturating_sub(consumed);
    if !dst.is_empty() {
        dst.push_str("\n\n");
    }
    dst.push_str(&wrapped);
    *remaining_budget > 0
}

/// Discovers unseen nested ancestor and path-scoped `.claude/rules/*.md` files touched by a
/// workspace file tool (`read`, `edit`, `write`, `grep`, `glob`) and appends them once per thread
/// to `out.output_text` inside randomized-nonce `<untrusted_data_*>` tags.
#[cfg(feature = "desktop-host")]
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
    let discovered = discover_nested_and_scoped_rules(root, &touched);
    if discovered.is_empty() {
        return;
    }
    let root_tag = crate::platform::path_policy::canonicalize_or_normalize(root);
    let hash = blake3::hash(root_tag.to_string_lossy().as_bytes()).to_hex();
    let prefix = hash.as_str().get(..12).unwrap_or(hash.as_str());
    let keys: Vec<String> = discovered
        .iter()
        .map(|(rel, _)| format!("{prefix}:{rel}"))
        .collect();
    let mut existing = load_injected_rules(storage, thread_id);
    let mut slots_left = MAX_INJECTED_RULES_PER_THREAD.saturating_sub(existing.len());
    let mut block = String::new();
    let mut remaining = MAX_NESTED_RULES_BYTES;
    let mut appended_keys = Vec::new();
    for ((rel, text), key) in discovered.into_iter().zip(keys) {
        if slots_left == 0 || remaining == 0 {
            break;
        }
        if !existing.insert(key.clone()) {
            continue;
        }
        let has_budget_left = append_wrapped_budgeted(&mut block, &rel, &text, &mut remaining);
        appended_keys.push(key);
        slots_left = slots_left.saturating_sub(1);
        if !has_budget_left {
            break;
        }
    }
    if !appended_keys.is_empty() {
        record_injected_rules(storage, thread_id, &appended_keys);
    }
    if !block.is_empty() {
        if !out.output_text.is_empty() {
            out.output_text.push_str("\n\n");
        }
        out.output_text.push_str(&block);
    }
}

#[cfg(feature = "desktop-host")]
fn extract_touched_paths<'a>(
    roots: &'a [PathBuf],
    tool_name: &str,
    args: &'a Value,
    output_text: &str,
) -> Option<(&'a Path, Vec<String>)> {
    let primary = roots.first()?;
    let resolve = |raw: &'a str| {
        crate::agent_context::resolve_workspace_path(roots, raw).unwrap_or((primary, raw))
    };
    match tool_name {
        "read" | "edit" | "write" | "fs_write" | "fs_multi_edit" => {
            let (root, rel) = resolve(args.get("path").and_then(Value::as_str)?);
            Some((root, vec![normalize_rule_rel(rel)]))
        }
        "grep" => {
            let (root, mut paths) = args.get("subpath").and_then(Value::as_str).map_or_else(
                || (primary.as_path(), Vec::new()),
                |sub| {
                    let (r, rel) = resolve(sub);
                    (r, vec![normalize_rule_rel(rel)])
                },
            );
            collect_output_paths(output_text, true, &mut paths);
            Some((root, paths))
        }
        "glob" => {
            let (root, pat) = resolve(args.get("pattern").and_then(Value::as_str)?);
            let mut paths: Vec<String> = static_glob_dir_prefix(pat).into_iter().collect();
            collect_output_paths(output_text, false, &mut paths);
            Some((root, paths))
        }
        _ => None,
    }
}

#[cfg(feature = "desktop-host")]
fn static_glob_dir_prefix(pattern: &str) -> Option<String> {
    let norm = normalize_rule_rel(pattern);
    let parts: Vec<&str> = norm
        .split('/')
        .take_while(|seg| !seg.contains(['*', '?', '[', '{']))
        .collect();
    (!parts.is_empty()).then(|| parts.join("/"))
}

#[cfg(feature = "desktop-host")]
fn collect_output_paths(output_text: &str, is_grep: bool, out: &mut Vec<String>) {
    let mut seen: HashSet<String> = out.iter().cloned().collect();
    for line in output_text.lines() {
        if out.len() >= MAX_EXTRACTED_PATHS {
            break;
        }
        let trimmed_line = line.trim();
        if trimmed_line.starts_with("<untrusted_data_")
            || trimmed_line.starts_with("</untrusted_data_")
        {
            continue;
        }
        let raw = if is_grep {
            let Some((path_part, rest)) = line.split_once(':') else {
                continue;
            };
            let has_line = rest
                .split_once(':')
                .is_some_and(|(n, _)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
            if !has_line {
                continue;
            }
            path_part
        } else {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with(['[', '(']) {
                continue;
            }
            trimmed
        };
        let clean = normalize_rule_rel(raw);
        if !clean.is_empty() && seen.insert(clean.clone()) {
            out.push(clean);
        }
    }
}

#[cfg(feature = "desktop-host")]
fn cached_rules_entry<'a>(
    guard: &'a mut InjectedRulesCache,
    storage: &StorageHandle,
    thread_id: &str,
) -> &'a mut HashSet<String> {
    let kv_key = format!("{KV_THREAD_INJECTED_RULES_PREFIX}{thread_id}");
    let cache_key = (storage.db_path().to_path_buf(), thread_id.to_owned());
    guard
        .entry(cache_key)
        .or_insert_with(|| match storage.get_kv_meta(&kv_key) {
            Ok(Some(raw)) => match serde_json::from_str::<Vec<String>>(&raw) {
                Ok(list) => list.into_iter().collect(),
                Err(err) => {
                    tracing::warn!(%err, "injected_rules json corrupt");
                    HashSet::new()
                }
            },
            Ok(None) => HashSet::new(),
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "injected_rules unreadable");
                HashSet::new()
            }
        })
}

#[cfg(feature = "desktop-host")]
fn load_injected_rules(storage: &StorageHandle, thread_id: &str) -> HashSet<String> {
    let mut guard = bistre_protocol::lock_or_recover(&INJECTED_RULES_CACHE, "injected_rules");
    cached_rules_entry(&mut guard, storage, thread_id).clone()
}

#[cfg(feature = "desktop-host")]
fn record_injected_rules(storage: &StorageHandle, thread_id: &str, appended: &[String]) {
    let mut guard = bistre_protocol::lock_or_recover(&INJECTED_RULES_CACHE, "injected_rules");
    let entry = cached_rules_entry(&mut guard, storage, thread_id);
    let mut changed = false;
    for key in appended {
        if entry.len() >= MAX_INJECTED_RULES_PER_THREAD {
            break;
        }
        if entry.insert(key.clone()) {
            changed = true;
        }
    }
    if changed {
        let kv_key = format!("{KV_THREAD_INJECTED_RULES_PREFIX}{thread_id}");
        let mut sorted: Vec<String> = entry.iter().cloned().collect();
        sorted.sort();
        if let Ok(encoded) = serde_json::to_string(&sorted)
            && let Err(err) = storage.set_kv_meta(kv_key, encoded)
        {
            tracing::warn!(key = err.key.as_key(), "failed to persist injected_rules");
        }
    }
}
