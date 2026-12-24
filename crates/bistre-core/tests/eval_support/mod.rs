//! Production `InProcessEngine` replay harness for `agent_replay_eval`.

pub(crate) mod fixtures;

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use bistre_core::run_machine::{
    ManualClock, ProviderStreamRequest, ProviderStreamTransport, StreamOutcome,
};
use bistre_core::{BoxFuture, InProcessEngine, VaultKey};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRole, ProviderDialect,
    ProviderPatch, RunStatus, TrustPreset,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Mutex, Notify, broadcast};

pub(crate) use fixtures::*;

/// Sticky one-way gate that blocks until released, then lets all callers pass immediately.
pub(crate) struct ReleaseGate {
    released: std::sync::atomic::AtomicBool,
    notify: Notify,
}

impl ReleaseGate {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            released: std::sync::atomic::AtomicBool::new(false),
            notify: Notify::new(),
        })
    }

    pub(crate) fn release(&self) {
        self.released
            .store(true, std::sync::atomic::Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    pub(crate) async fn wait(&self) {
        while !self.released.load(std::sync::atomic::Ordering::SeqCst) {
            let fut = self.notify.notified();
            if self.released.load(std::sync::atomic::Ordering::SeqCst) {
                return;
            }
            fut.await;
        }
    }
}

/// Scripted offline provider transport for primary and subagent replay turns.
pub(crate) struct ScriptedTransport {
    primary_turns: Mutex<VecDeque<BistreResult<StreamOutcome>>>,
    subagent_queues: Mutex<VecDeque<VecDeque<BistreResult<StreamOutcome>>>>,
    subagent_assigned: Mutex<HashMap<String, VecDeque<BistreResult<StreamOutcome>>>>,
    recorded: Mutex<Vec<ProviderStreamRequest>>,
    subagent_gate: Option<Arc<ReleaseGate>>,
}

impl ScriptedTransport {
    pub(crate) fn primary_only(turns: Vec<BistreResult<StreamOutcome>>) -> Arc<Self> {
        Arc::new(Self {
            primary_turns: Mutex::new(turns.into()),
            subagent_queues: Mutex::new(VecDeque::new()),
            subagent_assigned: Mutex::new(HashMap::new()),
            recorded: Mutex::new(Vec::new()),
            subagent_gate: None,
        })
    }

    pub(crate) fn with_subagents(
        primary: Vec<BistreResult<StreamOutcome>>,
        subagents: Vec<Vec<BistreResult<StreamOutcome>>>,
        subagent_gate: Option<Arc<ReleaseGate>>,
    ) -> Arc<Self> {
        let queues = subagents.into_iter().map(VecDeque::from).collect();
        Arc::new(Self {
            primary_turns: Mutex::new(primary.into()),
            subagent_queues: Mutex::new(queues),
            subagent_assigned: Mutex::new(HashMap::new()),
            recorded: Mutex::new(Vec::new()),
            subagent_gate,
        })
    }

    pub(crate) async fn recorded_requests(&self) -> Vec<ProviderStreamRequest> {
        self.recorded.lock().await.clone()
    }
}

impl ProviderStreamTransport for ScriptedTransport {
    fn stream_turn<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            self.recorded.lock().await.push(request.clone());
            if request.is_subagent {
                if let Some(gate) = &self.subagent_gate {
                    gate.wait().await;
                }
                let mut assigned = self.subagent_assigned.lock().await;
                if !assigned.contains_key(&request.run_id) {
                    let next_q = self
                        .subagent_queues
                        .lock()
                        .await
                        .pop_front()
                        .unwrap_or_default();
                    assigned.insert(request.run_id.clone(), next_q);
                }
                let turn = assigned
                    .get_mut(&request.run_id)
                    .and_then(VecDeque::pop_front)
                    .ok_or_else(|| {
                        BistreError::with_detail(DiagnosticKey::InvalidInput, "no_subagent_turn")
                    })?;
                return turn;
            }
            self.primary_turns
                .lock()
                .await
                .pop_front()
                .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "no_turn"))?
        })
    }
}

pub(crate) fn write_sandbox_file(root: &Path, rel: &str, content: &str) -> EvalResult {
    let full = root.join(rel);
    if let Some(parent) = full.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut f = std::fs::File::create(&full)?;
    f.write_all(content.as_bytes())?;
    Ok(())
}

pub(crate) fn write_workspace_files(root: &Path, files: &HashMap<String, String>) -> EvalResult {
    for (rel, content) in files {
        write_sandbox_file(root, rel, content)?;
    }
    Ok(())
}

pub(crate) struct ReplayEngineSpec<'a> {
    pub(crate) clock_ms: i64,
    pub(crate) dialect: ProviderDialect,
    pub(crate) model: &'a str,
    pub(crate) trust: TrustPreset,
    pub(crate) mode: bistre_protocol::ThreadMode,
    pub(crate) with_ws: bool,
}

impl<'a> ReplayEngineSpec<'a> {
    pub(crate) const fn new(clock_ms: i64, model: &'a str) -> Self {
        Self {
            clock_ms,
            dialect: ProviderDialect::OpenAi,
            model,
            trust: TrustPreset::UnchainedSandbox,
            mode: bistre_protocol::ThreadMode::Act,
            with_ws: true,
        }
    }

    pub(crate) const fn with_dialect(mut self, dialect: ProviderDialect) -> Self {
        self.dialect = dialect;
        self
    }

    pub(crate) const fn with_trust(mut self, trust: TrustPreset) -> Self {
        self.trust = trust;
        self
    }

    pub(crate) const fn with_mode(mut self, mode: bistre_protocol::ThreadMode) -> Self {
        self.mode = mode;
        self
    }

    pub(crate) const fn without_ws(mut self) -> Self {
        self.with_ws = false;
        self
    }
}

pub(crate) async fn build_replay_engine<T: ProviderStreamTransport + 'static>(
    data_dir: &Path,
    ws_dir: Option<&Path>,
    transport: Arc<T>,
    spec: &ReplayEngineSpec<'_>,
    vault_key: Option<VaultKey>,
) -> EvalResult<(Arc<InProcessEngine>, String)> {
    let mut builder = InProcessEngine::replay_builder(data_dir)
        .with_transport(transport as Arc<dyn ProviderStreamTransport>)
        .with_clock(Arc::new(ManualClock::new(spec.clock_ms)));
    if let Some(ws) = ws_dir {
        builder = builder.with_workspace(ws);
    }
    if let Some(key) = vault_key {
        builder = builder.with_vault_key(key);
    }
    let engine = builder.build()?;
    let mut settings = engine.storage().load_settings()?;
    settings.trust_preset = spec.trust;
    engine.storage().save_settings(settings)?;

    let provider = engine
        .create_provider(
            "Replay Provider".to_owned(),
            spec.dialect,
            "http://127.0.0.1:1".to_owned(),
            spec.model.to_owned(),
            "test".to_owned(),
            String::new(),
            Some("sk-replay-test".to_owned()),
        )
        .await?;
    let mut settings = engine.storage().load_settings()?;
    settings.active_provider_id.clone_from(&provider.id);
    spec.model.clone_into(&mut settings.active_model_id);
    engine.storage().save_settings(settings)?;
    Ok((engine, provider.id))
}

pub(crate) async fn configure_provider_continuation(
    engine: &InProcessEngine,
    provider_id: &str,
    store_enabled: bool,
    background_long_decode: bool,
    use_stateful_chaining: bool,
) -> EvalResult {
    let mut settings = engine.storage().load_settings()?;
    settings.provider_stateless_default = !store_enabled;
    engine.storage().save_settings(settings)?;
    engine
        .update_provider(
            provider_id.to_owned(),
            ProviderPatch {
                use_server_state_cache: Some(store_enabled),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let adv = serde_json::json!({
        "backgroundLongDecode": background_long_decode,
        "useStatefulChaining": use_stateful_chaining,
        "allowInsecureHttp": true
    })
    .to_string();
    engine
        .storage()
        .set_kv_meta(format!("provider.adv:{provider_id}"), adv)?;
    Ok(())
}

pub(crate) async fn wait_for_run_finished(
    rx: &mut broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> EvalResult<(bool, bool, Vec<EngineEvent>)> {
    let mut seen = Vec::new();
    let res = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            match rx.recv().await {
                Ok(ev) => {
                    let done = match &ev {
                        EngineEvent::RunFinished {
                            thread_id: tid,
                            cancelled,
                            failed,
                            ..
                        } if tid == thread_id => Some((*cancelled, *failed)),
                        _ => None,
                    };
                    seen.push(ev);
                    if let Some((c, f)) = done {
                        return Ok((c, f));
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_)) => {}
                Err(err) => return Err(format!("event bus closed: {err}")),
            }
        }
    })
    .await
    .map_err(|_| "timed out waiting for RunFinished")??;
    Ok((res.0, res.1, seen))
}

pub(crate) fn latest_assistant_text(
    engine: &InProcessEngine,
    thread_id: &str,
) -> EvalResult<String> {
    let nodes = engine.storage().list_nodes(thread_id)?;
    Ok(nodes
        .iter()
        .rev()
        .find(|n| n.role == NodeRole::Assistant)
        .map_or_else(String::new, |n| n.content.clone()))
}

pub(crate) fn latest_primary_run(
    engine: &InProcessEngine,
    thread_id: &str,
) -> EvalResult<bistre_protocol::AgentRunRecord> {
    engine
        .storage()
        .list_agent_runs(Some(thread_id), false, 20)?
        .into_iter()
        .find(|r| r.parent_run_id.is_none())
        .ok_or_else(|| "missing primary agent run".into())
}

pub(crate) struct ReplayEnv {
    pub(crate) _data_dir: tempfile::TempDir,
    pub(crate) ws_dir: Option<tempfile::TempDir>,
    pub(crate) engine: Arc<InProcessEngine>,
    pub(crate) provider_id: String,
    pub(crate) thread_id: String,
    pub(crate) transport: Arc<ScriptedTransport>,
}

impl ReplayEnv {
    pub(crate) async fn open(
        transport: Arc<ScriptedTransport>,
        spec: &ReplayEngineSpec<'_>,
    ) -> EvalResult<Self> {
        let data_dir = tempfile::tempdir()?;
        let ws_dir = if spec.with_ws {
            Some(tempfile::tempdir()?)
        } else {
            None
        };
        let (engine, provider_id) = build_replay_engine(
            data_dir.path(),
            ws_dir.as_ref().map(tempfile::TempDir::path),
            Arc::clone(&transport),
            spec,
            None,
        )
        .await?;
        let thread = engine
            .create_thread(None, "eval".to_owned(), spec.mode, None, None)
            .await?;
        Ok(Self {
            _data_dir: data_dir,
            ws_dir,
            engine,
            provider_id,
            thread_id: thread.id,
            transport,
        })
    }

    pub(crate) fn ws_path(&self) -> EvalResult<&Path> {
        self.ws_dir
            .as_ref()
            .map(tempfile::TempDir::path)
            .ok_or_else(|| "missing workspace dir".into())
    }

    pub(crate) async fn run_prompt(
        &self,
        prompt: String,
    ) -> EvalResult<(bool, bool, Vec<EngineEvent>)> {
        let mut rx = self.engine.subscribe_events();
        self.engine
            .send_and_stream_reply(self.thread_id.clone(), None, prompt)
            .await?;
        wait_for_run_finished(&mut rx, &self.thread_id).await
    }

    pub(crate) fn assistant_text(&self) -> EvalResult<String> {
        latest_assistant_text(&self.engine, &self.thread_id)
    }

    pub(crate) fn primary_run(&self) -> EvalResult<bistre_protocol::AgentRunRecord> {
        latest_primary_run(&self.engine, &self.thread_id)
    }

    pub(crate) async fn shutdown(self) -> EvalResult {
        self.engine.shutdown().await?;
        Ok(())
    }
}

pub(crate) async fn init_git_repo(ws: &Path, file_rel: &str, content: &str) -> EvalResult {
    write_sandbox_file(ws, file_rel, content)?;
    for args in [
        &["init", "-b", "main"][..],
        &["config", "user.name", "Replay Eval"][..],
        &["config", "user.email", "replay@example.test"][..],
        &["add", "."][..],
        &["commit", "-m", "initial"][..],
    ] {
        let mut cmd = bistre_core::process_util::no_window_command("git");
        cmd.args(args).current_dir(ws);
        let out = bistre_core::process_util::run_bounded(cmd, Duration::from_secs(10)).await?;
        if !out.status.success() {
            return Err(format!("git {args:?}: {}", String::from_utf8_lossy(&out.stderr)).into());
        }
    }
    Ok(())
}

pub(crate) fn has_run_status(events: &[EngineEvent], expected: RunStatus) -> bool {
    events.iter().any(|ev| {
        matches!(
            ev,
            EngineEvent::RunStateChanged { run } if run.status == expected
        )
    })
}

/// Spawns a local loopback MCP server that rejects `2026` `server/discover` (HTTP 404)
/// and fails over to `2025-11-25` session negotiation (`initialize`, `tools/list`, `tools/call`).
pub(crate) async fn spawn_mcp_failover_server(
    remote_tool: String,
    result_text: String,
) -> EvalResult<(String, tokio::task::JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let url = format!("http://{addr}/mcp");
    let handle = tokio::spawn(async move {
        for _ in 0..8 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0_u8; 8192];
            let n = sock.read(&mut buf).await.unwrap_or(0);
            let req = String::from_utf8_lossy(buf.get(..n).unwrap_or(&[]));
            let (status, body) = if req.contains("server/discover") {
                ("404 Not Found", r#"{"error":"not_supported"}"#.to_owned())
            } else if req.contains("notifications/initialized") {
                ("202 Accepted", String::new())
            } else if req.contains("\"initialize\"") {
                (
                    "200 OK\r\nMcp-Session-Id: sess-failover-1",
                    r#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#
                        .to_owned(),
                )
            } else if req.contains("\"tools/list\"") {
                (
                    "200 OK",
                    serde_json::json!({
                        "jsonrpc": "2.0",
                        "id": 2,
                        "result": {
                            "tools": [{
                                "name": remote_tool,
                                "description": "Lookup docs via failover transport",
                                "inputSchema": {"type": "object"}
                            }]
                        }
                    })
                    .to_string(),
                )
            } else if req.contains("\"tools/call\"") {
                (
                    "200 OK",
                    serde_json::json!({
                        "jsonrpc": "2.0",
                        "id": 3,
                        "result": {
                            "content": [{"type": "text", "text": result_text}],
                            "isError": false
                        }
                    })
                    .to_string(),
                )
            } else {
                ("200 OK", "{}".to_owned())
            };
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            if sock.write_all(resp.as_bytes()).await.is_err() {
                break;
            }
        }
    });
    Ok((url, handle))
}
