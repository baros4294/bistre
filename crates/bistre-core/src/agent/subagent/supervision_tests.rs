use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use bistre_protocol::{
    EngineEvent, ProviderDialect, RunStatus, SubagentControlAction, SubagentControlRequest,
    SubagentInspectMode, ThreadMode, ToolRiskTier, TrustPreset, UnattendedPolicy,
};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::{Notify, broadcast};

use super::{
    control::{ControlActor, control_subagent},
    scheduler::{AdaptiveScheduler, EnvProbeStatus, WorkspaceEnvRegistry},
    worktree::prepare_overlay_worktree,
    worktree_ops::detect_sibling_worktree_overlaps,
};
use crate::{
    agent::{
        agent_tools::{ActiveToolCatalog, ToolPermission},
        delegate::{HelperContext, run_helpers},
    },
    engine_runs::StreamServices,
    mcp::mcp_cancel::CancellationToken,
    tests::test_support::{MockServer, Scripted, ScriptedBody, provider as test_provider_profile},
    tools::shell_progress::tool_shell_with_progress_and_env,
};

type TestRes = Result<(), Box<dyn std::error::Error>>;

struct Harness {
    _dir: tempfile::TempDir,
    ws: PathBuf,
    data: PathBuf,
    engine: Arc<crate::InProcessEngine>,
    services: StreamServices,
    events_tx: broadcast::Sender<EngineEvent>,
    thread_id: String,
    parent_id: String,
}

fn setup_harness() -> Result<Harness, Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let (ws, data) = (dir.path().join("ws"), dir.path().join("data"));
    std::fs::create_dir_all(&ws)?;
    std::fs::create_dir_all(&data)?;
    let engine =
        crate::InProcessEngine::open_for_test(&data, crate::http_clients::provider_client()?)?;
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        ws.to_string_lossy().into_owned(),
    )?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let events_tx = engine.events_tx.clone();
    let thread = engine
        .storage
        .create_thread(None, "Sup", ThreadMode::Act, None, None)?;
    let parent = engine
        .storage
        .create_agent_run(bistre_storage::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 20,
            unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
            worktree_path: None,
        })?;
    Ok(Harness {
        _dir: dir,
        ws,
        data,
        engine,
        services,
        events_tx,
        thread_id: thread.id,
        parent_id: parent.id,
    })
}

fn sse_text(content: &str) -> String {
    let c = json!({"choices":[{"index":0,"delta":{"role":"assistant","content":content},"finish_reason":null}]});
    let d = json!({"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]});
    format!("data: {c}\n\ndata: {d}\n\ndata: [DONE]\n\n")
}

fn sse_tool(id: &str, name: &str, args: &Value) -> String {
    let c = json!({"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":id,"type":"function","function":{"name":name,"arguments":args.to_string()}}]},"finish_reason":null}]});
    let d = json!({"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]});
    format!("data: {c}\n\ndata: {d}\n\ndata: [DONE]\n\n")
}

fn test_catalog(ws: &Path) -> ActiveToolCatalog {
    let schemas = [
        "read",
        "grep",
        "glob",
        "fs_list",
        "edit",
        "write",
        "shell",
        "agent_delegate",
    ]
    .into_iter()
    .map(|n| json!({"name": n, "description": n, "parameters": {"type": "object"}}))
    .collect();
    ActiveToolCatalog {
        canonical_schemas: schemas,
        permissions: HashMap::from([("agent_delegate".to_owned(), ToolPermission::Allow)]),
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(ws.to_path_buf()),
        workspace_roots: vec![ws.to_path_buf()],
        ..ActiveToolCatalog::default()
    }
}

async fn run_mock_delegate(
    h: &Harness,
    server: &MockServer,
    catalog: &ActiveToolCatalog,
    args: Value,
) -> Result<crate::tools::ToolExecutionOutput, Box<dyn std::error::Error>> {
    let provider = test_provider_profile(ProviderDialect::CustomOpenAi, server.base());
    let keys = crate::credentials::KeyRing::default();
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "mock-model",
        cancel_flag: &cancel,
    };
    Ok(run_helpers(
        &h.engine.storage,
        &h.services,
        &h.events_tx,
        catalog,
        &ctx,
        &h.thread_id,
        &h.parent_id,
        &args,
    )
    .await?)
}

#[tokio::test]
async fn supervisor_drains_delete_shutdown() -> TestRes {
    let h = setup_harness()?;
    let (exited, shut_exited) = (
        Arc::new(AtomicBool::new(false)),
        Arc::new(AtomicBool::new(false)),
    );
    for (tid, sid, flag) in [
        (h.thread_id.clone(), "sub-drain-1", Arc::clone(&exited)),
        ("t-shut".to_owned(), "sub-shut-1", Arc::clone(&shut_exited)),
    ] {
        let reg = h.engine.subagent_registry.clone();
        let tid_c = tid.clone();
        h.engine
            .subagent_registry
            .spawn_supervised(&tid, sid, async move {
                let sig = reg.register_guarded(&tid_c, sid);
                while !sig.stop.load(Ordering::SeqCst) {
                    sig.notify.notified().await;
                }
                flag.store(true, Ordering::SeqCst);
            });
    }
    tokio::task::yield_now().await;
    h.engine
        .delete_threads_batch_inner(vec![h.thread_id])
        .await?;
    assert!(exited.load(Ordering::SeqCst));
    h.engine
        .shutdown_inner_with_timeouts(Duration::from_secs(2), Some(Duration::from_secs(2)))
        .await?;
    assert!(shut_exited.load(Ordering::SeqCst));
    Ok(())
}

#[tokio::test]
async fn shell_tool_cancels_on_token() -> TestRes {
    let dir = tempdir()?;
    let token = CancellationToken::new();
    let tok_c = token.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(80)).await;
        tok_c.cancel();
    });
    let start = Instant::now();
    let res =
        tool_shell_with_progress_and_env(dir.path(), "sleep 30", 10_000, None, &[], Some(&token))
            .await;
    assert!(res.is_err());
    assert!(start.elapsed() < Duration::from_secs(4));
    Ok(())
}

#[test]
fn shared_writer_sem_raii_env_guard() -> TestRes {
    let dir = tempdir()?;
    let scheduler = AdaptiveScheduler::new(dir.path());
    let ws = dir.path().join("ws");
    assert!(Arc::ptr_eq(
        &scheduler.writer_semaphore(&ws, 2),
        &scheduler.writer_semaphore(&ws, 2)
    ));

    let env_reg = WorkspaceEnvRegistry::default();
    env_reg.record(
        "p1",
        "cargo",
        EnvProbeStatus::Unavailable("missing".to_owned()),
    );
    let (g1, g2) = (
        env_reg.acquire_parent_guard("p1"),
        env_reg.acquire_parent_guard("p1"),
    );
    assert!(env_reg.lookup("p1", "cargo").is_some());
    drop(g1);
    assert!(env_reg.lookup("p1", "cargo").is_some());
    drop(g2);
    assert!(env_reg.lookup("p1", "cargo").is_none());
    Ok(())
}

#[tokio::test]
async fn interrupt_steer_reconciles_continues() -> TestRes {
    let h = setup_harness()?;
    let sent_notify = Arc::new(Notify::new());
    let partial = json!({"choices":[{"index":0,"delta":{"role":"assistant","content":"draft "},"finish_reason":null}]});
    let server = MockServer::start(vec![
        Scripted {
            status: 200,
            headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
            body: ScriptedBody::PartialNotifyThenHang {
                sent: format!("data: {partial}\n\n").into_bytes(),
                on_sent: Arc::clone(&sent_notify),
            },
        },
        Scripted::sse(sse_text("pivoted final answer")),
    ])
    .await?;

    let (st_c, tx_c, reg_c, bg_c) = (
        h.engine.storage.clone(),
        h.events_tx.clone(),
        h.engine.subagent_registry.clone(),
        Arc::clone(&h.engine.bg_tasks),
    );
    let (tid_c, pid_c) = (h.thread_id.clone(), h.parent_id.clone());
    let steerer = tokio::spawn(async move {
        sent_notify.notified().await;
        let child = st_c
            .list_agent_runs(Some(&tid_c), false, 20)?
            .into_iter()
            .find(|r| r.parent_run_id.as_deref() == Some(&pid_c))
            .ok_or_else(|| {
                bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageNotFound)
            })?;
        let req = SubagentControlRequest {
            sub_run_id: child.id,
            action: SubagentControlAction::Steer,
            message: Some("pivot now".to_owned()),
            interrupt: true,
            mode: SubagentInspectMode::Index,
            step_range: None,
            max_chars: None,
        };
        control_subagent(
            &st_c,
            &tx_c,
            &reg_c,
            &bg_c,
            None,
            ControlActor::Parent {
                thread_id: &tid_c,
                run_id: &pid_c,
            },
            &req,
        )
    });

    let out = run_mock_delegate(
        &h,
        &server,
        &test_catalog(&h.ws),
        json!({"profile":"explore","tasks":["Draft"]}),
    )
    .await?;
    assert!(steerer.await??.ok);
    assert!(out.ok && out.output_text.contains("pivoted final answer"));
    let child = h
        .engine
        .storage
        .list_agent_runs(Some(&h.thread_id), false, 20)?
        .into_iter()
        .find(|r| r.parent_run_id.as_deref() == Some(&h.parent_id))
        .ok_or("missing child")?;
    assert_eq!(child.status, RunStatus::Completed);
    let recorded = server.finish().await;
    assert_eq!(recorded.len(), 2);
    assert!(
        String::from_utf8_lossy(&recorded.get(1).ok_or("missing 2nd")?.body).contains("pivot now")
    );
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn runner_retries_500_journals_tier() -> TestRes {
    let h = setup_harness()?;
    bistre_protocol::atomic_write_bytes_private(&h.ws.join("readme.txt"), b"ok-content")?;
    let server = MockServer::start(vec![
        Scripted {
            status: 500,
            headers: vec![("Content-Type".to_owned(), "text/plain".to_owned())],
            body: ScriptedBody::Full(b"transient error".to_vec()),
        },
        Scripted::sse(sse_tool(
            "call_read_1",
            "read",
            &json!({"path": "readme.txt"}),
        )),
        Scripted::sse(sse_text("Read succeeded after retry.")),
    ])
    .await?;
    let out = run_mock_delegate(
        &h,
        &server,
        &test_catalog(&h.ws),
        json!({"profile":"explore","tasks":["Read"]}),
    )
    .await?;
    assert!(out.ok && out.output_text.contains("Read succeeded after retry."));
    let child = h
        .engine
        .storage
        .list_agent_runs(Some(&h.thread_id), false, 20)?
        .into_iter()
        .find(|r| r.parent_run_id.as_deref() == Some(&h.parent_id))
        .ok_or("missing child")?;
    let steps = h.engine.storage.list_run_steps(&child.id)?;
    let read_step = steps
        .iter()
        .find(|s| s.tool_name == "read")
        .ok_or("missing read step")?;
    assert_eq!(read_step.risk_tier, ToolRiskTier::Tier0ReadOnly);
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn nested_delegate_enforces_max_depth() -> TestRes {
    let h = setup_harness()?;
    std::fs::create_dir_all(h.ws.join(".agents/agents"))?;
    bistre_protocol::atomic_write_bytes_private(
        &h.ws.join(".agents/agents/delegator.md"),
        b"---\nname: delegator\naccess: read_only\nisolation: direct\ntools: [read, agent_delegate]\nmax_steps: 5\n---\nDelegate.\n",
    )?;
    let server = MockServer::start(vec![
        Scripted::sse(sse_tool(
            "c1",
            "agent_delegate",
            &json!({"profile":"delegator","tasks":["L2"]}),
        )),
        Scripted::sse(sse_tool(
            "c2",
            "agent_delegate",
            &json!({"profile":"delegator","tasks":["L3"]}),
        )),
        Scripted::sse(sse_text("grandchild-done")),
        Scripted::sse(sse_text("child-wrapped-grandchild")),
    ])
    .await?;
    let out = run_mock_delegate(
        &h,
        &server,
        &test_catalog(&h.ws),
        json!({"profile":"delegator","tasks":["L1"]}),
    )
    .await?;
    assert!(out.ok && out.output_text.contains("child-wrapped-grandchild"));
    assert_eq!(
        h.engine
            .storage
            .list_agent_runs(Some(&h.thread_id), false, 20)?
            .len(),
        3
    );
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn subagent_executes_attenuated_mcp_schema_tool() -> TestRes {
    let h = setup_harness()?;
    std::fs::create_dir_all(h.ws.join(".agents/agents"))?;
    bistre_protocol::atomic_write_bytes_private(
        &h.ws.join(".agents/agents/mcp-reader.md"),
        b"---\nname: mcp-reader\naccess: read_only\nisolation: direct\ntools: [read, mcp_schema]\nmax_steps: 5\n---\nMCP.\n",
    )?;
    let server = MockServer::start(vec![
        Scripted::sse(sse_tool(
            "c_mcp",
            "mcp_schema",
            &json!({"tool_name": "mcp__demo__ping"}),
        )),
        Scripted::sse(sse_text("mcp-schema-resolved")),
    ])
    .await?;
    let mut catalog = test_catalog(&h.ws);
    catalog.deferred_mcp_schemas.insert(
        "mcp__demo__ping".to_owned(),
        json!({"name":"mcp__demo__ping","description":"Deferred Ping MCP","parameters":{"type":"object"}}),
    );
    catalog
        .canonical_schemas
        .push(json!({"name":"mcp_schema","description":"Schema","parameters":{"type":"object"}}));
    catalog
        .permissions
        .insert("mcp_schema".to_owned(), ToolPermission::Allow);
    let out = run_mock_delegate(
        &h,
        &server,
        &catalog,
        json!({"profile":"mcp-reader","tasks":["MCP"]}),
    )
    .await?;
    assert!(out.ok && out.output_text.contains("mcp-schema-resolved"));
    let recorded = server.finish().await;
    assert!(
        String::from_utf8_lossy(&recorded.get(1).ok_or("missing 2nd")?.body)
            .contains("Deferred Ping MCP")
    );
    h.engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn sibling_worktree_overlap_reports_files() -> TestRes {
    let h = setup_harness()?;
    bistre_protocol::atomic_write_bytes_private(&h.ws.join("shared.txt"), b"v0\n")?;
    let git_exe = crate::process_util::resolve_trusted_system_exe("git")
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "git"))?;
    for args in [
        &["init"][..],
        &["config", "user.name", "bistre-test"],
        &["config", "user.email", "test@bistre.local"],
        &["add", "-A"],
        &["commit", "--no-verify", "-m", "init"],
    ] {
        let mut cmd = crate::agent::subagent::worktree::git_cmd(&git_exe, &h.ws);
        cmd.args(args);
        let out = crate::process_util::run_bounded(cmd, Duration::from_secs(15)).await?;
        assert!(out.status.success(), "git {args:?} failed");
    }
    let s1 = prepare_overlay_worktree(&h.ws, &h.data, "sib-1").await?;
    let s2 = prepare_overlay_worktree(&h.ws, &h.data, "sib-2").await?;
    bistre_protocol::atomic_write_bytes_private(
        &Path::new(&s1.worktree_path).join("shared.txt"),
        b"v1\n",
    )?;
    bistre_protocol::atomic_write_bytes_private(
        &Path::new(&s2.worktree_path).join("shared.txt"),
        b"v2\n",
    )?;
    let mk = |wt: String| bistre_storage::CreateAgentRunParams {
        thread_id: h.thread_id.clone(),
        parent_run_id: Some(h.parent_id.clone()),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: Some(wt),
    };
    let r1 = h.engine.storage.create_agent_run(mk(s1.worktree_path))?;
    let r2 = h.engine.storage.create_agent_run(mk(s2.worktree_path))?;
    h.engine.storage.update_agent_run(
        r1.id,
        bistre_storage::AgentRunUpdate {
            status: Some(RunStatus::ReviewPending),
            base_commit_sha: Some(Some(s1.base_commit_sha)),
            ..bistre_storage::AgentRunUpdate::default()
        },
    )?;
    let warning = detect_sibling_worktree_overlaps(
        &h.engine.storage,
        &r2.id,
        &h.ws,
        &["shared.txt".to_owned()],
    )
    .await;
    assert!(warning.as_deref().is_some_and(|m| m.contains("shared.txt")));
    h.engine.storage.shutdown()?;
    Ok(())
}
