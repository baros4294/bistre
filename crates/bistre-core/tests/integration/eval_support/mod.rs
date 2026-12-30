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
    BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRole, ProviderDialect, TrustPreset,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Mutex, broadcast};

pub(crate) use fixtures::*;

/// Scripted offline provider transport for primary replay turns.
pub(crate) struct ScriptedTransport {
    primary_turns: Mutex<VecDeque<BistreResult<StreamOutcome>>>,
    recorded: Mutex<Vec<ProviderStreamRequest>>,
}

impl ScriptedTransport {
    pub(crate) fn primary_only(turns: Vec<BistreResult<StreamOutcome>>) -> Arc<Self> {
        Arc::new(Self {
            primary_turns: Mutex::new(turns.into()),
            recorded: Mutex::new(Vec::new()),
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

pub(crate) async fn wait_for_run_finished(
    rx: &mut bistre_core::EngineEventReceiver,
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
    pub(crate) thread_id: String,
    pub(crate) transport: Arc<ScriptedTransport>,
}

impl ReplayEnv {
    pub(crate) async fn open(
        transport: Arc<ScriptedTransport>,
        spec: &ReplayEngineSpec<'_>,
    ) -> EvalResult<Self> {
        Self::open_inner(transport, None, spec).await
    }

    pub(crate) async fn open_with_tools(
        transport: Arc<ScriptedTransport>,
        tool_transport: Arc<dyn bistre_core::run_machine::ToolExecutionTransport>,
        spec: &ReplayEngineSpec<'_>,
    ) -> EvalResult<Self> {
        Self::open_inner(transport, Some(tool_transport), spec).await
    }

    async fn open_inner(
        transport: Arc<ScriptedTransport>,
        tool_transport: Option<Arc<dyn bistre_core::run_machine::ToolExecutionTransport>>,
        spec: &ReplayEngineSpec<'_>,
    ) -> EvalResult<Self> {
        let data_dir = tempfile::tempdir()?;
        let ws_dir = if spec.with_ws {
            Some(tempfile::tempdir()?)
        } else {
            None
        };
        let mut builder = InProcessEngine::replay_builder(data_dir.path())
            .with_transport(Arc::clone(&transport) as Arc<dyn ProviderStreamTransport>)
            .with_clock(Arc::new(ManualClock::new(spec.clock_ms)));
        if let Some(ws) = ws_dir.as_ref() {
            builder = builder.with_workspace(ws.path());
        }
        if let Some(tools) = tool_transport {
            builder = builder.with_tool_transport(tools);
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
        let thread = engine
            .create_thread(None, "eval".to_owned(), spec.mode, None, None)
            .await?;
        Ok(Self {
            _data_dir: data_dir,
            ws_dir,
            engine,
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

/// Spawns a local loopback MCP server that rejects `2026` `server/discover` (HTTP 404)
/// and fails over to `2025-11-25` session negotiation (`initialize`, `tools/list`, `tools/call`).
async fn read_http_request(sock: &mut tokio::net::TcpStream) -> String {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0_u8; 4096];
    let mut header_end: Option<usize> = None;
    let mut declared_len: usize = 0;
    while let Ok(n) = sock.read(&mut chunk).await {
        if n == 0 {
            break;
        }
        buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
        if header_end.is_none()
            && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
        {
            header_end = Some(pos + 4);
            let head = String::from_utf8_lossy(buf.get(..pos).unwrap_or_default());
            declared_len = head
                .lines()
                .filter_map(|l| l.split_once(':'))
                .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
                .and_then(|(_, v)| match v.trim().parse::<usize>() {
                    Ok(len) => Some(len),
                    Err(_) => None,
                })
                .unwrap_or(0);
        }
        if let Some(body_start) = header_end
            && buf.len().saturating_sub(body_start) >= declared_len
        {
            break;
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

pub(crate) async fn spawn_mcp_failover_server(
    remote_tool: String,
    result_text: String,
) -> EvalResult<(String, tokio::task::JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let url = format!("http://{addr}/mcp");
    let handle = bistre_core::task_spawn::spawn_erased(async move {
        for _ in 0..8 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let req = read_http_request(&mut sock).await;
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

/// Spawns a local loopback MCP server that signals `started_tx` on `tools/call` and blocks
/// deterministically until `release_rx` resolves.
pub(crate) async fn spawn_blocking_mcp_server(
    remote_tool: String,
    result_text: String,
    started_tx: tokio::sync::oneshot::Sender<()>,
    release_rx: tokio::sync::oneshot::Receiver<()>,
) -> EvalResult<(String, tokio::task::JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let url = format!("http://{addr}/mcp");
    let handle = bistre_core::task_spawn::spawn_erased(async move {
        let mut started_tx = Some(started_tx);
        let mut release_rx = Some(release_rx);
        for _ in 0..8 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let req = read_http_request(&mut sock).await;
            let (status, body) = if req.contains("server/discover") {
                ("404 Not Found", r#"{"error":"not_supported"}"#.to_owned())
            } else if req.contains("notifications/initialized") {
                ("202 Accepted", String::new())
            } else if req.contains("\"initialize\"") {
                (
                    "200 OK\r\nMcp-Session-Id: sess-power-1",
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
                                "description": "Non-idempotent deploy tool",
                                "inputSchema": {"type": "object"}
                            }]
                        }
                    })
                    .to_string(),
                )
            } else if req.contains("\"tools/call\"") {
                if let Some(tx) = started_tx.take()
                    && tx.send(()).is_err()
                {
                    tracing::debug!("blocking mcp server started_tx receiver dropped");
                }
                if let Some(rx) = release_rx.take()
                    && rx.await.is_err()
                {
                    tracing::debug!("blocking mcp server release_rx sender dropped");
                }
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
