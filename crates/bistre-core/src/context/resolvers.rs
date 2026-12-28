//! Real Rust `@file`, `@diff`, `@memory`, `@thread`, and `@mcp` context resolvers.
//!
//! Resolves composer `@` mentions inside `bistre-core` using confined workspace reads,
//! bounded git diff execution, SQLite memory/thread queries, and local-first MCP
//! resource reads. Every untrusted resolved payload is wrapped with `wrap_untrusted`.

#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{
    BistreResult, ContextMentionKind, ContextMentionRequest, ResolveContextResponse,
    ResolvedContextItem,
};
use bistre_storage::StorageHandle;

#[cfg(feature = "desktop-host")]
use crate::agent_context::resolve_workspace_path;
use crate::agent_context::workspace_roots_for;
#[cfg(feature = "desktop-host")]
use crate::tools::secret_paths::{is_forbidden_secret_path, read_workspace_file_confined};
use crate::tools::untrusted::wrap_untrusted;

#[path = "resolvers_diff.rs"]
mod diff;

pub(crate) const MAX_RESOLVED_BYTES: usize = 32 * 1024;
pub(crate) const MAX_MENTIONS_PER_CALL: usize = 16;

/// Resolves a batch of `@` context mentions for `thread_id`.
pub(crate) async fn resolve_context_mentions(
    storage: &Arc<StorageHandle>,
    thread_id: &str,
    mentions: Vec<ContextMentionRequest>,
) -> BistreResult<ResolveContextResponse> {
    if mentions.is_empty() {
        return Ok(ResolveContextResponse { items: Vec::new() });
    }
    let capped: Vec<ContextMentionRequest> =
        mentions.into_iter().take(MAX_MENTIONS_PER_CALL).collect();
    let tid = thread_id.to_owned();
    let (ws_roots, mut slots, diff_targets) =
        crate::off_worker::off_worker(storage, move |store| {
            let ws_roots = workspace_roots_for(store, Some(&tid));
            let mut slots: Vec<Option<ResolvedContextItem>> = Vec::with_capacity(capped.len());
            let mut diff_targets: Vec<(usize, String)> = Vec::new();
            for (idx, req) in capped.into_iter().enumerate() {
                if req.kind == ContextMentionKind::Diff {
                    slots.push(None);
                    diff_targets.push((idx, req.target));
                } else {
                    slots.push(Some(resolve_sync_mention(store, &ws_roots, &req)));
                }
            }
            Ok((ws_roots, slots, diff_targets))
        })
        .await?;

    for (idx, target) in diff_targets {
        let item = diff::resolve_diff(&ws_roots, &target).await;
        if let Some(slot) = slots.get_mut(idx) {
            *slot = Some(item);
        }
    }

    let items = slots.into_iter().flatten().collect();
    Ok(ResolveContextResponse { items })
}

fn resolve_sync_mention(
    storage: &StorageHandle,
    ws_roots: &[PathBuf],
    req: &ContextMentionRequest,
) -> ResolvedContextItem {
    match req.kind {
        ContextMentionKind::File => resolve_file(ws_roots, &req.target),
        ContextMentionKind::Memory => resolve_memory(storage, &req.target),
        ContextMentionKind::Thread => resolve_thread(storage, &req.target),
        ContextMentionKind::Mcp => resolve_mcp(storage, &req.target),
        ContextMentionKind::Unknown | ContextMentionKind::Diff => {
            error_item(req.kind, &req.target, "unsupported_mention_kind")
        }
    }
}

#[cfg(feature = "desktop-host")]
fn resolve_file(roots: &[PathBuf], target: &str) -> ResolvedContextItem {
    let rel = target.trim();
    if rel.is_empty() {
        return error_item(ContextMentionKind::File, target, "empty_file_target");
    }
    if roots.is_empty() {
        return error_item(ContextMentionKind::File, rel, "no_workspace_root");
    }
    if is_forbidden_secret_path(rel) {
        return error_item(ContextMentionKind::File, rel, "forbidden_secret_path");
    }
    let mut first_err: Option<String> = None;
    let routed = resolve_workspace_path(roots, rel);
    if let Some((routed_root, routed_rel)) = routed {
        if is_forbidden_secret_path(routed_rel) {
            return error_item(ContextMentionKind::File, rel, "forbidden_secret_path");
        }
        match read_file_as_item(routed_root, routed_rel, rel) {
            Ok(item) => return item,
            Err(detail) => first_err = Some(detail),
        }
    }
    for root in roots {
        if routed.is_some_and(|(r, p)| r == root.as_path() && p == rel) {
            continue;
        }
        match read_file_as_item(root, rel, rel) {
            Ok(item) => return item,
            Err(detail) => {
                if first_err.is_none() {
                    first_err = Some(detail);
                }
            }
        }
    }
    error_item(
        ContextMentionKind::File,
        rel,
        first_err.as_deref().unwrap_or("not_found"),
    )
}

#[cfg(not(feature = "desktop-host"))]
fn resolve_file(_roots: &[PathBuf], target: &str) -> ResolvedContextItem {
    error_item(
        ContextMentionKind::File,
        target.trim(),
        "workspace_tools_unsupported",
    )
}

#[cfg(feature = "desktop-host")]
fn read_file_as_item(
    root: &Path,
    rel_in_root: &str,
    display_target: &str,
) -> Result<ResolvedContextItem, String> {
    read_workspace_file_confined(root, rel_in_root, MAX_RESOLVED_BYTES as u64, "mention_file")
        .map(|bytes| {
            let text = String::from_utf8_lossy(&bytes);
            let (clipped, truncated) = clip_utf8(&text, MAX_RESOLVED_BYTES);
            ResolvedContextItem {
                kind: ContextMentionKind::File,
                target: display_target.to_owned(),
                label: format!("@file:{display_target}"),
                content: wrap_untrusted(&format!("file:{display_target}"), clipped),
                truncated,
                ok: true,
                error_detail: None,
            }
        })
        .map_err(|err| {
            err.detail_code
                .unwrap_or_else(|| err.key.as_key().to_owned())
        })
}

fn resolve_memory(storage: &StorageHandle, target: &str) -> ResolvedContextItem {
    let query = target.trim().to_ascii_lowercase();
    let entries = match storage.list_memory_entries(None) {
        Ok(list) => list,
        Err(err) => {
            return error_item(ContextMentionKind::Memory, target, err.key.as_key());
        }
    };
    let mut lines = Vec::new();
    for entry in entries {
        if !query.is_empty()
            && !entry.key.to_ascii_lowercase().contains(&query)
            && !entry.content.to_ascii_lowercase().contains(&query)
        {
            continue;
        }
        lines.push(format!(
            "- [{}] {}: {}",
            entry.scope.as_str(),
            entry.key,
            entry.content
        ));
        if lines.len() >= 25 {
            break;
        }
    }
    let body = if lines.is_empty() {
        "(no matching saved memory entries)".to_owned()
    } else {
        lines.join("\n")
    };
    let (clipped, truncated) = clip_utf8(&body, MAX_RESOLVED_BYTES);
    ResolvedContextItem {
        kind: ContextMentionKind::Memory,
        target: target.trim().to_owned(),
        label: if query.is_empty() {
            "@memory".to_owned()
        } else {
            format!("@memory:{}", target.trim())
        },
        content: wrap_untrusted("saved_memory", clipped),
        truncated,
        ok: true,
        error_detail: None,
    }
}

fn resolve_thread(storage: &StorageHandle, target: &str) -> ResolvedContextItem {
    let thread_id = target.trim();
    if thread_id.is_empty() {
        return error_item(ContextMentionKind::Thread, target, "empty_thread_id");
    }
    let nodes = match storage.list_nodes(thread_id) {
        Ok(list) => list,
        Err(err) => return error_item(ContextMentionKind::Thread, thread_id, err.key.as_key()),
    };
    let start = nodes.len().saturating_sub(20);
    let parts: Vec<String> = nodes
        .get(start..)
        .unwrap_or(&[])
        .iter()
        .map(|node| format!("[{}]: {}", node.role.as_str(), node.content))
        .collect();
    let out = parts.join("\n\n");
    let body = if out.trim().is_empty() {
        "(empty thread)".to_owned()
    } else {
        out.trim_end().to_owned()
    };
    let (clipped, truncated) = clip_utf8(&body, MAX_RESOLVED_BYTES);
    ResolvedContextItem {
        kind: ContextMentionKind::Thread,
        target: thread_id.to_owned(),
        label: format!("@thread:{thread_id}"),
        content: wrap_untrusted(&format!("thread:{thread_id}"), clipped),
        truncated,
        ok: true,
        error_detail: None,
    }
}

fn resolve_mcp(storage: &StorageHandle, target: &str) -> ResolvedContextItem {
    let clean = target.trim();
    let servers = match crate::settings_bundle::read_mcp_servers(storage) {
        Ok(list) => list,
        Err(err) => return error_item(ContextMentionKind::Mcp, clean, err.key.as_key()),
    };
    let matched: Vec<_> = servers
        .into_iter()
        .filter(|s| {
            clean.is_empty()
                || s.id.eq_ignore_ascii_case(clean)
                || s.name
                    .to_ascii_lowercase()
                    .contains(&clean.to_ascii_lowercase())
        })
        .collect();
    if matched.is_empty() {
        return error_item(ContextMentionKind::Mcp, clean, "mcp_server_not_found");
    }
    let mut lines = Vec::new();
    for srv in matched {
        let enabled = if srv.enabled { "enabled" } else { "disabled" };
        lines.push(format!("- {} (id: {}, {})", srv.name, srv.id, enabled));
    }
    let body = lines.join("\n");
    ResolvedContextItem {
        kind: ContextMentionKind::Mcp,
        target: clean.to_owned(),
        label: if clean.is_empty() {
            "@mcp".to_owned()
        } else {
            format!("@mcp:{clean}")
        },
        content: wrap_untrusted("mcp", &body),
        truncated: false,
        ok: true,
        error_detail: None,
    }
}

fn error_item(kind: ContextMentionKind, target: &str, detail: &str) -> ResolvedContextItem {
    ResolvedContextItem {
        kind,
        target: target.to_owned(),
        label: format!("@{kind:?}:{target}"),
        content: String::new(),
        truncated: false,
        ok: false,
        error_detail: Some(detail.to_owned()),
    }
}

fn clip_utf8(input: &str, max_bytes: usize) -> (&str, bool) {
    if input.len() <= max_bytes {
        return (input, false);
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    (input.get(..end).unwrap_or(""), true)
}

#[cfg(test)]
#[path = "resolvers_tests.rs"]
mod tests;
