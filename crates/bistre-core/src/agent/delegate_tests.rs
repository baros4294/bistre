use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    AgentRunRecord, EngineEvent, MoneyMicros, ProviderDialect, ProviderProfile, RunStatus,
    SubagentControlAction, SubagentControlRequest, SubagentInspectMode, ThreadMode,
    ToolApprovalDecision, TrustPreset, UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::broadcast;

use super::*;
use crate::agent::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::agent::subagent::control::{ControlActor, SubagentRuntimeRegistry, control_subagent};
use crate::agent::subagent::runtime::SubagentResumeEnv;
use crate::agent::subagent::worktree::{
    WorktreeApplyOutcome, apply_worktree_diff, cleanup_subagent_worktree,
    gc_expired_subagent_worktrees, prepare_overlay_worktree,
};
use crate::tests::test_support::{MockServer, Scripted, provider as test_provider_profile};

type TestRes = Result<(), Box<dyn std::error::Error>>;
type TestEngineEnv = (
    Arc<crate::InProcessEngine>,
    StreamServices,
    broadcast::Sender<EngineEvent>,
);

async fn git_ok(dir: &Path, args: &[&str]) -> Result<String, Box<dyn std::error::Error>> {
    let git_exe =
        crate::process_util::resolve_trusted_system_exe("git").ok_or("git executable not found")?;
    let mut cmd = crate::process_util::no_window_command(git_exe);
    cmd.current_dir(dir).args(args);
    let out = crate::process_util::run_bounded(cmd, Duration::from_secs(15)).await?;
    assert!(
        out.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn write_test_file(path: &Path, content: &str) -> Result<(), Box<dyn std::error::Error>> {
    bistre_protocol::atomic_write_bytes_private(path, content.as_bytes())?;
    Ok(())
}

async fn init_test_repo(dir: &Path) -> Result<String, Box<dyn std::error::Error>> {
    git_ok(dir, &["init", "-q"]).await?;
    git_ok(dir, &["config", "user.email", "test@bistre.local"]).await?;
    git_ok(dir, &["config", "user.name", "Bistre Test"]).await?;
    write_test_file(&dir.join("hello.txt"), "base line\n")?;
    git_ok(dir, &["add", "."]).await?;
    git_ok(dir, &["commit", "-q", "-m", "initial"]).await?;
    git_ok(dir, &["rev-parse", "HEAD"]).await
}

fn sse_text(content: &str) -> String {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": content },
            "finish_reason": null
        }]
    });
    let done = json!({
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "stop"
        }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn sse_tool_call(call_id: &str, name: &str, args: &Value) -> String {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": {
                "role": "assistant",
                "tool_calls": [{
                    "index": 0,
                    "id": call_id,
                    "type": "function",
                    "function": { "name": name, "arguments": args.to_string() }
                }]
            },
            "finish_reason": null
        }]
    });
    let done = json!({
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "tool_calls"
        }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn test_provider(base_url: &str) -> ProviderProfile {
    test_provider_profile(ProviderDialect::CustomOpenAi, base_url)
}

fn test_catalog(ws: &Path, read_only: bool, trust_preset: TrustPreset) -> ActiveToolCatalog {
    let schemas: Vec<Value> = ["read", "grep", "glob", "fs_list", "edit", "write", "shell"]
        .into_iter()
        .map(|n| json!({ "name": n, "description": n, "parameters": { "type": "object" } }))
        .collect();
    ActiveToolCatalog {
        canonical_schemas: schemas,
        permissions: HashMap::from([("shell".to_owned(), ToolPermission::Ask)]),
        trust_preset,
        policy_unreadable: false,
        read_only,
        workspace_root: Some(ws.to_path_buf()),
        workspace_roots: vec![ws.to_path_buf()],
        mcp_dispatch: HashMap::new(),
        deferred_mcp_schemas: HashMap::new(),
        web_search_endpoint: None,
    }
}

fn test_engine_and_services(data_dir: &Path) -> Result<TestEngineEnv, Box<dyn std::error::Error>> {
    let engine =
        crate::InProcessEngine::open_for_test(data_dir, crate::http_clients::provider_client()?)?;
    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let events_tx = engine.events_tx.clone();
    Ok((engine, services, events_tx))
}

#[test]
fn tasks_are_bounded() -> BistreResult<()> {
    assert!(parse_tasks(&json!({ "tasks": [] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["a", "b", "c", "d"] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["  "] })).is_err());
    let tasks = parse_tasks(&json!({ "tasks": [" find the parser ", "list docs"] }))?;
    assert_eq!(tasks, ["find the parser", "list docs"]);
    Ok(())
}

#[test]
fn schema_exposes_profile_and_catalog_attenuation_preserves_policy() -> TestRes {
    let s = schema();
    let props = s
        .pointer("/parameters/properties")
        .and_then(Value::as_object)
        .ok_or("missing properties")?;
    assert!(props.contains_key("profile"));

    let dir = tempdir()?;
    let parent = test_catalog(dir.path(), false, TrustPreset::GuidedCraft);
    let explore = load_subagent_profile("explore", Some(dir.path()))?;
    let parent_names = vec![
        "read".to_owned(),
        "grep".to_owned(),
        "edit".to_owned(),
        "shell".to_owned(),
    ];
    let caps = attenuate_capabilities(
        false,
        ThreadMode::Act,
        parent.trust_preset,
        &parent_names,
        0,
        &explore,
    )?;
    let child = build_child_catalog(&parent, &caps);
    assert!(child.read_only);
    assert_eq!(child.trust_preset, TrustPreset::GuidedCraft);
    assert_eq!(child.permissions.get("shell"), Some(&ToolPermission::Ask));
    let names: Vec<&str> = child
        .canonical_schemas
        .iter()
        .filter_map(|v| v.get("name").and_then(Value::as_str))
        .collect();
    assert!(names.contains(&"read"));
    assert!(!names.contains(&"edit"));
    assert!(!names.contains(&"shell"));
    Ok(())
}

#[test]
fn start_and_finish_helper_run_record_persist_metadata_and_preserve_statuses() -> TestRes {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("meta.sqlite"))?;
    let (events_tx, _) = broadcast::channel(16);
    let thread = storage.create_thread(None, "Meta", ThreadMode::Act, None, None)?;
    let parent = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 20,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    let sub_id = start_helper_run_record(
        &storage,
        &events_tx,
        &thread.id,
        &parent.id,
        "fix parser",
        12,
        2,
        Some("worker"),
        Some("/tmp/wt-1".to_owned()),
        Some("deadbeef".to_owned()),
    )
    .ok_or("expected sub_run_id")?;

    let rec = storage
        .get_agent_run(&sub_id)?
        .ok_or("missing started run")?;
    assert_eq!(rec.spawn_depth, 2);
    assert_eq!(rec.max_steps, 12);
    assert_eq!(rec.profile_name.as_deref(), Some("worker"));
    assert_eq!(rec.worktree_path.as_deref(), Some("/tmp/wt-1"));
    assert_eq!(rec.base_commit_sha.as_deref(), Some("deadbeef"));

    finish_helper_run_record(
        &storage,
        &events_tx,
        Some(&sub_id),
        &Err(BistreError::with_detail(
            DiagnosticKey::ProviderStreamInterrupted,
            "cancelled",
        )),
        false,
        true,
        false,
        MoneyMicros::from_micros(42),
    );
    let stopped = storage.get_agent_run(&sub_id)?.ok_or("missing run")?;
    assert_eq!(stopped.status, RunStatus::Stopped);

    finish_helper_run_record(
        &storage,
        &events_tx,
        Some(&sub_id),
        &Ok("done".to_owned()),
        false,
        false,
        true,
        MoneyMicros::from_micros(99),
    );
    let conflict = storage.get_agent_run(&sub_id)?.ok_or("missing run")?;
    assert_eq!(conflict.status, RunStatus::ConflictPreserved);
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn runtime_registry_raii_guard_cleans_up_on_drop_and_wakes_notify() -> TestRes {
    let reg = SubagentRuntimeRegistry::default();
    {
        let (stop, notify, _guard) = reg.register_guarded("sub-1");
        assert!(reg.is_active("sub-1"));
        let waiter = tokio::spawn(async move {
            notify.notified().await;
            stop.load(Ordering::SeqCst)
        });
        tokio::task::yield_now().await;
        assert!(reg.signal_stop("sub-1"));
        assert!(waiter.await?);
    }
    assert!(!reg.is_active("sub-1"));
    Ok(())
}

#[tokio::test]
async fn worktree_patch_outside_worktree_and_retry_uses_persisted_base_commit() -> TestRes {
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let data = dir.path().join("data");
    std::fs::create_dir_all(&repo)?;
    std::fs::create_dir_all(&data)?;
    let base_sha = init_test_repo(&repo).await?;

    let wt = prepare_overlay_worktree(&repo, &data, "sub-wt-retry").await?;
    let wt_head = git_ok(Path::new(&wt.worktree_path), &["rev-parse", "HEAD"]).await?;
    assert_eq!(wt.base_commit_sha.as_deref(), Some(wt_head.as_str()));

    // Worker commits one edit and leaves another uncommitted edit.
    let wt_dir = Path::new(&wt.worktree_path);
    write_test_file(&wt_dir.join("hello.txt"), "worker line\n")?;
    git_ok(wt_dir, &["add", "hello.txt"]).await?;
    git_ok(wt_dir, &["commit", "-q", "-m", "worker change"]).await?;
    write_test_file(&wt_dir.join("extra.txt"), "uncommitted\n")?;

    // Conflicting edit on base repo.
    write_test_file(&repo.join("hello.txt"), "base conflict line\n")?;
    git_ok(&repo, &["add", "hello.txt"]).await?;
    git_ok(&repo, &["commit", "-q", "-m", "conflicting base"]).await?;

    let first = apply_worktree_diff(&wt).await?;
    match first {
        WorktreeApplyOutcome::ConflictPreserved { unified_diff, .. } => {
            assert!(unified_diff.contains("worker line"));
            assert!(unified_diff.contains("uncommitted"));
        }
        other => return Err(format!("expected conflict, got {other:?}").into()),
    }
    // Patch file must NOT be inside the worktree!
    assert!(std::fs::metadata(wt_dir.join(".bistre-worker.patch")).is_err());

    // Resolve conflict on base repo by resetting back to base_sha, then retry apply.
    git_ok(&repo, &["reset", "--hard", &base_sha]).await?;
    let second = apply_worktree_diff(&wt).await?;
    assert!(matches!(second, WorktreeApplyOutcome::Clean { .. }));
    assert_eq!(
        std::fs::read_to_string(repo.join("hello.txt"))?,
        "worker line\n"
    );
    assert_eq!(
        std::fs::read_to_string(repo.join("extra.txt"))?,
        "uncommitted\n"
    );
    assert!(std::fs::metadata(repo.join(".bistre-worker.patch")).is_err());

    cleanup_subagent_worktree(&repo, wt_dir).await?;
    Ok(())
}

#[tokio::test]
async fn gc_expired_subagent_worktrees_protects_active_past_200_runs() -> TestRes {
    let dir = tempdir()?;
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data)?;
    let storage = StorageHandle::open(data.join("gc.sqlite"))?;
    let thread = storage.create_thread(None, "GC", ThreadMode::Act, None, None)?;

    let wt_root = data.join("subagent-worktrees");
    let protected_dir = wt_root.join("wt-protected");
    let expired_dir = wt_root.join("wt-expired");
    std::fs::create_dir_all(&protected_dir)?;
    std::fs::create_dir_all(&expired_dir)?;

    let active = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: Some(protected_dir.display().to_string()),
    })?;
    storage.update_agent_run(
        active.id,
        AgentRunUpdate {
            status: Some(RunStatus::ConflictPreserved),
            ..AgentRunUpdate::default()
        },
    )?;
    for i in 0..205 {
        let done = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: Some(format!("/tmp/wt-old-{i}")),
        })?;
        storage.update_agent_run(
            done.id,
            AgentRunUpdate {
                status: Some(RunStatus::Completed),
                ..AgentRunUpdate::default()
            },
        )?;
    }

    let removed = gc_expired_subagent_worktrees(&storage, &data, Duration::ZERO).await?;
    assert_eq!(removed, 1);
    assert!(std::fs::metadata(&protected_dir).is_ok());
    assert!(std::fs::metadata(&expired_dir).is_err());
    storage.shutdown()?;
    Ok(())
}

struct WorkerHarness {
    _dir: tempfile::TempDir,
    repo: std::path::PathBuf,
    engine: Arc<crate::InProcessEngine>,
    services: StreamServices,
    events_tx: broadcast::Sender<EngineEvent>,
    thread_id: String,
    parent_id: String,
}

async fn setup_worker_harness(title: &str) -> Result<WorkerHarness, Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let data = dir.path().join("data");
    std::fs::create_dir_all(&repo)?;
    std::fs::create_dir_all(&data)?;
    let base_sha = init_test_repo(&repo).await?;
    assert_ne!(base_sha, "");

    let (engine, services, events_tx) = test_engine_and_services(&data)?;
    let thread = engine
        .storage
        .create_thread(None, title, ThreadMode::Act, None, None)?;
    let parent = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 20,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    Ok(WorkerHarness {
        _dir: dir,
        repo,
        engine,
        services,
        events_tx,
        thread_id: thread.id,
        parent_id: parent.id,
    })
}

#[tokio::test]
async fn worker_profile_foreground_runs_worktree_approval_and_env() -> TestRes {
    let harness = setup_worker_harness("WorkerFg").await?;
    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "call_sh_1",
            "shell",
            &json!({ "command": "printf '%s|%s' \"$CARGO_BUILD_JOBS\" \"$CARGO_TARGET_DIR\" > worker_out.txt" }),
        )),
        Scripted::sse(sse_text("Worker completed edit.")),
    ])
    .await?;

    let mut rx = harness.events_tx.subscribe();
    let engine_ref = Arc::clone(&harness.engine);
    let approver = tokio::spawn(async move {
        while let Ok(ev) = rx.recv().await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                ..
            } = ev
            {
                return engine_ref
                    .respond_tool_approval(
                        thread_id,
                        run_id,
                        call_id,
                        ToolApprovalDecision::ApproveOnce.into(),
                    )
                    .await
                    .is_ok();
            }
        }
        false
    });

    let provider = test_provider(server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "mock-model",
        cancel_flag: &cancel,
    };
    let catalog = test_catalog(&harness.repo, false, TrustPreset::Strict);
    let out = run_helpers(
        &harness.engine.storage,
        &harness.services,
        &harness.events_tx,
        &catalog,
        &ctx,
        &harness.thread_id,
        &harness.parent_id,
        &json!({ "profile": "worker", "tasks": ["Create worker_out.txt"] }),
    )
    .await?;
    let approval_ok = tokio::time::timeout(Duration::from_secs(2), approver).await??;
    assert!(approval_ok);
    assert!(out.ok);
    let written = std::fs::read_to_string(harness.repo.join("worker_out.txt"))?;
    let mut parts = written.split('|');
    let jobs: usize = parts.next().unwrap_or_default().parse()?;
    let target_dir = parts.next().unwrap_or_default();
    assert!(jobs >= 1);
    assert_ne!(target_dir, "");
    assert!(Path::new(target_dir).is_absolute());
    let recorded = server.finish().await;
    assert_eq!(recorded.len(), 2);
    harness.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn worker_profile_background_runs_worktree_apply_and_cleanup() -> TestRes {
    let harness = setup_worker_harness("WorkerBg").await?;
    let bg_server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "call_bg_1",
            "shell",
            &json!({ "command": "printf 'bg-ok' > bg_worker.txt" }),
        )),
        Scripted::sse(sse_text("Background worker done.")),
    ])
    .await?;
    let bg_provider = test_provider(bg_server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let bg_ctx = HelperContext {
        provider: &bg_provider,
        keys: &keys,
        model: "mock-model",
        cancel_flag: &cancel,
    };
    let mut auto_catalog = test_catalog(&harness.repo, false, TrustPreset::UnchainedSandbox);
    auto_catalog
        .permissions
        .insert("shell".to_owned(), ToolPermission::Allow);
    let bg_out = run_helpers(
        &harness.engine.storage,
        &harness.services,
        &harness.events_tx,
        &auto_catalog,
        &bg_ctx,
        &harness.thread_id,
        &harness.parent_id,
        &json!({ "profile": "worker", "background": true, "tasks": ["Create bg_worker.txt"] }),
    )
    .await?;
    assert!(bg_out.ok);
    for _ in 0..100 {
        if std::fs::metadata(harness.repo.join("bg_worker.txt")).is_ok() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(
        std::fs::read_to_string(harness.repo.join("bg_worker.txt"))?,
        "bg-ok"
    );
    let recorded = bg_server.finish().await;
    assert_eq!(recorded.len(), 2);
    harness.engine.storage.shutdown()?;
    Ok(())
}

async fn launch_hanging_subagent_and_stop(
    harness: &WorkerHarness,
    catalog: &ActiveToolCatalog,
    keys: &crate::credentials::KeyRing,
    cancel: &Arc<AtomicBool>,
) -> Result<AgentRunRecord, Box<dyn std::error::Error>> {
    let hang_server = MockServer::start(vec![Scripted::hang()]).await?;
    let provider = test_provider(hang_server.base());
    let ctx = HelperContext {
        provider: &provider,
        keys,
        model: "mock-model",
        cancel_flag: cancel,
    };
    let launch = run_helpers(
        &harness.engine.storage,
        &harness.services,
        &harness.events_tx,
        catalog,
        &ctx,
        &harness.thread_id,
        &harness.parent_id,
        &json!({ "background": true, "tasks": ["Inspect repository"] }),
    )
    .await?;
    assert!(launch.ok);

    let runs = harness
        .engine
        .storage
        .list_agent_runs(Some(&harness.thread_id), false, 50)?;
    let child = runs
        .into_iter()
        .find(|r| r.parent_run_id.as_deref() == Some(harness.parent_id.as_str()))
        .ok_or("expected child run")?;
    for _ in 0..50 {
        if harness.services.subagent_registry.is_active(&child.id) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(harness.services.subagent_registry.is_active(&child.id));

    let stop_res = control_subagent(
        &harness.engine.storage,
        &harness.events_tx,
        &harness.services.subagent_registry,
        &harness.services.bg_tasks,
        None,
        ControlActor::User,
        &SubagentControlRequest {
            sub_run_id: child.id.clone(),
            action: SubagentControlAction::Stop,
            message: None,
            interrupt: false,
            mode: SubagentInspectMode::Index,
            step_range: None,
            max_chars: None,
        },
    )?;
    assert!(stop_res.ok);
    for _ in 0..80 {
        if !harness.services.subagent_registry.is_active(&child.id) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(!harness.services.subagent_registry.is_active(&child.id));
    let stopped_run = harness
        .engine
        .storage
        .get_agent_run(&child.id)?
        .ok_or("missing stopped child")?;
    assert_eq!(stopped_run.status, RunStatus::Stopped);
    let recorded = hang_server.finish().await;
    assert_eq!(recorded.len(), 1);
    Ok(stopped_run)
}

#[tokio::test]
async fn mid_stream_stop_reconciles_and_continue_run_resumes_with_mailbox() -> TestRes {
    let harness = setup_worker_harness("Resume").await?;
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let catalog = test_catalog(&harness.repo, false, TrustPreset::UnchainedSandbox);
    let child = launch_hanging_subagent_and_stop(&harness, &catalog, &keys, &cancel).await?;

    let resume_server =
        MockServer::start(vec![Scripted::sse(sse_text("Resumed complete."))]).await?;
    let resume_env = SubagentResumeEnv {
        storage: Arc::clone(&harness.engine.storage),
        services: harness.services.clone(),
        events_tx: harness.events_tx.clone(),
        provider: test_provider(resume_server.base()),
        keys,
        model: "mock-model".to_owned(),
        catalog,
        parent_cancel_flag: cancel,
    };
    let cont_res = control_subagent(
        &harness.engine.storage,
        &harness.events_tx,
        &harness.services.subagent_registry,
        &harness.services.bg_tasks,
        Some(resume_env),
        ControlActor::User,
        &SubagentControlRequest {
            sub_run_id: child.id.clone(),
            action: SubagentControlAction::Continue,
            message: Some("Please finish with summary".to_owned()),
            interrupt: false,
            mode: SubagentInspectMode::Index,
            step_range: None,
            max_chars: None,
        },
    )?;
    assert!(cont_res.ok);

    for _ in 0..80 {
        if let Some(r) = harness.engine.storage.get_agent_run(&child.id)?
            && r.status == RunStatus::Completed
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let finished = harness
        .engine
        .storage
        .get_agent_run(&child.id)?
        .ok_or("missing finished child")?;
    assert_eq!(finished.status, RunStatus::Completed);

    let recorded = resume_server.finish().await;
    assert_eq!(recorded.len(), 1);
    let body = String::from_utf8_lossy(&recorded.first().ok_or("missing request")?.body);
    assert!(body.contains("Inspect repository"));
    assert!(body.contains("Please finish with summary"));

    let transcript = harness
        .engine
        .storage
        .list_subagent_transcript_nodes(&child.id)?;
    assert!(
        transcript
            .iter()
            .any(|n| n.content.contains("Resumed complete."))
    );
    assert_eq!(
        harness
            .engine
            .storage
            .list_subagent_mailbox(&child.id, true)?
            .len(),
        0
    );
    harness.engine.storage.shutdown()?;
    Ok(())
}
