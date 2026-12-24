//! The one table of `EngineClient` methods the daemon answers, and `LocalIpcEngine`, the app's
//! side of that connection (ADR-0003).
//!
//! [`with_engine_rpc_table`] lists every method once. It generates both the daemon's dispatch
//! ([`dispatch_engine_rpc`]) and `LocalIpcEngine`'s `EngineClient` impl, so the compiler refuses
//! a trait method missing from the table, and the daemon answers every method the app can call.
//! Arguments travel as a JSON array in parameter order; byte payloads travel as base64.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use base64::Engine as _;
use bistre_protocol::{
    BackgroundTaskRecord, BistreError, BootSnapshot, DaemonRpcRequest, DiagnosticKey,
    IPC_PROTOCOL_VERSION, PurposeUsage, RestoreDatabaseResult, RpcMutabilityKind, RpcWaitKind,
    SkillStateEntry, SubagentControlRequest, SubagentControlResult, SubagentInspectMode,
    SubagentTranscriptSlice, SyncConfigInput, SyncConfigView, SyncPullResult, SyncPushResult,
    SyncTestResult, ToolApprovalDecision, ToolApprovalResponse, WalletSpendBreakdown,
    WorktreeConflictResult, WorktreePreviewResult, classify_rpc_method, lock_or_recover,
};
use serde::{Serialize, de::DeserializeOwned};

use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    DraftRecord, EngineClient, EngineEvent, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros,
    NodeRecord, NodeRole, PowerGuardStatus, ProjectRecord, ProviderDialect, ProviderModelInfo,
    ProviderPatch, ProviderProfile, RunStepRecord, SearchHit, SearchNodesFilter, SteeringLane,
    SteeringMessage, StorageFileEntry, StorageStats, SystemPowerEvent, ThreadMode,
    ThreadNodeSummary, ThreadPatch, ThreadSummary, TreeOutlineNode, UnreadDoneEntry,
    UpdateCheckResult, broadcast,
    chat_files::ChatFile,
    context_breakdown::{ContextBreakdown, InspectedRequest},
    engine::engine_failover::{FailoverSlot, activate_failover},
    engine_grounding::NodeGrounding,
    goal::ThreadGoal,
    hooks,
    ipc_client::{IPC_REPLY_TIMEOUT, IPC_WORK_REPLY_TIMEOUT},
    ipc_pool::{IpcMuxPool, MuxCallError},
    ipc_relaunch::{
        FailoverHook, FollowConfig, RelaunchCoordinator, SupervisorTimings, follow_events,
        subscribe_events,
    },
    mcp,
    mcp_registry::McpRegistryPage,
    ota_install,
    raw_exchange::RawExchange,
    skills,
};
pub(crate) use bistre_ipc_client::{DaemonRelauncher, SUBSCRIBE_EVENTS};

/// The methods written by hand on both sides, because their bytes travel as base64.
const BYTE_METHODS: [&str; 3] = [
    "synthesize_speech",
    "get_checkpoint_blob",
    "transcribe_dictation_audio",
];

pub(crate) use crate::engine_client::with_engine_rpc_table;

macro_rules! rpc_method_names {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        /// Every method name the daemon answers once (the event stream is [`SUBSCRIBE_EVENTS`]).
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_METHODS: &[&str] = &[
            $(stringify!($name),)*
            BYTE_METHODS[0],
            BYTE_METHODS[1],
            BYTE_METHODS[2],
        ];
        /// Exact `(method, wait, mutability)` metadata generated from `with_engine_rpc_table!`
        /// for parity tests against `bistre_protocol::classify_rpc_method`.
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_CLASSIFICATIONS: &[(&str, bistre_protocol::RpcWaitKind, bistre_protocol::RpcMutabilityKind)] = &[
            $((stringify!($name), bistre_protocol::RpcWaitKind::$wait, bistre_protocol::RpcMutabilityKind::$mutability),)*
            (BYTE_METHODS[0], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
            (BYTE_METHODS[1], bistre_protocol::RpcWaitKind::Reply, bistre_protocol::RpcMutabilityKind::Idempotent),
            (BYTE_METHODS[2], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
        ];
    };
}
with_engine_rpc_table!(rpc_method_names);

pub(crate) fn parse_params<T: DeserializeOwned>(params: serde_json::Value) -> BistreResult<T> {
    serde_json::from_value(params)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params"))
}

fn normalize_legacy_rpc_params(method: &str, mut params: serde_json::Value) -> serde_json::Value {
    if let ("export_thread", serde_json::Value::Array(arr)) = (method, &mut params)
        && arr.len() == 2
    {
        arr.resize(5, serde_json::Value::Null);
    }
    params
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum ScopedApprovalPayload {
    Full(ToolApprovalResponse),
    DecisionOnly(ToolApprovalDecision),
}

pub(crate) fn to_payload<T: Serialize>(value: &T) -> BistreResult<serde_json::Value> {
    serde_json::to_value(value)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_encode"))
}

fn from_base64(raw: &str) -> BistreResult<Vec<u8>> {
    base64::engine::general_purpose::STANDARD
        .decode(raw)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_base64"))
}

fn to_base64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

macro_rules! rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        /// Answers one call by name with the engine's own method. An unknown name is refused
        /// (`unknown_rpc_method`); arguments that do not parse are refused (`rpc_params`).
        pub async fn dispatch_engine_rpc(
            engine: &dyn EngineClient,
            method: &str,
            params: serde_json::Value,
        ) -> BistreResult<serde_json::Value> {
            let params = normalize_legacy_rpc_params(method, params);
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    to_payload(&engine.$name($($arg),*).await?)
                })*
                "synthesize_speech" => {
                    let (provider_id, model_id, text, voice): (String, String, String, Option<String>) =
                        parse_params(params)?;
                    let audio = engine.synthesize_speech(provider_id, model_id, text, voice).await?;
                    to_payload(&to_base64(&audio))
                }
                "get_checkpoint_blob" => {
                    let (checkpoint_id,): (String,) = parse_params(params)?;
                    let blob = engine.get_checkpoint_blob(checkpoint_id).await?;
                    to_payload(&blob.map(|bytes| to_base64(&bytes)))
                }
                "transcribe_dictation_audio" => {
                    let (wav_b64,): (String,) = parse_params(params)?;
                    let wav_bytes = from_base64(&wav_b64)?;
                    to_payload(&engine.transcribe_dictation_audio(wav_bytes).await?)
                }
                "respond_tool_approval_scoped" => {
                    let (thread_id, run_id, call_id, payload): (
                        String,
                        String,
                        String,
                        ScopedApprovalPayload,
                    ) = parse_params(params)?;
                    let response = match payload {
                        ScopedApprovalPayload::Full(r) => {
                            ToolApprovalResponse::new(r.decision, r.feedback, r.save_allowlist)
                        }
                        ScopedApprovalPayload::DecisionOnly(d) => d.into(),
                    };
                    to_payload(
                        &engine
                            .respond_tool_approval(thread_id, run_id, call_id, response)
                            .await?,
                    )
                }
                "apply_subagent_worktree" | "discard_subagent_worktree" | "get_subagent_conflict_diff" => {
                    let (sub_run_id,): (String,) = parse_params(params)?;
                    let action = match method {
                        "apply_subagent_worktree" => "apply",
                        "discard_subagent_worktree" => "discard",
                        _ => "diff",
                    };
                    to_payload(&engine.manage_subagent_worktree(action.to_owned(), Some(sub_run_id)).await?)
                }
                "gc_subagent_worktrees" => {
                    let res = engine.manage_subagent_worktree("gc".to_owned(), None).await?;
                    to_payload(&res.message.parse::<u32>().unwrap_or(0))
                }
                _ => dispatch_sync_rpc(engine, method, params).await,
            }
        }
    };
}
with_engine_rpc_table!(rpc_dispatch);

macro_rules! sync_rpc_dispatch {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        async fn dispatch_sync_rpc(
            engine: &dyn EngineClient,
            method: &str,
            params: serde_json::Value,
        ) -> BistreResult<serde_json::Value> {
            match method {
                $(stringify!($name) => {
                    let ($($arg,)*): ($($ty,)*) = parse_params(params)?;
                    to_payload(&engine.$name($($arg),*).await?)
                })*
                _ => crate::catalog::prompts::dispatch_prompt_rpc(engine, method, params).await,
            }
        }
    };
}
crate::sync::engine_ops::with_sync_rpc_table!(sync_rpc_dispatch);

enum RpcCallError {
    /// Failed before opening the pipe/socket: the daemon never saw the request.
    NotSent(BistreError),
    /// Failed after connecting: the daemon may have started executing the request.
    Transport(BistreError),
    /// The daemon answered with an application error.
    Remote(BistreError),
}

/// The app's engine on desktop when `bistre-daemon` owns the data folder: every call goes to
/// the daemon over the user-only pipe or socket, and its events arrive on one long-lived
/// subscription that replays what was logged while it was away.
pub struct LocalIpcEngine {
    endpoint: String,
    data_dir: Option<std::path::PathBuf>,
    relaunch: Option<DaemonRelauncher>,
    coordinator: Arc<RelaunchCoordinator>,
    pool: IpcMuxPool,
    next_request_id: AtomicU64,
    events_tx: broadcast::Sender<EngineEvent>,
    shutdown_tx: tokio::sync::watch::Sender<bool>,
    follower: std::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    failover: FailoverSlot,
    failover_lock: Arc<tokio::sync::Mutex<()>>,
}

impl std::fmt::Debug for LocalIpcEngine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LocalIpcEngine")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

/// Events buffered for the app's subscribers (the same bound as the in-process engine).
const EVENT_BUFFER: usize = 1024;

impl LocalIpcEngine {
    /// Connects to the daemon at `endpoint` and starts following its events.
    pub async fn connect(
        endpoint: String,
        relaunch: Option<DaemonRelauncher>,
    ) -> BistreResult<Arc<Self>> {
        Self::connect_inner(endpoint, None, relaunch).await
    }

    /// Connects to the daemon with automatic in-process failover under `WriterLock` if the daemon
    /// dies and cannot be restarted.
    pub async fn connect_with_failover(
        endpoint: String,
        data_dir: std::path::PathBuf,
        relaunch: Option<DaemonRelauncher>,
    ) -> BistreResult<Arc<Self>> {
        Self::connect_inner(endpoint, Some(data_dir), relaunch).await
    }

    async fn connect_inner(
        endpoint: String,
        data_dir: Option<std::path::PathBuf>,
        relaunch: Option<DaemonRelauncher>,
    ) -> BistreResult<Arc<Self>> {
        let (events_tx, _) = broadcast::channel(EVENT_BUFFER);
        let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
        // The first subscription must succeed: it is also what keeps the daemon attached.
        let stream = subscribe_events(&endpoint, None).await?;
        let failover: FailoverSlot = Arc::new(tokio::sync::RwLock::new(None));
        let failover_lock = Arc::new(tokio::sync::Mutex::new(()));
        let coordinator = Arc::new(RelaunchCoordinator::default());
        let engine = Arc::new(Self {
            endpoint: endpoint.clone(),
            data_dir: data_dir.clone(),
            relaunch: relaunch.clone(),
            coordinator: Arc::clone(&coordinator),
            pool: IpcMuxPool::new(endpoint.clone()),
            next_request_id: AtomicU64::new(1),
            events_tx: events_tx.clone(),
            shutdown_tx,
            follower: std::sync::Mutex::new(None),
            failover: Arc::clone(&failover),
            failover_lock: Arc::clone(&failover_lock),
        });
        let on_failover: Option<FailoverHook> = data_dir.clone().map(|dir| {
            let slot = Arc::clone(&failover);
            let lock = Arc::clone(&failover_lock);
            let tx = events_tx.clone();
            Arc::new(move || {
                let dir = dir.clone();
                let slot = Arc::clone(&slot);
                let lock = Arc::clone(&lock);
                let tx = tx.clone();
                Box::pin(async move {
                    let active = slot.read().await.is_some();
                    active || activate_failover(&dir, &slot, &lock, &tx).await.is_some()
                }) as std::pin::Pin<Box<dyn Future<Output = bool> + Send>>
            }) as FailoverHook
        });
        let follower = tokio::spawn(follow_events(
            stream,
            FollowConfig {
                endpoint,
                data_dir,
                tx: events_tx,
                sequenced_tx: None,
                relaunch,
                coordinator,
                on_failover,
                shutdown_rx,
                reconnect_wake: None,
                timings: SupervisorTimings::default(),
            },
        ));
        *lock_or_recover(&engine.follower, "ipc_follower") = Some(follower);
        Ok(engine)
    }

    async fn fallback_engine(&self) -> Option<Arc<crate::InProcessEngine>> {
        self.failover
            .read()
            .await
            .as_ref()
            .map(|(e, _)| Arc::clone(e))
    }

    async fn try_failover(&self) -> Option<Arc<crate::InProcessEngine>> {
        let dir = self.data_dir.as_deref()?;
        activate_failover(dir, &self.failover, &self.failover_lock, &self.events_tx).await
    }

    async fn call_rpc<P: Serialize, R: DeserializeOwned>(
        &self,
        method: &str,
        wait: RpcWaitKind,
        params: &P,
    ) -> Result<R, RpcCallError> {
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let request = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            method: method.to_owned(),
            params: to_payload(params).map_err(RpcCallError::Remote)?,
        };
        let limit = match wait {
            RpcWaitKind::Reply => IPC_REPLY_TIMEOUT,
            RpcWaitKind::Work => IPC_WORK_REPLY_TIMEOUT,
        };
        let response = self
            .pool
            .call(
                request,
                limit,
                &self.coordinator,
                self.data_dir.as_deref(),
                self.relaunch.as_ref(),
            )
            .await
            .map_err(|err| match err {
                MuxCallError::NotSent(e) => RpcCallError::NotSent(e),
                MuxCallError::Transport(e) => RpcCallError::Transport(e),
            })?;
        if let Some(err) = response.error {
            return Err(RpcCallError::Remote(err));
        }
        serde_json::from_value(response.payload)
            .map_err(|_| RpcCallError::Remote(crate::tool_spill::err_internal("rpc_decode")))
    }

    async fn call_rpc_or_failover<P: Serialize + Sync, W: DeserializeOwned>(
        &self,
        method: &str,
        params: &P,
    ) -> BistreResult<Result<W, Arc<crate::InProcessEngine>>> {
        if let Some(local) = self.fallback_engine().await {
            return Ok(Err(local));
        }
        let (wait, mutability) = classify_rpc_method(method);
        match self.call_rpc(method, wait, params).await {
            Ok(wire) => Ok(Ok(wire)),
            Err(RpcCallError::NotSent(err)) => self.try_failover().await.map(Err).ok_or(err),
            // Strict `D5-6`: NEVER auto-replay mutating RPCs after transport drop.
            Err(RpcCallError::Transport(err)) if mutability == RpcMutabilityKind::Idempotent => {
                self.try_failover().await.map(Err).ok_or(err)
            }
            Err(RpcCallError::Transport(_)) => Err(BistreError::with_detail(
                DiagnosticKey::RunInterrupted,
                "ipc_mutating_rpc_interrupted",
            )),
            Err(RpcCallError::Remote(err)) => Err(err),
        }
    }

    fn stop_following(&self) {
        if self.shutdown_tx.send(true).is_err() {
            tracing::debug!("IPC engine shutdown receiver already closed");
        }
        self.pool.close_now();
        if let Some(task) = lock_or_recover(&self.follower, "ipc_follower").take() {
            task.abort();
        }
    }
}

impl Drop for LocalIpcEngine {
    fn drop(&mut self) {
        self.stop_following();
    }
}

macro_rules! rpc_client_methods {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>> {
            Box::pin(async move {
                let params = ($($arg,)*);
                match self.call_rpc_or_failover(stringify!($name), &params).await? {
                    Ok(res) => Ok(res),
                    Err(local) => {
                        let ($($arg,)*) = params;
                        local.$name($($arg),*).await
                    }
                }
            })
        })*
    };
}

impl crate::sync::engine_ops::EngineSyncClient for LocalIpcEngine {
    crate::sync::engine_ops::with_sync_rpc_table!(rpc_client_methods);
}

impl crate::catalog::prompts::EnginePromptClient for LocalIpcEngine {
    crate::catalog::prompts::with_prompt_rpc_table!(rpc_client_methods);
}

impl crate::tools::engine_ops::EngineRewindClient for LocalIpcEngine {
    crate::tools::engine_ops::with_rewind_rpc_table!(rpc_client_methods);
}

impl EngineClient for LocalIpcEngine {
    with_engine_rpc_table!(rpc_client_methods);

    fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>> {
        Box::pin(async move {
            let params = (provider_id, model_id, text, voice);
            match self
                .call_rpc_or_failover::<_, String>(BYTE_METHODS[0], &params)
                .await?
            {
                Ok(audio) => from_base64(&audio),
                Err(local) => {
                    let (provider_id, model_id, text, voice) = params;
                    local
                        .synthesize_speech(provider_id, model_id, text, voice)
                        .await
                }
            }
        })
    }

    fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        Box::pin(async move {
            let params = (checkpoint_id,);
            match self
                .call_rpc_or_failover::<_, Option<String>>(BYTE_METHODS[1], &params)
                .await?
            {
                Ok(encoded) => encoded.map(|raw| from_base64(&raw)).transpose(),
                Err(local) => local.get_checkpoint_blob(params.0).await,
            }
        })
    }

    fn transcribe_dictation_audio(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            match self
                .call_rpc_or_failover(BYTE_METHODS[2], &(to_base64(&wav_bytes),))
                .await?
            {
                Ok(text) => Ok(text),
                Err(local) => local.transcribe_dictation_audio(wav_bytes).await,
            }
        })
    }

    fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        self.events_tx.subscribe()
    }

    /// The app is leaving: end the event subscription so the daemon knows it was left alone.
    /// If the engine failed over in-process, shut it down and release its writer lock.
    fn shutdown(&self) -> BoxFuture<'_, BistreResult<()>> {
        self.stop_following();
        let failover = Arc::clone(&self.failover);
        Box::pin(async move {
            if let Some((local, _lock)) = failover.write().await.take() {
                return local.shutdown().await;
            }
            Ok(())
        })
    }
}
