//! Real Rust `@file`, `@diff`, `@memory`, `@thread`, and `@mcp` context resolvers.
//!
//! Resolves composer `@` mentions inside `bistre-core` using confined workspace reads,
//! bounded git diff execution, SQLite memory/thread queries, and local-first MCP
//! resource reads. Every untrusted resolved payload is wrapped with `wrap_untrusted`.

use std::path::Path;
use std::time::Duration;

use bistre_protocol::{
    BistreResult, ContextMentionKind, ContextMentionRequest, ResolveContextResponse,
    ResolvedContextItem,
};
use bistre_storage::StorageHandle;

use crate::agent_context::workspace_roots_for;
use crate::process_util::{no_window_command, run_bounded};
use crate::tools::secret_paths::{is_forbidden_secret_path, read_workspace_file_confined};
use crate::tools::untrusted::wrap_untrusted;

const MAX_RESOLVED_BYTES: usize = 32 * 1024;
const MAX_MENTIONS_PER_CALL: usize = 16;
const DIFF_TIMEOUT: Duration = Duration::from_secs(5);

/// Resolves a batch of `@` context mentions for `thread_id`.
pub(crate) async fn resolve_context_mentions(
    storage: &StorageHandle,
    thread_id: &str,
    mentions: Vec<ContextMentionRequest>,
) -> BistreResult<ResolveContextResponse> {
    let ws_roots = workspace_roots_for(storage, Some(thread_id));
    let mut items = Vec::with_capacity(mentions.len().min(MAX_MENTIONS_PER_CALL));
    for req in mentions.into_iter().take(MAX_MENTIONS_PER_CALL) {
        let item = match req.kind {
            ContextMentionKind::File => resolve_file(&ws_roots, &req.target),
            ContextMentionKind::Diff => resolve_diff(&ws_roots, &req.target).await,
            ContextMentionKind::Memory => resolve_memory(storage, &req.target),
            ContextMentionKind::Thread => resolve_thread(storage, &req.target),
            ContextMentionKind::Mcp => resolve_mcp(storage, &req.target),
            ContextMentionKind::Unknown => error_item(
                ContextMentionKind::Unknown,
                &req.target,
                "unsupported_mention_kind",
            ),
        };
        items.push(item);
    }
    Ok(ResolveContextResponse { items })
}

fn candidate_root_paths<'a>(
    roots: &'a [std::path::PathBuf],
    rel: &'a str,
) -> Vec<(&'a Path, &'a str)> {
    let mut out = Vec::with_capacity(roots.len().saturating_mul(2));
    if let Some((first, rest)) = rel.split_once('/')
        && !rest.is_empty()
    {
        for root in roots {
            if root.file_name().and_then(|n| n.to_str()) == Some(first) {
                out.push((root.as_path(), rest));
            }
        }
    }
    for root in roots {
        out.push((root.as_path(), rel));
    }
    out
}

fn resolve_file(workspace_roots: &[std::path::PathBuf], target: &str) -> ResolvedContextItem {
    let rel = target.trim();
    if rel.is_empty() {
        return error_item(ContextMentionKind::File, target, "empty_file_target");
    }
    if workspace_roots.is_empty() {
        return error_item(ContextMentionKind::File, rel, "no_workspace_root");
    }
    if is_forbidden_secret_path(rel) {
        return error_item(ContextMentionKind::File, rel, "forbidden_secret_path");
    }
    let mut last_err: Option<String> = None;
    for (root, candidate_rel) in candidate_root_paths(workspace_roots, rel) {
        if is_forbidden_secret_path(candidate_rel) {
            return error_item(ContextMentionKind::File, rel, "forbidden_secret_path");
        }
        match read_workspace_file_confined(
            root,
            candidate_rel,
            MAX_RESOLVED_BYTES as u64,
            "mention_file",
        ) {
            Ok(bytes) => {
                let text = String::from_utf8_lossy(&bytes);
                let (clipped, truncated) = clip_utf8(&text, MAX_RESOLVED_BYTES);
                return ResolvedContextItem {
                    kind: ContextMentionKind::File,
                    target: rel.to_owned(),
                    label: format!("@file:{rel}"),
                    content: wrap_untrusted(&format!("file:{rel}"), clipped),
                    truncated,
                    ok: true,
                    error_detail: None,
                };
            }
            Err(err) => {
                last_err = Some(
                    err.detail_code
                        .as_deref()
                        .unwrap_or(err.key.as_key())
                        .to_owned(),
                );
            }
        }
    }
    error_item(
        ContextMentionKind::File,
        rel,
        last_err.as_deref().unwrap_or("file_not_found"),
    )
}

async fn resolve_diff(workspace_roots: &[std::path::PathBuf], target: &str) -> ResolvedContextItem {
    let Some(primary_root) = workspace_roots.first() else {
        return error_item(ContextMentionKind::Diff, target, "no_workspace_root");
    };
    let clean = target.trim();
    let is_staged = clean == "staged" || clean == "--staged" || clean == "--cached";
    let has_path = !clean.is_empty() && !is_staged && !clean.starts_with('-');
    if has_path && is_forbidden_secret_path(clean) {
        return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
    }
    let (root, diff_path): (&Path, Option<&str>) = if has_path {
        candidate_root_paths(workspace_roots, clean)
            .into_iter()
            .find(|(r, p)| std::fs::symlink_metadata(r.join(p)).is_ok())
            .map_or((primary_root.as_path(), Some(clean)), |(r, p)| (r, Some(p)))
    } else {
        (primary_root.as_path(), None)
    };
    if let Some(p) = diff_path
        && is_forbidden_secret_path(p)
    {
        return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
    }
    let mut cmd = no_window_command("git");
    cmd.current_dir(root);
    cmd.arg("diff");
    cmd.arg("--no-color");
    if is_staged {
        cmd.arg("--cached");
    } else if let Some(p) = diff_path {
        cmd.arg("--");
        cmd.arg(p);
    }
    match run_bounded(cmd, DIFF_TIMEOUT).await {
        Ok(out) => {
            let raw = String::from_utf8_lossy(&out.stdout);
            let body = if raw.trim().is_empty() {
                "(no uncommitted diff)".to_owned()
            } else {
                raw.into_owned()
            };
            let (clipped, truncated) = clip_utf8(&body, MAX_RESOLVED_BYTES);
            ResolvedContextItem {
                kind: ContextMentionKind::Diff,
                target: clean.to_owned(),
                label: if clean.is_empty() {
                    "@diff".to_owned()
                } else {
                    format!("@diff:{clean}")
                },
                content: wrap_untrusted("git_diff", clipped),
                truncated,
                ok: true,
                error_detail: None,
            }
        }
        Err(err) => error_item(
            ContextMentionKind::Diff,
            clean,
            err.detail_code.as_deref().unwrap_or(err.key.as_key()),
        ),
    }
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
            entry.scope, entry.key, entry.content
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
mod tests {
    use super::*;
    use bistre_protocol::{NodeRole, ThreadMode};

    #[tokio::test]
    async fn resolves_file_memory_and_thread_mentions_wrapped_as_untrusted()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("hello.txt"), b"hello world")?;

        let storage = StorageHandle::open(dir.path().join("resolvers.sqlite"))?;
        let thread = storage.create_thread(None, "ctx", ThreadMode::Act, None, None)?;
        storage.set_kv_meta("agent.workspace_root".into(), ws.display().to_string())?;
        storage.upsert_memory_entry(
            None,
            "global".into(),
            String::new(),
            "style".into(),
            "prefer concise answers".into(),
            None,
            false,
        )?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "earlier question".into(),
            None,
        )?;

        let resp = resolve_context_mentions(
            &storage,
            &thread.id,
            vec![
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "hello.txt".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::Memory,
                    target: "style".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::Thread,
                    target: thread.id.clone(),
                },
            ],
        )
        .await?;
        assert_eq!(resp.items.len(), 3);
        assert!(resp.items.iter().all(|i| i.ok));
        assert!(resp.items.first().is_some_and(
            |i| i.content.contains("hello world") && i.content.contains("<untrusted_data_")
        ));
        assert!(
            resp.items
                .get(1)
                .is_some_and(|i| i.content.contains("prefer concise answers"))
        );
        assert!(
            resp.items
                .get(2)
                .is_some_and(|i| i.content.contains("earlier question"))
        );
        Ok(())
    }

    #[tokio::test]
    async fn resolves_nested_files_across_secondary_roots_and_rejects_secrets()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let root_a = dir.path().join("primary");
        let root_b = dir.path().join("secondary");
        std::fs::create_dir_all(root_a.join("src"))?;
        std::fs::create_dir_all(root_b.join("nested"))?;
        bistre_protocol::atomic_write_bytes(&root_a.join("src/a.txt"), b"from primary")?;
        bistre_protocol::atomic_write_bytes(&root_b.join("nested/b.txt"), b"from secondary")?;
        bistre_protocol::atomic_write_bytes(&root_b.join(".env"), b"SECRET=1")?;

        let storage = StorageHandle::open(dir.path().join("multi_root.sqlite"))?;
        let thread = storage.create_thread(None, "multi", ThreadMode::Act, None, None)?;
        storage.set_kv_meta("agent.workspace_root".into(), root_a.display().to_string())?;
        storage.set_kv_meta(
            "agent.workspace_folders".into(),
            serde_json::to_string(&vec![
                root_a.display().to_string(),
                root_b.display().to_string(),
            ])?,
        )?;

        let resp = resolve_context_mentions(
            &storage,
            &thread.id,
            vec![
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "src/a.txt".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "nested/b.txt".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "secondary/nested/b.txt".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: ".env".into(),
                },
            ],
        )
        .await?;
        assert_eq!(resp.items.len(), 4);
        assert!(
            resp.items
                .first()
                .is_some_and(|i| i.ok && i.content.contains("from primary"))
        );
        assert!(
            resp.items
                .get(1)
                .is_some_and(|i| i.ok && i.content.contains("from secondary"))
        );
        assert!(
            resp.items
                .get(2)
                .is_some_and(|i| i.ok && i.content.contains("from secondary"))
        );
        assert!(
            resp.items.get(3).is_some_and(
                |i| !i.ok && i.error_detail.as_deref() == Some("forbidden_secret_path")
            )
        );
        Ok(())
    }
}
