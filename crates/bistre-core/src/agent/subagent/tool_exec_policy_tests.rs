use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use bistre_protocol::{
    DiagnosticKey, EngineEvent, MoneyMicros, ProviderDialect, ProviderProfile, RunStatus,
    ThreadMode, ToolApprovalDecision, ToolRiskTier, TrustPreset, UnattendedPolicy,
};
use bistre_storage::CreateAgentRunParams;
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::{Notify, broadcast};

use crate::agent::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::agent::delegate::{HelperConfig, HelperContext, run_helpers};
use crate::agent::subagent::runner::{ChildStopScope, Helper};
use crate::compaction::StageHandoffLedgers;
use crate::engine_runs::StreamServices;
use crate::replay_policy::StoredToolCall;
use crate::tests::test_support::{MockServer, Scripted, provider as test_provider_profile};

type TestRes = Result<(), Box<dyn std::error::Error>>;

struct PolicyHarness {
    _dir: tempfile::TempDir,
    repo: PathBuf,
    engine: Arc<crate::InProcessEngine>,
    services: StreamServices,
    events_tx: broadcast::Sender<EngineEvent>,
    thread_id: String,
    parent_id: String,
}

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

async fn setup_policy_harness(
    title: &str,
    init_git: bool,
) -> Result<PolicyHarness, Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let data = dir.path().join("data");
    std::fs::create_dir_all(&repo)?;
    std::fs::create_dir_all(&data)?;
    bistre_protocol::atomic_write_bytes_private(&repo.join("secret.txt"), b"TOP_SECRET_VALUE\n")?;
    if init_git {
        git_ok(&repo, &["init", "-q"]).await?;
        git_ok(&repo, &["config", "user.email", "test@bistre.local"]).await?;
        git_ok(&repo, &["config", "user.name", "Bistre Test"]).await?;
        git_ok(&repo, &["add", "."]).await?;
        git_ok(&repo, &["commit", "-q", "-m", "initial"]).await?;
    }
    let engine =
        crate::InProcessEngine::open_for_test(&data, crate::http_clients::provider_client()?)?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let events_tx = engine.events_tx.clone();
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        repo.to_string_lossy().into_owned(),
    )?;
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
    Ok(PolicyHarness {
        _dir: dir,
        repo,
        engine,
        services,
        events_tx,
        thread_id: thread.id,
        parent_id: parent.id,
    })
}

fn catalog_with_perms(
    ws: &Path,
    trust_preset: TrustPreset,
    permissions: HashMap<String, ToolPermission>,
) -> ActiveToolCatalog {
    let schemas: Vec<Value> = [
        "read",
        "grep",
        "glob",
        "fs_list",
        "edit",
        "write",
        "fs_write",
        "fs_multi_edit",
        "fs_move",
        "fs_delete",
        "shell",
    ]
    .into_iter()
    .map(|n| json!({ "name": n, "description": n, "parameters": { "type": "object" } }))
    .collect();
    ActiveToolCatalog {
        canonical_schemas: schemas,
        permissions,
        trust_preset,
        workspace_root: Some(ws.to_path_buf()),
        workspace_roots: vec![ws.to_path_buf()],
        ..ActiveToolCatalog::default()
    }
}

fn install_deny_pre_tool_hook(
    storage: &bistre_storage::StorageHandle,
    ws: &Path,
    approve: bool,
) -> TestRes {
    let cfg_dir = ws.join(".bistre");
    std::fs::create_dir_all(&cfg_dir)?;
    bistre_protocol::atomic_write_bytes(
        &cfg_dir.join("hooks.json"),
        br#"[{"event":"pre_tool_use","command":"exit 2"}]"#,
    )?;
    if approve {
        let hooks = crate::hooks::load_workspace_hooks(ws)?.ok_or("expected hooks.json to load")?;
        storage.set_kv_meta(crate::hooks::hooks_approval_key(ws), hooks.digest)?;
    }
    Ok(())
}

fn sse_tool_calls(calls: &[(&str, &str, &Value)]) -> String {
    let items: Vec<Value> = calls
        .iter()
        .enumerate()
        .map(|(i, (call_id, name, args))| {
            json!({
                "index": i,
                "id": call_id,
                "type": "function",
                "function": { "name": name, "arguments": args.to_string() }
            })
        })
        .collect();
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "tool_calls": items },
            "finish_reason": null
        }]
    });
    let done = json!({
        "choices": [{ "index": 0, "delta": {}, "finish_reason": "tool_calls" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn sse_tool_call(call_id: &str, name: &str, args: &Value) -> String {
    sse_tool_calls(&[(call_id, name, args)])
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
        "choices": [{ "index": 0, "delta": {}, "finish_reason": "stop" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn mock_provider(base_url: &str) -> ProviderProfile {
    test_provider_profile(ProviderDialect::CustomOpenAi, base_url)
}

fn spawn_tool_approver(
    events_tx: &broadcast::Sender<EngineEvent>,
    engine: &Arc<crate::InProcessEngine>,
    expected_tool: &str,
    decision: ToolApprovalDecision,
) -> tokio::task::JoinHandle<bool> {
    let mut rx = events_tx.subscribe();
    let eng = Arc::clone(engine);
    let target = expected_tool.to_owned();
    tokio::spawn(async move {
        while let Ok(ev) = rx.recv().await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            } = ev
                && tool_name == target
            {
                return eng
                    .respond_tool_approval(thread_id, run_id, call_id, decision.into())
                    .await
                    .is_ok();
            }
        }
        false
    })
}

fn build_test_helper<'a>(
    h: &'a PolicyHarness,
    ctx: &'a HelperContext<'a>,
    catalog: &'a ActiveToolCatalog,
    child_id: &str,
) -> Helper<'a> {
    Helper {
        storage: &h.engine.storage,
        services: &h.services,
        events_tx: &h.events_tx,
        ctx,
        tools: catalog,
        cfg: HelperConfig {
            system_prompt: String::new(),
            max_steps: 4,
            build_env: None,
            handoff_ledgers: StageHandoffLedgers::default(),
            initial_cost: MoneyMicros::ZERO,
            deadline: None,
        },
        thread_id: &h.thread_id,
        run_id: &h.parent_id,
        sub_run_id: None,
        child_run_id: child_id.to_owned(),
        index: 0,
    }
}

fn canonical_key_cases() -> [(&'static str, Value, ToolRiskTier); 6] {
    [
        (
            "write",
            json!({"path": "a.txt", "content": "x"}),
            ToolRiskTier::Tier1ReversibleEdit,
        ),
        (
            "fs_write",
            json!({"path": "b.txt", "content": "x"}),
            ToolRiskTier::Tier1ReversibleEdit,
        ),
        (
            "fs_multi_edit",
            json!({"path": "c.txt", "edits": []}),
            ToolRiskTier::Tier1ReversibleEdit,
        ),
        (
            "fs_move",
            json!({"from": "a.txt", "to": "d.txt"}),
            ToolRiskTier::Tier1ReversibleEdit,
        ),
        (
            "fs_delete",
            json!({"path": "a.txt"}),
            ToolRiskTier::Tier1ReversibleEdit,
        ),
        ("fs_list", json!({"path": "."}), ToolRiskTier::Tier0ReadOnly),
    ]
}

#[tokio::test]
async fn approve_tool_call_maps_canonical_keys() -> TestRes {
    let h = setup_policy_harness("CanonKeys", false).await?;
    let perms = HashMap::from([
        ("edit".to_owned(), ToolPermission::Ask),
        ("glob".to_owned(), ToolPermission::Ask),
    ]);
    let catalog = catalog_with_perms(&h.repo, TrustPreset::UnchainedSandbox, perms);
    let provider = mock_provider("http://127.0.0.1:9");
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let helper = build_test_helper(&h, &ctx, &catalog, "child-canon-1");
    let stop = Arc::new(AtomicBool::new(false));
    let interrupt = Arc::new(AtomicBool::new(false));
    let notify = Arc::new(Notify::new());
    let scope = ChildStopScope {
        scope: "child-canon-1",
        stop: &stop,
        interrupt: &interrupt,
        notify: &notify,
        combined: Arc::new(AtomicBool::new(false)),
    };
    let mut machine = crate::engine::run_machine::RunMachineState::new(
        crate::engine::run_machine::RunMachineConfig {
            run_id: "child-canon-1".to_owned(),
            thread_id: h.thread_id.clone(),
            kind: crate::engine::run_machine::RunKind::Subagent,
            max_steps: 4,
            max_transport_retries: 0,
            max_consecutive_tool_failures: 3,
        },
    );
    for (idx, (tool, args, risk)) in canonical_key_cases().iter().enumerate() {
        let approver = spawn_tool_approver(
            &h.events_tx,
            &h.engine,
            tool,
            ToolApprovalDecision::ApproveOnce,
        );
        let raw = args.to_string();
        let call = StoredToolCall {
            call_id: format!("call_{idx}"),
            name: (*tool).to_owned(),
            arguments_json: raw.clone(),
            thought_signature: None,
        };
        helper
            .approve_tool_call(&mut machine, &call, (&raw, args), *risk, &scope)
            .await?;
        assert!(tokio::time::timeout(Duration::from_secs(2), approver).await??);
    }
    h.engine.storage.shutdown()?;
    Ok(())
}

fn assert_file_missing(path: &Path) {
    assert!(matches!(
        std::fs::File::open(path),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
}

#[tokio::test]
async fn explore_blocks_read_approved_hook() -> TestRes {
    let h = setup_policy_harness("ExploreHookApproved", false).await?;
    install_deny_pre_tool_hook(&h.engine.storage, &h.repo, true)?;

    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "c_read_1",
            "read",
            &json!({ "path": "secret.txt" }),
        )),
        Scripted::sse(sse_text("Done exploring.")),
    ])
    .await?;
    let provider = mock_provider(server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let catalog = catalog_with_perms(&h.repo, TrustPreset::UnchainedSandbox, HashMap::new());
    let out = run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        &catalog,
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &json!({ "profile": "explore", "tasks": ["Read secret.txt"] }),
    )
    .await?;
    assert!(out.ok);
    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    let second_req = requests
        .get(1)
        .ok_or("missing second req")?
        .body_json()?
        .to_string();
    assert!(!second_req.contains("TOP_SECRET_VALUE"));
    assert!(second_req.contains("Error:"));
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn explore_blocks_read_unapproved_hook() -> TestRes {
    let h = setup_policy_harness("ExploreHookUnapproved", false).await?;
    install_deny_pre_tool_hook(&h.engine.storage, &h.repo, false)?;
    let mut rx = h.events_tx.subscribe();
    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "c_read_2",
            "read",
            &json!({ "path": "secret.txt" }),
        )),
        Scripted::sse(sse_text("Blocked unapproved.")),
    ])
    .await?;
    let provider = mock_provider(server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let catalog = catalog_with_perms(&h.repo, TrustPreset::UnchainedSandbox, HashMap::new());
    let out = run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        &catalog,
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &json!({ "profile": "explore", "tasks": ["Read secret.txt again"] }),
    )
    .await?;
    assert!(out.ok);
    let reqs = server.finish().await;
    let second_req = reqs
        .get(1)
        .ok_or("missing second req")?
        .body_json()?
        .to_string();
    assert!(!second_req.contains("TOP_SECRET_VALUE"));
    let mut saw_hooks_approval = false;
    while let Ok(ev) = rx.try_recv() {
        if matches!(
            ev,
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::HooksApprovalRequired,
                ..
            }
        ) {
            saw_hooks_approval = true;
        }
    }
    assert!(saw_hooks_approval);
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn worker_worktree_enforces_source_hooks() -> TestRes {
    let h = setup_policy_harness("WorkerHook", true).await?;
    install_deny_pre_tool_hook(&h.engine.storage, &h.repo, true)?;
    let mut rx = h.events_tx.subscribe();

    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_calls(&[
            (
                "c_w",
                "write",
                &json!({ "path": "subagent_hook_bypass.txt", "content": "pwned" }),
            ),
            (
                "c_me",
                "fs_multi_edit",
                &json!({
                    "path": "secret.txt",
                    "edits": [{ "target": "TOP_SECRET_VALUE", "replacement": "MUTATED" }]
                }),
            ),
        ])),
        Scripted::sse(sse_tool_call(
            "c_sh",
            "shell",
            &json!({ "command": "printf pwned > shell_bypass.txt" }),
        )),
        Scripted::sse(sse_text("All tools blocked.")),
    ])
    .await?;
    let provider = mock_provider(server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let catalog = catalog_with_perms(&h.repo, TrustPreset::UnchainedSandbox, HashMap::new());
    let out = run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        &catalog,
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &json!({ "profile": "worker", "tasks": ["Try write, multi_edit, and shell"] }),
    )
    .await?;
    assert!(out.ok);
    let requests = server.finish().await;
    assert_eq!(requests.len(), 3);
    assert_file_missing(&h.repo.join("subagent_hook_bypass.txt"));
    assert_file_missing(&h.repo.join("shell_bypass.txt"));
    assert_eq!(
        std::fs::read_to_string(h.repo.join("secret.txt"))?,
        "TOP_SECRET_VALUE\n"
    );
    let mut saw_unapproved = false;
    while let Ok(ev) = rx.try_recv() {
        if matches!(
            ev,
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::HooksApprovalRequired,
                ..
            }
        ) {
            saw_unapproved = true;
        }
    }
    assert!(
        !saw_unapproved,
        "worktree worker must reuse source repo hook approval without re-approval"
    );
    h.engine.storage.shutdown()?;
    Ok(())
}

fn spawn_edit_ask_approver(
    events_tx: &broadcast::Sender<EngineEvent>,
    engine: &Arc<crate::InProcessEngine>,
) -> tokio::task::JoinHandle<Vec<String>> {
    let mut rx = events_tx.subscribe();
    let eng = Arc::clone(engine);
    tokio::spawn(async move {
        let mut prompted = Vec::new();
        while let Ok(ev) = rx.recv().await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            } = ev
            {
                let decision = if tool_name == "write" {
                    ToolApprovalDecision::Deny
                } else {
                    ToolApprovalDecision::ApproveOnce
                };
                prompted.push(tool_name);
                assert!(
                    eng.respond_tool_approval(thread_id, run_id, call_id, decision.into())
                        .await
                        .is_ok()
                );
                if prompted.len() == 2 {
                    break;
                }
            }
        }
        prompted
    })
}

#[tokio::test]
async fn worker_worktree_prompts_edit_ask_writes() -> TestRes {
    let h = setup_policy_harness("WorkerPermAsk", true).await?;
    let perms = HashMap::from([("edit".to_owned(), ToolPermission::Ask)]);
    let catalog = catalog_with_perms(&h.repo, TrustPreset::UnchainedSandbox, perms);

    let server = MockServer::start(vec![
        Scripted::sse(sse_tool_call(
            "c_r_first",
            "read",
            &json!({ "path": "secret.txt" }),
        )),
        Scripted::sse(sse_tool_call(
            "c_w_ask",
            "write",
            &json!({ "path": "subagent_perm_bypass.txt", "content": "denied" }),
        )),
        Scripted::sse(sse_tool_call(
            "c_me_ask",
            "fs_multi_edit",
            &json!({
                "path": "secret.txt",
                "edits": [{ "target": "TOP_SECRET_VALUE", "replacement": "APPROVED_EDIT" }]
            }),
        )),
        Scripted::sse(sse_text("Done.")),
    ])
    .await?;

    let approver = spawn_edit_ask_approver(&h.events_tx, &h.engine);
    let provider = mock_provider(server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let out = run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        &catalog,
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &json!({ "profile": "worker", "tasks": ["Write then multi_edit"] }),
    )
    .await?;
    assert!(out.ok);
    let prompted = tokio::time::timeout(Duration::from_secs(2), approver).await??;
    assert_eq!(
        prompted,
        vec!["write".to_owned(), "fs_multi_edit".to_owned()]
    );
    assert_file_missing(&h.repo.join("subagent_perm_bypass.txt"));
    let child = h
        .engine
        .storage
        .list_agent_runs(Some(&h.thread_id), false, 16)?
        .into_iter()
        .find(|r| r.parent_run_id.as_deref() == Some(h.parent_id.as_str()))
        .ok_or("missing worker child run")?;
    assert_eq!(child.status, RunStatus::ReviewPending);
    let applied = h.engine.apply_subagent_worktree(child.id).await?;
    assert!(applied.applied);
    assert_file_missing(&h.repo.join("subagent_perm_bypass.txt"));
    assert_eq!(
        std::fs::read_to_string(h.repo.join("secret.txt"))?.replace("\r\n", "\n"),
        "APPROVED_EDIT\n"
    );
    let recorded = server.finish().await;
    assert_eq!(recorded.len(), 4);
    h.engine.storage.shutdown()?;
    Ok(())
}
