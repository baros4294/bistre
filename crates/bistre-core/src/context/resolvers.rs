//! Real Rust `@file`, `@diff`, `@memory`, `@thread`, and `@mcp` context resolvers.
//!
//! Resolves composer `@` mentions inside `bistre-core` using confined workspace reads,
//! bounded git diff execution, SQLite memory/thread queries, and local-first MCP
//! resource reads. Every untrusted resolved payload is wrapped with `wrap_untrusted`.

use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::time::Duration;

use bistre_protocol::{
    BistreResult, ContextMentionKind, ContextMentionRequest, ResolveContextResponse,
    ResolvedContextItem,
};
use bistre_storage::StorageHandle;

use crate::agent_context::{resolve_workspace_path, workspace_roots_for};
#[cfg(feature = "desktop-host")]
use crate::process_util::{no_window_command, run_bounded};
use crate::tools::secret_paths::{is_forbidden_secret_path, read_workspace_file_confined};
use crate::tools::untrusted::wrap_untrusted;

pub(crate) const MAX_RESOLVED_BYTES: usize = 32 * 1024;
pub(crate) const MAX_MENTIONS_PER_CALL: usize = 16;
#[cfg(feature = "desktop-host")]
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

async fn resolve_diff(roots: &[PathBuf], target: &str) -> ResolvedContextItem {
    if roots.is_empty() {
        return error_item(ContextMentionKind::Diff, target, "no_workspace_root");
    }
    let clean = target.trim();
    let is_staged = matches!(clean, "staged" | "--staged" | "--cached");
    if clean.is_empty() || is_staged {
        return resolve_workspace_diffs(roots, clean, is_staged).await;
    }
    if !clean.starts_with('-') && is_forbidden_secret_path(clean) {
        return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
    }
    if let Some((root, sub)) = match_diff_root_target(roots, clean) {
        if let Some(rel) = sub
            && is_forbidden_secret_path(rel)
        {
            return error_item(ContextMentionKind::Diff, clean, "forbidden_secret_path");
        }
        return run_single_root_diff(root, clean, false, sub).await;
    }
    let mut first_ok: Option<ResolvedContextItem> = None;
    let mut first_err: Option<ResolvedContextItem> = None;
    for root in roots {
        let item = run_single_root_diff(root, clean, false, Some(clean)).await;
        if item.ok {
            if !item.content.contains("(no uncommitted diff)") {
                return item;
            }
            if first_ok.is_none() {
                first_ok = Some(item);
            }
        } else if first_err.is_none() {
            first_err = Some(item);
        }
    }
    first_ok
        .or(first_err)
        .unwrap_or_else(|| error_item(ContextMentionKind::Diff, clean, "no_workspace_root"))
}

fn match_diff_root_target<'a>(
    roots: &'a [PathBuf],
    clean: &'a str,
) -> Option<(&'a Path, Option<&'a str>)> {
    if roots.len() <= 1 {
        return None;
    }
    let trimmed = clean.trim_start_matches("./");
    for root in roots {
        let Some(name) = root.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if trimmed == name {
            return Some((root.as_path(), None));
        }
        if let Some((head, tail)) = trimmed.split_once(['/', '\\'])
            && head == name
            && !tail.is_empty()
        {
            return Some((root.as_path(), Some(tail)));
        }
    }
    None
}

async fn resolve_workspace_diffs(
    roots: &[PathBuf],
    clean: &str,
    staged: bool,
) -> ResolvedContextItem {
    let mut sections = Vec::new();
    let mut any_ok = false;
    let mut first_err: Option<String> = None;
    for root in roots {
        match run_git_diff_stdout(root, staged, None).await {
            Ok(stdout) => {
                any_ok = true;
                if !stdout.trim().is_empty() {
                    if roots.len() > 1 {
                        let name = root
                            .file_name()
                            .and_then(|n| n.to_str())
                            .unwrap_or("workspace");
                        sections.push(format!("# {name}\n{stdout}"));
                    } else {
                        sections.push(stdout);
                    }
                }
            }
            Err(detail) => {
                if first_err.is_none() {
                    first_err = Some(detail);
                }
            }
        }
    }
    if !any_ok {
        return error_item(
            ContextMentionKind::Diff,
            clean,
            first_err.as_deref().unwrap_or("git_diff_failed"),
        );
    }
    let body = if sections.is_empty() {
        "(no uncommitted diff)".to_owned()
    } else {
        sections.join("\n\n")
    };
    build_diff_item(clean, &body)
}

async fn run_single_root_diff(
    root: &Path,
    clean: &str,
    staged: bool,
    path_arg: Option<&str>,
) -> ResolvedContextItem {
    match run_git_diff_stdout(root, staged, path_arg).await {
        Ok(raw) => {
            let body = if raw.trim().is_empty() {
                "(no uncommitted diff)".to_owned()
            } else {
                raw
            };
            build_diff_item(clean, &body)
        }
        Err(detail) => error_item(ContextMentionKind::Diff, clean, &detail),
    }
}

#[cfg(not(feature = "desktop-host"))]
async fn run_git_diff_stdout(
    _root: &Path,
    _staged: bool,
    _path_arg: Option<&str>,
) -> Result<String, String> {
    std::future::ready(Err("desktop_host_required".to_owned())).await
}

#[cfg(feature = "desktop-host")]
async fn run_git_diff_stdout(
    root: &Path,
    staged: bool,
    path_arg: Option<&str>,
) -> Result<String, String> {
    let mut cmd = no_window_command("git");
    cmd.current_dir(root);
    cmd.arg("diff");
    cmd.arg("--no-color");
    if staged {
        cmd.arg("--cached");
    } else if let Some(path) = path_arg
        && !path.is_empty()
        && !path.starts_with('-')
    {
        cmd.arg("--");
        cmd.arg(path);
    }
    let out = run_bounded(cmd, DIFF_TIMEOUT).await.map_err(|err| {
        err.detail_code
            .unwrap_or_else(|| err.key.as_key().to_owned())
    })?;
    if !out.status.success() {
        return Err("git_diff_failed".to_owned());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn build_diff_item(clean: &str, body: &str) -> ResolvedContextItem {
    let (clipped, truncated) = clip_utf8(body, MAX_RESOLVED_BYTES);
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
    async fn resolves_files_and_diffs_across_secondary_roots_and_blocks_secrets()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let root_a = dir.path().join("alpha");
        let root_b = dir.path().join("beta");
        std::fs::create_dir_all(root_a.join("src"))?;
        std::fs::create_dir_all(root_b.join("nested/sub"))?;
        bistre_protocol::atomic_write_bytes(&root_a.join("src/a.rs"), b"fn alpha() {}")?;
        bistre_protocol::atomic_write_bytes(
            &root_b.join("nested/sub/b.rs"),
            b"fn beta_nested() {}",
        )?;
        bistre_protocol::atomic_write_bytes(&root_b.join(".env"), b"SECRET=123")?;

        // Initialize a git repo in secondary root `beta` with an uncommitted change.
        for args in [
            vec!["init", "-q"],
            vec!["config", "user.email", "test@example.com"],
            vec!["config", "user.name", "Test"],
            vec!["add", "nested/sub/b.rs"],
            vec!["commit", "-q", "-m", "init"],
        ] {
            let mut cmd = no_window_command("git");
            cmd.current_dir(&root_b).args(args);
            let out = run_bounded(cmd, Duration::from_secs(10)).await?;
            assert!(out.status.success());
        }
        bistre_protocol::atomic_write_bytes(
            &root_b.join("nested/sub/b.rs"),
            b"fn beta_nested() { println!(\"changed\"); }",
        )?;

        let storage = StorageHandle::open(dir.path().join("multi.sqlite"))?;
        let thread = storage.create_thread(None, "multi", ThreadMode::Act, None, None)?;
        storage.set_kv_meta("agent.workspace_root".into(), root_a.display().to_string())?;
        let folders =
            serde_json::json!([root_a.display().to_string(), root_b.display().to_string()]);
        storage.set_kv_meta("agent.workspace_folders".into(), folders.to_string())?;

        let resp = resolve_context_mentions(
            &storage,
            &thread.id,
            vec![
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "beta/nested/sub/b.rs".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "nested/sub/b.rs".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::File,
                    target: "beta/.env".into(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::Diff,
                    target: String::new(),
                },
                ContextMentionRequest {
                    kind: ContextMentionKind::Diff,
                    target: "beta/nested/sub/b.rs".into(),
                },
            ],
        )
        .await?;

        assert_eq!(resp.items.len(), 5);
        assert_eq!(resp.items.first().map(|i| i.ok), Some(true));
        assert!(
            resp.items
                .first()
                .is_some_and(|i| i.content.contains("beta_nested"))
        );
        assert_eq!(resp.items.get(1).map(|i| i.ok), Some(true));
        assert!(
            resp.items
                .get(1)
                .is_some_and(|i| i.content.contains("beta_nested"))
        );
        assert_eq!(resp.items.get(2).map(|i| i.ok), Some(false));
        assert_eq!(
            resp.items.get(2).and_then(|i| i.error_detail.as_deref()),
            Some("forbidden_secret_path")
        );
        assert_eq!(resp.items.get(3).map(|i| i.ok), Some(true));
        assert!(
            resp.items
                .get(3)
                .is_some_and(|i| i.content.contains("changed"))
        );
        assert_eq!(resp.items.get(4).map(|i| i.ok), Some(true));
        assert!(
            resp.items
                .get(4)
                .is_some_and(|i| i.content.contains("changed"))
        );
        Ok(())
    }

    #[tokio::test]
    async fn diff_mention_in_non_git_directory_fails_with_git_diff_failed()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let non_git = dir.path().join("plain_dir");
        std::fs::create_dir_all(&non_git)?;
        let storage = StorageHandle::open(dir.path().join("nongit.sqlite"))?;
        let thread = storage.create_thread(None, "nongit", ThreadMode::Act, None, None)?;
        storage.set_kv_meta("agent.workspace_root".into(), non_git.display().to_string())?;

        let resp = resolve_context_mentions(
            &storage,
            &thread.id,
            vec![ContextMentionRequest {
                kind: ContextMentionKind::Diff,
                target: String::new(),
            }],
        )
        .await?;
        assert_eq!(resp.items.len(), 1);
        assert_eq!(resp.items.first().map(|i| i.ok), Some(false));
        assert_eq!(
            resp.items.first().and_then(|i| i.error_detail.as_deref()),
            Some("git_diff_failed")
        );
        Ok(())
    }
}
