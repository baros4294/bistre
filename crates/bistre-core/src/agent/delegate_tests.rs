use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bistre_protocol::{
    AgentRunRecord, BistreError, DiagnosticKey, EngineEvent, MoneyMicros, ProviderDialect,
    ProviderProfile, RunStatus, SubagentControlAction, SubagentControlRequest, SubagentInspectMode,
    ThreadMode, ToolApprovalDecision, TrustPreset, UnattendedPolicy,
};
use bistre_storage::{CreateAgentRunParams, StorageHandle};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::broadcast;

use super::*;
use crate::agent::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::agent::subagent::control::{ControlActor, SubagentRuntimeRegistry, control_subagent};
use crate::agent::subagent::journal::{HelperFinishMeta, finish_helper_run_record};
use crate::agent::subagent::profiles::{attenuate_capabilities, load_subagent_profile};
use crate::agent::subagent::runtime::SubagentResumeEnv;
use crate::agent::subagent::runtime::acquire_writer_permit;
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
        hook_roots: Vec::new(),
        mcp_dispatch: HashMap::new(),
        deferred_mcp_schemas: HashMap::new(),
        disabled_mcp_tools: Vec::new(),
        web_search_endpoint: None,
        manifest_frozen: false,
    }
}

fn new_run_params(
    thread_id: &str,
    max_steps: u32,
    worktree_path: Option<String>,
) -> CreateAgentRunParams {
    CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path,
    }
}

fn ctrl_req(
    sub_run_id: &str,
    action: SubagentControlAction,
    message: Option<&str>,
) -> SubagentControlRequest {
    SubagentControlRequest {
        sub_run_id: sub_run_id.to_owned(),
        action,
        message: message.map(str::to_owned),
        interrupt: false,
        mode: SubagentInspectMode::Index,
        step_range: None,
        max_chars: None,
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
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("meta.sqlite"))?;
    let (events_tx, _) = broadcast::channel(16);
    let thread = storage.create_thread(None, "Meta", ThreadMode::Act, None, None)?;
    let parent = storage.create_agent_run(new_run_params(&thread.id, 20, None))?;

    let sub_id = start_helper_run_record(
        &storage,
        &events_tx,
        (&thread.id, &parent.id, "fix parser"),
        (12, 2, Some("worker")),
        Some(("/tmp/wt-1".to_owned(), Some("deadbeef".to_owned()))),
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
        HelperFinishMeta {
            cancelled: false,
            child_stopped: true,
            status_override: None,
            cost_micros: MoneyMicros::from_micros(42),
        },
    );
    let stopped = storage.get_agent_run(&sub_id)?.ok_or("missing run")?;
    assert_eq!(stopped.status, RunStatus::Stopped);

    let sub_id_2 = start_helper_run_record(
        &storage,
        &events_tx,
        (&thread.id, &parent.id, "fix conflict"),
        (12, 2, Some("worker")),
        Some(("/tmp/wt-2".to_owned(), Some("deadbeef".to_owned()))),
    )
    .ok_or("expected second sub_run_id")?;
    finish_helper_run_record(
        &storage,
        &events_tx,
        Some(&sub_id_2),
        &Ok("done".to_owned()),
        HelperFinishMeta {
            cancelled: false,
            child_stopped: false,
            status_override: Some(RunStatus::ConflictPreserved),
            cost_micros: MoneyMicros::from_micros(99),
        },
    );
    let conflict = storage.get_agent_run(&sub_id_2)?.ok_or("missing run")?;
    assert_eq!(conflict.status, RunStatus::ConflictPreserved);
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn runtime_registry_guard_cleans_on_drop() -> TestRes {
    let reg = SubagentRuntimeRegistry::default();
    {
        let reg_entry = reg.register_guarded("thread-1", "sub-1");
        let (stop, notify) = (reg_entry.stop, reg_entry.notify);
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
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        repo.to_string_lossy().into_owned(),
    )?;
    let thread = engine
        .storage
        .create_thread(None, title, ThreadMode::Act, None, None)?;
    let parent = engine
        .storage
        .create_agent_run(new_run_params(&thread.id, 20, None))?;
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

fn worker_env_write_cmd() -> &'static str {
    match crate::process_util::preferred_shell() {
        crate::process_util::ShellKind::Pwsh | crate::process_util::ShellKind::PowerShell => {
            "Set-Content -NoNewline -Path worker_out.txt -Value ($env:CARGO_BUILD_JOBS + '|' + $env:CARGO_TARGET_DIR)"
        }
        crate::process_util::ShellKind::Cmd => {
            "echo %CARGO_BUILD_JOBS%^|%CARGO_TARGET_DIR%>worker_out.txt"
        }
        crate::process_util::ShellKind::Sh => {
            "printf '%s|%s' \"$CARGO_BUILD_JOBS\" \"$CARGO_TARGET_DIR\" > worker_out.txt"
        }
    }
}

fn worker_bg_write_cmd() -> &'static str {
    match crate::process_util::preferred_shell() {
        crate::process_util::ShellKind::Pwsh | crate::process_util::ShellKind::PowerShell => {
            "Set-Content -NoNewline -Path bg_worker.txt -Value 'bg-ok'"
        }
        crate::process_util::ShellKind::Cmd => "echo bg-ok>bg_worker.txt",
        crate::process_util::ShellKind::Sh => "printf 'bg-ok' > bg_worker.txt",
    }
}

#[tokio::test]
async fn worker_foreground_worktree_approval_env() -> TestRes {
    let harness = setup_worker_harness("WorkerFg").await?;
    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "call_sh_1",
            "shell",
            &json!({ "command": worker_env_write_cmd() }),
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
    let child = harness
        .engine
        .storage
        .list_agent_runs(Some(&harness.thread_id), false, 16)?
        .into_iter()
        .find(|r| r.parent_run_id.as_deref() == Some(harness.parent_id.as_str()))
        .ok_or("missing foreground worker run")?;
    assert_eq!(child.status, RunStatus::ReviewPending);
    let applied = harness.engine.apply_subagent_worktree(child.id).await?;
    assert!(applied.applied);
    let written = std::fs::read_to_string(harness.repo.join("worker_out.txt"))?;
    let trimmed = written.trim_start_matches('\u{feff}').trim();
    let mut parts = trimmed.split('|');
    let jobs: usize = parts.next().unwrap_or_default().trim().parse()?;
    let target_dir = parts.next().unwrap_or_default().trim();
    assert!(jobs >= 1);
    assert_ne!(target_dir, "");
    assert!(Path::new(target_dir).is_absolute());
    let recorded = server.finish().await;
    assert_eq!(recorded.len(), 2);
    harness.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn worker_background_worktree_lifecycle() -> TestRes {
    let harness = setup_worker_harness("WorkerBg").await?;
    let bg_server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "call_bg_1",
            "shell",
            &json!({ "command": worker_bg_write_cmd() }),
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
    let mut bg_child_id = None;
    for _ in 0..240 {
        if let Some(child) = harness
            .engine
            .storage
            .list_agent_runs(Some(&harness.thread_id), false, 16)?
            .into_iter()
            .find(|r| {
                r.parent_run_id.as_deref() == Some(harness.parent_id.as_str())
                    && r.status == RunStatus::ReviewPending
            })
        {
            bg_child_id = Some(child.id);
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let child_id = bg_child_id.ok_or("background worker did not reach ReviewPending")?;
    let applied = harness.engine.apply_subagent_worktree(child_id).await?;
    assert!(applied.applied);
    assert_eq!(
        std::fs::read_to_string(harness.repo.join("bg_worker.txt"))?
            .trim_start_matches('\u{feff}')
            .trim(),
        "bg-ok"
    );
    let recorded = bg_server.finish().await;
    assert_eq!(recorded.len(), 2);
    harness.engine.storage.shutdown()?;
    Ok(())
}

async fn launch_hanging_subagent_stop(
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
        &ctrl_req(&child.id, SubagentControlAction::Stop, None),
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
async fn mid_stream_stop_resumes_with_mailbox() -> TestRes {
    let harness = setup_worker_harness("Resume").await?;
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let catalog = test_catalog(&harness.repo, false, TrustPreset::UnchainedSandbox);
    let child = launch_hanging_subagent_stop(&harness, &catalog, &keys, &cancel).await?;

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
        &ctrl_req(
            &child.id,
            SubagentControlAction::Continue,
            Some("Please finish with summary"),
        ),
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
    assert!(
        harness
            .engine
            .storage
            .consume_next_subagent_mailbox(child.id.clone(), 99)?
            .is_none()
    );
    harness.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn writer_semaphore_caps_concurrency() -> BistreResult<()> {
    for writer_cap in [1_usize, 2] {
        let sem = Arc::new(tokio::sync::Semaphore::new(writer_cap));
        let cancel = Arc::new(AtomicBool::new(false));
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));

        let futs = (0_usize..5).map(|idx| {
            let sem_c = Arc::clone(&sem);
            let cancel_c = Arc::clone(&cancel);
            let active_c = Arc::clone(&active);
            let peak_c = Arc::clone(&peak);
            async move {
                let _permit = acquire_writer_permit(Some(sem_c), &cancel_c).await?;
                let cur = active_c.fetch_add(1, Ordering::SeqCst) + 1;
                peak_c.fetch_max(cur, Ordering::SeqCst);
                let delay_ms = u64::try_from((5 - idx) * 10).unwrap_or(10);
                tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                active_c.fetch_sub(1, Ordering::SeqCst);
                Ok::<usize, BistreError>(idx)
            }
        });

        let results: Vec<usize> = join_all_ordered(futs)
            .await
            .into_iter()
            .collect::<BistreResult<Vec<_>>>()?;
        assert_eq!(results, vec![0, 1, 2, 3, 4]);
        assert!(peak.load(Ordering::SeqCst) <= writer_cap);
        assert_eq!(active.load(Ordering::SeqCst), 0);
    }
    Ok(())
}

#[tokio::test]
async fn writer_permit_aborts_immediately_when_cancelled() -> BistreResult<()> {
    let sem = Arc::new(tokio::sync::Semaphore::new(1));
    let cancel = Arc::new(AtomicBool::new(false));
    let held = Arc::clone(&sem)
        .acquire_owned()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sem"))?;
    let started_work = Arc::new(AtomicBool::new(false));
    let started_c = Arc::clone(&started_work);
    let cancel_c = Arc::clone(&cancel);
    let sem_c = Arc::clone(&sem);

    let waiter = tokio::spawn(async move {
        let _permit = acquire_writer_permit(Some(sem_c), &cancel_c).await?;
        started_c.store(true, Ordering::SeqCst);
        Ok::<(), BistreError>(())
    });

    tokio::task::yield_now().await;
    cancel.store(true, Ordering::SeqCst);
    drop(held);

    let outcome = waiter
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "join"))?;
    assert!(outcome.is_err());
    assert!(!started_work.load(Ordering::SeqCst));
    Ok(())
}

fn worker_write_catalog(ws: &Path) -> ActiveToolCatalog {
    let mut cat = test_catalog(ws, false, TrustPreset::UnchainedSandbox);
    cat.permissions
        .insert("write".to_owned(), ToolPermission::Allow);
    cat
}

async fn run_failing_wt_helper(
    h: &WorkerHarness,
    scripts: Vec<Scripted>,
) -> Result<(String, BistreError), Box<dyn std::error::Error>> {
    let child = h
        .engine
        .storage
        .create_agent_run(new_run_params(&h.thread_id, 4, None))?;
    let srv = MockServer::start(scripts).await?;
    let prov = test_provider(srv.base());
    let (keys, cancel) = (
        crate::credentials::KeyRing::default(),
        Arc::new(AtomicBool::new(false)),
    );
    let ctx = HelperContext {
        provider: &prov,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let cfg = HelperConfig {
        system_prompt: "Worker".to_owned(),
        max_steps: 4,
        build_env: None,
        handoff_ledgers: StageHandoffLedgers::default(),
        initial_cost: MoneyMicros::ZERO,
        deadline: None,
    };
    let infra = (&h.engine.storage, &h.services, &h.events_tx);
    let ids = (
        h.thread_id.as_str(),
        h.parent_id.as_str(),
        Some(child.id.as_str()),
        1,
        true,
        "Edit hello.txt",
    );
    let (out, bg_st, _) =
        run_worktree_helper_task(infra, &ctx, (worker_write_catalog(&h.repo), cfg, None), ids)
            .await;
    assert_eq!(bg_st, bistre_protocol::BackgroundTaskStatus::Failed);
    let err = out.result.clone().err().ok_or("expected error")?;
    assert_eq!(srv.finish().await.len(), 0);
    assert_eq!(
        std::fs::read_to_string(h.repo.join("hello.txt"))?,
        "base line\n"
    );
    Ok((child.id, err))
}

#[tokio::test]
async fn non_git_worker_fails_closed() -> TestRes {
    let h = setup_worker_harness("NonGit").await?;
    std::fs::remove_dir_all(h.repo.join(".git"))?;
    let scripts = vec![Scripted::sse(sse_tool_call(
        "c1",
        "write",
        &json!({ "path": "hello.txt", "content": "corrupted\n" }),
    ))];
    let (child_id, err) = run_failing_wt_helper(&h, scripts).await?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("worktree_not_git_repo"));
    let persisted = h
        .engine
        .storage
        .get_agent_run(&child_id)?
        .ok_or("missing child")?;
    assert_eq!(persisted.status, RunStatus::Failed);
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn unwritable_worktree_parent_fails_closed() -> TestRes {
    let h = setup_worker_harness("UnwritableParent").await?;
    let blocker = h
        .services
        .data_dir
        .join(crate::agent::subagent::worktree::SUBAGENT_WORKTREES_DIR);
    write_test_file(&blocker, "blocker")?;
    let (_, err) = run_failing_wt_helper(&h, Vec::new()).await?;
    assert_eq!(err.key, DiagnosticKey::InternalError);
    assert_eq!(err.detail_code.as_deref(), Some("worktree_parent_dir"));
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn missing_base_sha_fails_closed() -> TestRes {
    let h = setup_worker_harness("MissingBaseSha").await?;
    let wt = h
        .services
        .data_dir
        .join(crate::agent::subagent::worktree::SUBAGENT_WORKTREES_DIR)
        .join("wt-legacy");
    std::fs::create_dir_all(&wt)?;
    let child = h.engine.storage.create_agent_run(new_run_params(
        &h.thread_id,
        4,
        Some(wt.display().to_string()),
    ))?;
    let run = h
        .engine
        .storage
        .get_agent_run(&child.id)?
        .ok_or("missing child")?;
    let cat = worker_write_catalog(&h.repo);
    let mut spec = resolve_subagent_spec(
        &h.engine.storage,
        &h.services,
        &cat,
        (&h.thread_id, &h.parent_id, "test-chat-model"),
        ("worker", 0, None, MoneyMicros::ZERO),
        (&Value::Null, Vec::new()),
    )?;
    let env = SubagentResumeEnv {
        storage: Arc::clone(&h.engine.storage),
        services: h.services.clone(),
        events_tx: h.events_tx.clone(),
        provider: test_provider("http://127.0.0.1:9"),
        keys: crate::credentials::KeyRing::default(),
        model: "test-chat-model".to_owned(),
        catalog: cat,
        parent_cancel_flag: Arc::new(AtomicBool::new(false)),
    };
    let attach_err = crate::agent::subagent::runtime::attach_or_prepare_resume_worktree(
        &env,
        &run,
        &h.parent_id,
        &mut spec,
    )
    .await
    .err()
    .ok_or("expected attach error")?;
    assert_eq!(attach_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        attach_err.detail_code.as_deref(),
        Some("worktree_base_commit_missing")
    );
    let resolve_err = h
        .engine
        .preview_subagent_worktree(child.id)
        .await
        .err()
        .ok_or("expected resolve error")?;
    assert_eq!(resolve_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        resolve_err.detail_code.as_deref(),
        Some("worktree_base_commit_missing")
    );
    h.engine.storage.shutdown()?;
    Ok(())
}

async fn run_two_workers(
    h: &WorkerHarness,
    srv: MockServer,
    expect_ok: bool,
    expect_status: RunStatus,
    expect_reqs: usize,
) -> TestRes {
    let (keys, cancel) = (
        crate::credentials::KeyRing::default(),
        Arc::new(AtomicBool::new(false)),
    );
    let prov = test_provider(srv.base());
    let ctx = HelperContext {
        provider: &prov,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let out = run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        &worker_write_catalog(&h.repo),
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &json!({ "profile": "worker", "tasks": ["Write w1.txt", "Write w2.txt"] }),
    )
    .await?;
    assert_eq!(out.ok, expect_ok);
    let runs: Vec<_> = h
        .engine
        .storage
        .list_agent_runs(Some(&h.thread_id), false, 16)?
        .into_iter()
        .filter(|r| r.parent_run_id.as_deref() == Some(h.parent_id.as_str()))
        .collect();
    assert_eq!(runs.len(), 2);
    assert!(
        runs.iter().all(|r| r.status == expect_status),
        "expected {expect_status:?}, got: {:?}",
        runs.iter()
            .map(|r| (r.status, r.error_key.as_deref()))
            .collect::<Vec<_>>()
    );
    assert_eq!(srv.finish().await.len(), expect_reqs);
    Ok(())
}

#[tokio::test]
async fn parallel_workers_isolate_or_fail_closed() -> TestRes {
    let ok_h = setup_worker_harness("ParOk").await?;
    let ok_srv = MockServer::start_with_handler(4, |req| {
        let body = String::from_utf8_lossy(&req.body);
        if body.contains("\"role\":\"tool\"") {
            return Scripted::sse(sse_text("done"));
        }
        if body.contains("Write w1.txt") {
            Scripted::sse(sse_tool_call(
                "c1",
                "write",
                &json!({ "path": "w1.txt", "content": "one\n" }),
            ))
        } else {
            Scripted::sse(sse_tool_call(
                "c2",
                "write",
                &json!({ "path": "w2.txt", "content": "two\n" }),
            ))
        }
    })
    .await?;
    run_two_workers(&ok_h, ok_srv, true, RunStatus::ReviewPending, 4).await?;
    assert!(std::fs::symlink_metadata(ok_h.repo.join("w1.txt")).is_err());
    assert!(std::fs::symlink_metadata(ok_h.repo.join("w2.txt")).is_err());
    ok_h.engine.storage.shutdown()?;

    let fail_h = setup_worker_harness("ParFail").await?;
    std::fs::remove_dir_all(fail_h.repo.join(".git"))?;
    let fail_srv = MockServer::start(Vec::new()).await?;
    run_two_workers(&fail_h, fail_srv, false, RunStatus::Failed, 0).await?;
    assert_eq!(
        std::fs::read_to_string(fail_h.repo.join("hello.txt"))?,
        "base line\n"
    );
    fail_h.engine.storage.shutdown()?;
    Ok(())
}
