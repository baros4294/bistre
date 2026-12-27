//! Desktop `LocalIpcEngine` client implementation over local IPC (`bistre-ipc-client`).

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use bistre_ipc_client::DaemonRelauncher;
use bistre_protocol::{
    BackgroundTaskRecord, BistreError, BootSnapshot, DaemonRpcRequest, DiagnosticKey,
    IPC_PROTOCOL_VERSION, PurposeUsage, RpcMutabilityKind, RpcWaitKind, SkillStateEntry,
    SubagentControlRequest, SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice,
    ToolApprovalResponse, WalletSpendBreakdown, classify_rpc_method, lock_or_recover,
};
use serde::{Serialize, de::DeserializeOwned};

use super::{BYTE_METHODS, to_payload, with_engine_rpc_table};
use crate::tool_spill::err_internal;
use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    DraftRecord, EngineClient, EngineEvent, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros,
    NodeRecord, NodeRole, PowerGuardStatus, ProviderDialect, ProviderModelInfo, ProviderPatch,
    ProviderProfile, RunStepRecord, SearchHit, SearchNodesFilter, SteeringLane, SteeringMessage,
    StorageFileEntry, StorageStats, SystemPowerEvent, ThreadMode, ThreadNodeSummary, ThreadPatch,
    ThreadSummary, TreeOutlineNode, UnreadDoneEntry, UpdateCheckResult, broadcast,
    chat_files::ChatFile,
    context_breakdown::{ContextBreakdown, InspectedRequest},
    context_prune::PruneThreadContextResult,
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
    raw_exchange::RawExchange,
    skills,
};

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
            failover: Arc::new(tokio::sync::RwLock::new(None)),
            failover_lock: Arc::new(tokio::sync::Mutex::new(())),
        });
        let on_failover: Option<FailoverHook> = data_dir.is_some().then(|| {
            let weak = Arc::downgrade(&engine);
            Arc::new(move || {
                let weak = weak.clone();
                Box::pin(async move {
                    let Some(eng) = weak.upgrade() else {
                        return false;
                    };
                    eng.failover_or_activate().await.is_some()
                }) as std::pin::Pin<Box<dyn Future<Output = bool> + Send>>
            }) as FailoverHook
        });
        let follower = crate::task_spawn::spawn_erased(follow_events(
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

    async fn failover_or_activate(&self) -> Option<Arc<crate::InProcessEngine>> {
        let dir = self.data_dir.as_deref()?;
        activate_failover(dir, &self.failover, &self.failover_lock, &self.events_tx).await
    }

    async fn send_rpc_response<P: Serialize>(
        &self,
        method: &str,
        wait: RpcWaitKind,
        params: &P,
        binary_body: Option<&[u8]>,
    ) -> Result<bistre_protocol::DaemonRpcResponse, RpcCallError> {
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let raw_params = to_payload(params).map_err(RpcCallError::Remote)?;
        let limit = match wait {
            RpcWaitKind::Reply => IPC_REPLY_TIMEOUT,
            RpcWaitKind::Work => IPC_WORK_REPLY_TIMEOUT,
        };
        let call_res = if let Some(body) = binary_body {
            self.pool
                .call_raw_bin(
                    request_id,
                    method,
                    raw_params.get(),
                    body,
                    limit,
                    &self.coordinator,
                    self.data_dir.as_deref(),
                    self.relaunch.as_ref(),
                )
                .await
        } else {
            let request = DaemonRpcRequest {
                protocol_version: IPC_PROTOCOL_VERSION,
                request_id,
                method: method.to_owned(),
                params: raw_params,
                binary_body: None,
            };
            self.pool
                .call(
                    request,
                    limit,
                    &self.coordinator,
                    self.data_dir.as_deref(),
                    self.relaunch.as_ref(),
                )
                .await
        };
        let response = call_res.map_err(|err| match err {
            MuxCallError::NotSent(e) => RpcCallError::NotSent(e),
            MuxCallError::Transport(e) => RpcCallError::Transport(e),
        })?;
        if let Some(err) = response.error {
            return Err(RpcCallError::Remote(err));
        }
        Ok(response)
    }

    async fn call_rpc_with_decoder<P: Serialize + Sync, W>(
        &self,
        method: &str,
        params: &P,
        binary_body: Option<&[u8]>,
        decode: fn(bistre_protocol::DaemonRpcResponse) -> Result<W, RpcCallError>,
    ) -> BistreResult<Result<W, Arc<crate::InProcessEngine>>> {
        if let Some((local, _)) = self.failover.read().await.as_ref() {
            return Ok(Err(Arc::clone(local)));
        }
        let (wait, mutability) = classify_rpc_method(method);
        match self
            .send_rpc_response(method, wait, params, binary_body)
            .await
            .and_then(decode)
        {
            Ok(wire) => Ok(Ok(wire)),
            Err(RpcCallError::NotSent(err)) => {
                self.failover_or_activate().await.map(Err).ok_or(err)
            }
            // Strict `D5-6`: NEVER auto-replay mutating RPCs after transport drop.
            Err(RpcCallError::Transport(err)) if mutability == RpcMutabilityKind::Idempotent => {
                self.failover_or_activate().await.map(Err).ok_or(err)
            }
            Err(RpcCallError::Transport(_)) => Err(BistreError::with_detail(
                DiagnosticKey::RunInterrupted,
                "ipc_mutating_rpc_interrupted",
            )),
            Err(RpcCallError::Remote(err)) => Err(err),
        }
    }

    async fn call_rpc_or_failover<P: Serialize + Sync, W: DeserializeOwned + 'static>(
        &self,
        method: &str,
        params: &P,
    ) -> BistreResult<Result<W, Arc<crate::InProcessEngine>>> {
        self.call_rpc_with_binary_or_failover(method, params, None)
            .await
    }

    async fn call_bin_rpc_or_failover<P: Serialize + Sync, W: 'static>(
        &self,
        method: &str,
        params: &P,
    ) -> BistreResult<Result<W, Arc<crate::InProcessEngine>>> {
        self.call_rpc_with_decoder(method, params, None, decode_binary_response)
            .await
    }

    async fn call_rpc_with_binary_or_failover<
        P: Serialize + Sync,
        W: DeserializeOwned + 'static,
    >(
        &self,
        method: &str,
        params: &P,
        binary_body: Option<&[u8]>,
    ) -> BistreResult<Result<W, Arc<crate::InProcessEngine>>> {
        self.call_rpc_with_decoder(method, params, binary_body, decode_json_or_binary_response)
            .await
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

fn decode_binary_response<W: 'static>(
    response: bistre_protocol::DaemonRpcResponse,
) -> Result<W, RpcCallError> {
    let binary = response
        .binary_payload
        .ok_or_else(|| RpcCallError::Remote(err_internal("rpc_bin_required")))?;
    decode_binary_rpc_payload(binary)
}

fn decode_json_or_binary_response<W: DeserializeOwned + 'static>(
    response: bistre_protocol::DaemonRpcResponse,
) -> Result<W, RpcCallError> {
    if let Some(binary) = response.binary_payload {
        return decode_binary_rpc_payload(binary);
    }
    serde_json::from_str(response.payload.get())
        .map_err(|_| RpcCallError::Remote(err_internal("rpc_decode")))
}

impl Drop for LocalIpcEngine {
    fn drop(&mut self) {
        self.stop_following();
    }
}

macro_rules! call_rpc_by_wire {
    (Bin, $self:expr, $method:expr, $params:expr) => {
        $self.call_bin_rpc_or_failover($method, $params).await
    };
    (BinExtra, $self:expr, $method:expr, $params:expr) => {
        $self.call_rpc_or_failover($method, $params).await
    };
    (Json, $self:expr, $method:expr, $params:expr) => {
        $self.call_rpc_or_failover($method, $params).await
    };
}

macro_rules! rpc_client_methods {
    ($($wait:ident $mutability:ident $wire:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        $(fn $name(&self, $($arg: $ty),*) -> BoxFuture<'_, BistreResult<$ret>> {
            Box::pin(async move {
                match call_rpc_by_wire!($wire, self, stringify!($name), &($(&$arg,)*))? {
                    Ok(res) => Ok(res),
                    Err(local) => local.$name($($arg),*).await,
                }
            })
        })*
    };
}

impl crate::tools::engine_ops::EngineRewindClient for LocalIpcEngine {
    crate::tools::engine_ops::with_rewind_rpc_table!(rpc_client_methods);
}

impl crate::catalog::settings_projection::EngineSettingsClient for LocalIpcEngine {
    crate::catalog::settings_projection::with_settings_rpc_table!(rpc_client_methods);
}

impl crate::engine::render_projection::EngineRenderClient for LocalIpcEngine {
    crate::engine::render_projection::with_render_rpc_table!(rpc_client_methods);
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
            match self
                .call_rpc_or_failover::<_, Vec<u8>>(
                    BYTE_METHODS[0],
                    &(&provider_id, &model_id, &text, &voice),
                )
                .await?
            {
                Ok(audio) => Ok(audio),
                Err(local) => {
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
            match self
                .call_rpc_or_failover::<_, Option<Vec<u8>>>(BYTE_METHODS[1], &(&checkpoint_id,))
                .await?
            {
                Ok(blob) => Ok(blob),
                Err(local) => local.get_checkpoint_blob(checkpoint_id).await,
            }
        })
    }

    fn transcribe_dictation_audio(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            match self
                .call_rpc_with_binary_or_failover(BYTE_METHODS[2], &(), Some(wav_bytes.as_slice()))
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

fn decode_binary_rpc_payload<R: 'static>(
    binary: bistre_protocol::BinaryRpcPayload,
) -> Result<R, RpcCallError> {
    let boxed = decode_binary_rpc_any(binary)?;
    boxed
        .downcast::<R>()
        .map(|val| *val)
        .map_err(|_| RpcCallError::Remote(err_internal("rpc_decode")))
}

fn decode_binary_rpc_any(
    binary: bistre_protocol::BinaryRpcPayload,
) -> Result<Box<dyn std::any::Any>, RpcCallError> {
    use bistre_protocol::BinaryRpcPayload as P;
    let err = |_| RpcCallError::Remote(err_internal("rpc_decode"));
    Ok(match binary {
        P::ProjectedNodesBytes(b) => Box::new(
            bistre_protocol::decode_projected_nodes(&b)
                .map_err(err)?
                .into_iter()
                .map(bistre_protocol::ProjectedNodeRecord::into_node_record)
                .collect::<Vec<NodeRecord>>(),
        ),
        P::ThreadsBytes(b) => Box::new(bistre_protocol::decode_thread_summaries(&b).map_err(err)?),
        P::TreeOutlineBytes(b) => Box::new(bistre_protocol::decode_tree_outline(&b).map_err(err)?),
        P::RenderProjectionBytes(b) => {
            Box::new(bistre_protocol::decode_render_projection(&b).map_err(err)?)
        }
        P::SettingsProjectionBytes(b) => {
            Box::new(bistre_protocol::decode_settings_projection(&b).map_err(err)?)
        }
        P::SettingMutationResultBytes(b) => {
            Box::new(bistre_protocol::decode_setting_mutation_result(&b).map_err(err)?)
        }
        P::BootSnapshotBytes(b) => Box::new(
            bistre_protocol::decode_boot_snapshot_ui(&b)
                .map_err(err)?
                .into_boot_snapshot(),
        ),
        P::ThreadSnapshotBytes(b) => Box::new(
            bistre_protocol::decode_thread_snapshot_ui(&b)
                .map_err(err)?
                .into_thread_snapshot(),
        ),
        P::UnfoldBranchBytes(b) => {
            Box::new(bistre_protocol::decode_unfold_branch_response(&b).map_err(err)?)
        }
        other => decode_binary_record_any(other)?,
    })
}

fn decode_binary_record_any(
    binary: bistre_protocol::BinaryRpcPayload,
) -> Result<Box<dyn std::any::Any>, RpcCallError> {
    use bistre_protocol::BinaryRpcPayload as P;
    let err = |_| RpcCallError::Remote(err_internal("rpc_decode"));
    Ok(match binary {
        P::HealthBytes(b) => Box::new(bistre_protocol::decode_health(&b).map_err(err)?),
        P::SettingsBytes(b) => Box::new(bistre_protocol::decode_settings(&b).map_err(err)?),
        P::ProvidersBytes(b) => Box::new(
            bistre_protocol::decode_projected_providers(&b)
                .map_err(err)?
                .into_iter()
                .map(bistre_protocol::ProjectedProviderProfile::into_provider_profile)
                .collect::<Vec<ProviderProfile>>(),
        ),
        P::ProviderBytes(b) => Box::new(
            bistre_protocol::decode_projected_provider(&b)
                .map_err(err)?
                .into_provider_profile(),
        ),
        P::AssistantsBytes(b) => Box::new(bistre_protocol::decode_assistants(&b).map_err(err)?),
        P::AssistantBytes(b) => Box::new(bistre_protocol::decode_assistant(&b).map_err(err)?),
        P::ThreadBytes(b) => Box::new(bistre_protocol::decode_thread_summary(&b).map_err(err)?),
        P::ProjectedNodeBytes(b) => Box::new(
            bistre_protocol::decode_projected_node(&b)
                .map_err(err)?
                .into_node_record(),
        ),
        P::SteeringMessagesBytes(b) => {
            Box::new(bistre_protocol::decode_steering_messages(&b).map_err(err)?)
        }
        P::SteeringMessageBytes(b) => {
            Box::new(bistre_protocol::decode_steering_message(&b).map_err(err)?)
        }
        P::OptSteeringMessageBytes(b) => {
            Box::new(bistre_protocol::decode_opt_steering_message(&b).map_err(err)?)
        }
        P::CheckpointsBytes(b) => Box::new(bistre_protocol::decode_checkpoints(&b).map_err(err)?),
        P::TodosBytes(b) => Box::new(bistre_protocol::decode_todos(&b).map_err(err)?),
        P::BackgroundTasksBytes(b) => {
            Box::new(bistre_protocol::decode_background_tasks(&b).map_err(err)?)
        }
        P::OptBackgroundTaskBytes(b) => {
            Box::new(bistre_protocol::decode_opt_background_task(&b).map_err(err)?)
        }
        P::OptGoalBytes(b) => Box::new(bistre_protocol::decode_opt_goal(&b).map_err(err)?),
        P::DefaultModelsBytes(b) => {
            Box::new(bistre_protocol::decode_default_models(&b).map_err(err)?)
        }
        P::ThreadNodeSummaryBytes(b) => {
            Box::new(bistre_protocol::decode_thread_node_summary(&b).map_err(err)?)
        }
        P::RawBytes(b) => Box::new(b),
        P::OptRawBytes(b) => Box::new(bistre_protocol::decode_opt_raw_bytes(&b).map_err(err)?),
        _ => return Err(RpcCallError::Remote(err_internal("rpc_decode"))),
    })
}
