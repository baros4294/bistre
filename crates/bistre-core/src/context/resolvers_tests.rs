use super::*;
use crate::mcp::McpServerConfig;
use crate::process_util::{no_window_command, run_bounded};
use bistre_protocol::{NodeRole, ThreadMode};
use std::future::Future;
use std::pin::Pin;
use std::sync::mpsc;
use std::task::{Context, Poll, Waker};
use std::time::Duration;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn assert_offloaded_to_blocking_pool<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let (started_tx, started_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let blocker = crate::task_spawn::spawn_blocking_erased(move || {
            assert!(started_tx.send(()).is_ok());
            assert!(release_rx.recv_timeout(Duration::from_secs(5)).is_ok());
        });
        started_rx.recv_timeout(Duration::from_secs(5))?;

        let mut fut = Box::pin(make_fut());
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
        release_tx.send(())?;
        blocker.await?;

        assert!(
            matches!(first_poll, Poll::Pending),
            "resolve_context_mentions completed inline on async worker instead of blocking pool"
        );
        Ok(fut.await)
    })
}

async fn init_git_repo_with_file(root: &Path, rel: &str, initial: &[u8]) -> TestResult {
    if let Some(parent) = root.join(rel).parent() {
        std::fs::create_dir_all(parent)?;
    }
    bistre_protocol::atomic_write_bytes(&root.join(rel), initial)?;
    for args in [
        vec!["init", "-q"],
        vec!["config", "user.email", "test@example.com"],
        vec!["config", "user.name", "Test"],
        vec!["add", rel],
        vec!["commit", "-q", "-m", "init"],
    ] {
        let mut cmd = no_window_command("git");
        cmd.current_dir(root).args(args);
        let out = run_bounded(cmd, Duration::from_secs(10)).await?;
        assert!(out.status.success());
    }
    Ok(())
}

#[tokio::test]
async fn resolves_file_memory_and_thread_mentions_wrapped_as_untrusted() -> TestResult {
    let dir = tempfile::tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("hello.txt"), b"hello world")?;

    let storage = StorageHandle::open(dir.path().join("resolvers.sqlite"))?;
    let thread = storage.create_thread(None, "ctx", ThreadMode::Act, None, None)?;
    storage.set_kv_meta("agent.workspace_root".into(), ws.display().to_string())?;
    storage.upsert_memory_entry(
        None,
        bistre_protocol::MemoryScopeKind::Global,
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
async fn resolves_files_and_diffs_across_secondary_roots_and_blocks_secrets() -> TestResult {
    let dir = tempfile::tempdir()?;
    let root_a = dir.path().join("alpha");
    let root_b = dir.path().join("beta");
    std::fs::create_dir_all(root_a.join("src"))?;
    bistre_protocol::atomic_write_bytes(&root_a.join("src/a.rs"), b"fn alpha() {}")?;
    init_git_repo_with_file(&root_b, "nested/sub/b.rs", b"fn beta_nested() {}").await?;
    bistre_protocol::atomic_write_bytes(&root_b.join(".env"), b"SECRET=123")?;
    bistre_protocol::atomic_write_bytes(
        &root_b.join("nested/sub/b.rs"),
        b"fn beta_nested() { println!(\"changed\"); }",
    )?;

    let storage = StorageHandle::open(dir.path().join("multi.sqlite"))?;
    let thread = storage.create_thread(None, "multi", ThreadMode::Act, None, None)?;
    storage.set_kv_meta("agent.workspace_root".into(), root_a.display().to_string())?;
    let folders = serde_json::json!([root_a.display().to_string(), root_b.display().to_string()]);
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
async fn diff_mention_in_non_git_directory_fails_with_git_diff_failed() -> TestResult {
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

#[test]
fn batched_off_worker_preserves_mixed_kind_order_across_all_kinds() -> TestResult {
    let dir = tempfile::tempdir()?;
    let ws = dir.path().join("repo");
    let init_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    init_rt.block_on(init_git_repo_with_file(&ws, "note.txt", b"initial\n"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("note.txt"), b"updated\n")?;

    let storage = StorageHandle::open(dir.path().join("mixed.sqlite"))?;
    let thread = storage.create_thread(None, "mixed", ThreadMode::Act, None, None)?;
    storage.set_kv_meta("agent.workspace_root".into(), ws.display().to_string())?;
    storage.upsert_memory_entry(
        None,
        bistre_protocol::MemoryScopeKind::Global,
        String::new(),
        "pref".into(),
        "keep diffs small".into(),
        None,
        false,
    )?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "thread body".into(),
        None,
    )?;
    let mcp = McpServerConfig {
        id: "docs-srv".into(),
        name: "Docs Server".into(),
        transport: "stdio".into(),
        command: String::new(),
        args: Vec::new(),
        url: String::new(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    storage.set_kv_meta(
        "agent.mcp_servers".into(),
        serde_json::to_string(&vec![mcp])?,
    )?;

    let mentions = vec![
        ContextMentionRequest {
            kind: ContextMentionKind::Diff,
            target: "note.txt".into(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::File,
            target: "note.txt".into(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::Memory,
            target: "pref".into(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::Unknown,
            target: "mystery".into(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::Thread,
            target: thread.id.clone(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::Mcp,
            target: "docs-srv".into(),
        },
        ContextMentionRequest {
            kind: ContextMentionKind::Diff,
            target: String::new(),
        },
    ];

    let resp = assert_offloaded_to_blocking_pool(|| {
        resolve_context_mentions(&storage, &thread.id, mentions)
    })??;

    let kinds: Vec<ContextMentionKind> = resp.items.iter().map(|i| i.kind).collect();
    assert_eq!(
        kinds,
        vec![
            ContextMentionKind::Diff,
            ContextMentionKind::File,
            ContextMentionKind::Memory,
            ContextMentionKind::Unknown,
            ContextMentionKind::Thread,
            ContextMentionKind::Mcp,
            ContextMentionKind::Diff,
        ]
    );
    let statuses: Vec<bool> = resp.items.iter().map(|i| i.ok).collect();
    assert_eq!(statuses, vec![true, true, true, false, true, true, true]);
    assert!(
        resp.items
            .first()
            .is_some_and(|i| i.content.contains("+updated"))
    );
    assert!(
        resp.items
            .get(1)
            .is_some_and(|i| i.content.contains("updated"))
    );
    assert!(
        resp.items
            .get(2)
            .is_some_and(|i| i.content.contains("keep diffs small"))
    );
    assert_eq!(
        resp.items.get(3).and_then(|i| i.error_detail.as_deref()),
        Some("unsupported_mention_kind")
    );
    assert!(
        resp.items
            .get(4)
            .is_some_and(|i| i.content.contains("thread body"))
    );
    assert!(
        resp.items
            .get(5)
            .is_some_and(|i| i.content.contains("Docs Server"))
    );
    assert!(
        resp.items
            .get(6)
            .is_some_and(|i| i.content.contains("+updated"))
    );
    Ok(())
}

#[tokio::test]
async fn resolve_context_mentions_caps_at_max_mentions_per_call() -> TestResult {
    let dir = tempfile::tempdir()?;
    let ws = dir.path().join("cap_ws");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("item.txt"), b"ok")?;

    let storage = StorageHandle::open(dir.path().join("cap.sqlite"))?;
    let thread = storage.create_thread(None, "cap", ThreadMode::Act, None, None)?;
    storage.set_kv_meta("agent.workspace_root".into(), ws.display().to_string())?;

    let mentions: Vec<ContextMentionRequest> = (0..(MAX_MENTIONS_PER_CALL + 4))
        .map(|idx| ContextMentionRequest {
            kind: if idx % 3 == 0 {
                ContextMentionKind::Unknown
            } else {
                ContextMentionKind::File
            },
            target: if idx % 3 == 0 {
                format!("u-{idx}")
            } else {
                "item.txt".into()
            },
        })
        .collect();

    let resp = resolve_context_mentions(&storage, &thread.id, mentions).await?;
    assert_eq!(resp.items.len(), MAX_MENTIONS_PER_CALL);
    assert_eq!(
        resp.items.first().map(|i| (i.kind, i.target.as_str())),
        Some((ContextMentionKind::Unknown, "u-0"))
    );
    assert_eq!(
        resp.items.last().map(|i| (i.kind, i.target.as_str())),
        Some((ContextMentionKind::Unknown, "u-15"))
    );
    Ok(())
}
