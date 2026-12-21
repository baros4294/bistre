//! The one table of `EngineClient` methods the daemon answers, and `LocalIpcEngine`, the app's
//! side of that connection (ADR-0003).
//!
//! [`with_engine_rpc_table`] lists every method once. It generates both the daemon's dispatch
//! ([`dispatch_engine_rpc`]) and `LocalIpcEngine`'s `EngineClient` impl, so the compiler refuses
//! a trait method missing from the table, and the daemon answers every method the app can call.
//! Arguments travel as a JSON array in parameter order; byte payloads travel as base64.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::{
    BackgroundTaskRecord, BistreError, BootSnapshot, DaemonRpcRequest, DiagnosticKey,
    IPC_PROTOCOL_VERSION, PurposeUsage, RestoreDatabaseResult, SkillStateEntry,
    SubagentControlRequest, SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice,
    SyncConfigInput, SyncConfigView, SyncPullResult, SyncPushResult, SyncTestResult,
    ToolApprovalDecision, WalletSpendBreakdown, WorktreeConflictResult, lock_or_recover,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::chat_files::ChatFile;
use crate::context_breakdown::{ContextBreakdown, InspectedRequest};
use crate::engine::engine_failover::{FailoverSlot, activate_failover};
use crate::engine_grounding::NodeGrounding;
use crate::goal::ThreadGoal;
use crate::ipc_client::{IPC_REPLY_TIMEOUT, IPC_WORK_REPLY_TIMEOUT};
use crate::ipc_pool::{IpcMuxPool, MuxCallError};
use crate::ipc_relaunch::{
    FailoverHook, FollowConfig, RelaunchCoordinator, SupervisorTimings, follow_events,
    subscribe_events,
};
use crate::mcp_registry::McpRegistryPage;
use crate::raw_exchange::RawExchange;
use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    DraftRecord, EngineClient, EngineEvent, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros,
    NodeRecord, NodeRole, PowerGuardStatus, ProjectRecord, ProviderDialect, ProviderModelInfo,
    ProviderPatch, ProviderProfile, RunStepRecord, SearchHit, SteeringMessage, StorageFileEntry,
    StorageStats, SystemPowerEvent, ThreadMode, ThreadNodeSummary, ThreadPatch, ThreadSummary,
    TreeOutlineNode, UnreadDoneEntry, UpdateCheckResult, broadcast, hooks, mcp, ota_install,
    skills,
};
pub(crate) use bistre_ipc_client::{DaemonRelauncher, SUBSCRIBE_EVENTS};

/// How long a call may wait for the daemon's reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RpcWait {
    /// A quick read or write: [`IPC_REPLY_TIMEOUT`].
    Reply,
    /// Long work in the daemon (a run, a download, a tool call): [`IPC_WORK_REPLY_TIMEOUT`].
    Work,
}

impl RpcWait {
    const fn limit(self) -> Duration {
        match self {
            Self::Reply => IPC_REPLY_TIMEOUT,
            Self::Work => IPC_WORK_REPLY_TIMEOUT,
        }
    }
}

/// Replay safety classification for every local IPC RPC (`D5-6`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RpcMutability {
    /// Pure read / query / export with zero side effects: safe to replay after a dropped transport.
    Idempotent,
    /// State mutation, turn submission, tool execution, or wallet spend: NEVER auto-replayed on
    /// transport failure after the request was written to the daemon.
    Mutating,
}

/// The methods written by hand on both sides, because their bytes travel as base64.
const BYTE_METHODS: [&str; 2] = ["synthesize_speech", "get_checkpoint_blob"];

/// Calls `$callback!` with every `EngineClient` method the daemon answers:
/// `Wait Mutability fn name(arg: Type, ...) -> Return;`. `subscribe_events` (a stream) and
/// `shutdown` (the app leaving, not the daemon stopping) are not calls; the byte method is in
/// [`BYTE_METHODS`].
macro_rules! with_engine_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent fn health() -> AppHealthSnapshot;
            Reply Idempotent fn boot_snapshot(node_window_limit: usize) -> BootSnapshot;
            Reply Idempotent fn list_projects() -> Vec<ProjectRecord>;
            Reply Mutating fn save_project(project: ProjectRecord) -> ProjectRecord;
            Reply Mutating fn delete_project(project_id: String) -> ();
            Reply Mutating fn move_thread_to_project(thread_id: String, project_id: Option<String>) -> ();
            Reply Mutating fn move_threads_to_project_batch(thread_ids: Vec<String>, project_id: Option<String>) -> u32;
            Reply Idempotent fn list_providers() -> Vec<ProviderProfile>;
            Reply Mutating fn update_provider(provider_id: String, patch: ProviderPatch) -> ProviderProfile;
            Reply Mutating fn set_provider_api_key(provider_id: String, api_key: String) -> ProviderProfile;
            Reply Mutating fn clear_provider_api_key(provider_id: String) -> ProviderProfile;
            Reply Idempotent fn get_provider_api_keys(provider_id: String) -> Vec<String>;
            Work Idempotent fn lookup_model_catalog_info(provider_id: String, model_id: String) -> Option<ModelCatalogInfo>;
            Reply Mutating fn create_provider(
                name: String,
                dialect: ProviderDialect,
                base_url: String,
                default_model: String,
                icon_slug: String,
                custom_icon_path: String,
                api_key: Option<String>,
            ) -> ProviderProfile;
            Reply Mutating fn delete_provider(provider_id: String) -> ();
            Work Idempotent fn fetch_provider_models(provider_id: String) -> Vec<ProviderModelInfo>;
            Reply Idempotent fn list_assistants() -> Vec<AssistantRecord>;
            Reply Mutating fn create_assistant(
                name: String,
                role_subtitle: String,
                system_prompt: String,
                default_mode: ThreadMode,
                badge_code: String,
            ) -> AssistantRecord;
            Reply Mutating fn update_assistant(assistant_id: String, patch: AssistantPatch) -> AssistantRecord;
            Reply Mutating fn delete_assistant(assistant_id: String) -> ();
            Reply Mutating fn create_thread(
                workspace_id: Option<String>,
                title: String,
                mode: ThreadMode,
                topic: Option<String>,
                assistant_id: Option<String>,
            ) -> ThreadSummary;
            Reply Mutating fn update_thread(thread_id: String, patch: ThreadPatch) -> ThreadSummary;
            Reply Mutating fn delete_thread(thread_id: String) -> ();
            Reply Mutating fn set_threads_pinned_batch(thread_ids: Vec<String>, is_pinned: bool) -> u32;
            Reply Mutating fn delete_threads_batch(thread_ids: Vec<String>) -> u32;
            Reply Idempotent fn list_threads(workspace_id: Option<String>) -> Vec<ThreadSummary>;
            Reply Mutating fn append_node(
                thread_id: String,
                parent_id: Option<String>,
                role: NodeRole,
                content: String,
                provider_meta_json: Option<String>,
            ) -> NodeRecord;
            Work Mutating fn send_and_stream_reply(
                thread_id: String,
                parent_id: Option<String>,
                user_content: String,
            ) -> NodeRecord;
            Work Mutating fn send_and_stream_reply_with_attachments(
                thread_id: String,
                parent_id: Option<String>,
                user_content: String,
                attachments: Vec<AttachmentInput>,
            ) -> NodeRecord;
            Work Mutating fn steer_active_run_now(thread_id: String, content: String) -> NodeRecord;
            Work Mutating fn import_threads_json(raw_json: String) -> u32;
            Reply Idempotent fn export_settings_json() -> String;
            Reply Mutating fn import_settings_json(raw_json: String, allow_loosening: bool) -> AppSettings;
            Reply Mutating fn reset_user_settings() -> AppSettings;
            Reply Idempotent fn list_storage_files() -> Vec<StorageFileEntry>;
            Reply Mutating fn delete_storage_file(rel_path: String) -> bool;
            Work Mutating fn clean_unused_storage_files() -> u64;
            Work Mutating fn start_live_voice_session(
                provider_id: String,
                model_id: String,
                voice: String,
                system_prompt: String,
            ) -> String;
            Reply Mutating fn send_live_voice_pcm_chunk(session_id: String, pcm_base64: String) -> ();
            Reply Mutating fn stop_live_voice_session(session_id: String) -> ();
            Work Mutating fn regenerate_reply(thread_id: String, user_node_id: String) -> String;
            Work Mutating fn edit_user_node_and_stream(
                thread_id: String,
                node_id: String,
                new_content: String,
            ) -> NodeRecord;
            Reply Mutating fn delete_node(thread_id: String, node_id: String) -> ();
            Work Mutating fn fork_thread(thread_id: String, node_id: String) -> ThreadSummary;
            Work Mutating fn delete_from_node(thread_id: String, node_id: String) -> ();
            Work Mutating fn clear_thread_messages(thread_id: String) -> ();
            Reply Mutating fn set_node_excluded(
                thread_id: String,
                node_id: String,
                excluded: bool,
            ) -> Vec<String>;
            Reply Idempotent fn list_excluded_nodes(thread_id: String) -> Vec<String>;
            Work Mutating fn edit_reply(thread_id: String, node_id: String, content: String) -> NodeRecord;
            Work Mutating fn ask_side_question(thread_id: String, question: String) -> String;
            Work Mutating fn summarize_into_new_chat(thread_id: String) -> ThreadSummary;
            Reply Idempotent fn get_thread_goal(thread_id: String) -> Option<ThreadGoal>;
            Reply Mutating fn set_thread_goal(thread_id: String, objective: String) -> Option<ThreadGoal>;
            Reply Idempotent fn raw_exchange(request_id: String) -> Option<RawExchange>;
            Reply Idempotent fn diagnostic_log() -> String;
            Reply Mutating fn clear_diagnostic_log() -> ();
            Work Mutating fn regenerate_reply_guided(
                thread_id: String,
                user_node_id: String,
                guidance: String,
            ) -> String;
            Work Mutating fn continue_turn(
                thread_id: String,
                assistant_node_id: String,
            ) -> String;
            Work Mutating fn draft_next_message(thread_id: String, note: String) -> String;
            Reply Idempotent fn list_chat_files(thread_id: String) -> Vec<ChatFile>;
            Reply Idempotent fn list_app_skills() -> Vec<skills::SkillIndexEntry>;
            Work Mutating fn install_skill(source: String) -> skills::SkillIndexEntry;
            Work Mutating fn save_reply_as_skill(thread_id: String, node_id: String) -> skills::SkillIndexEntry;
            Reply Mutating fn remove_app_skill(skill_path: String) -> ();
            Work Mutating fn export_chats_zip(dest_path: String) -> u32;
            Work Mutating fn import_chats_zip(src_path: String) -> u32;
            Work Mutating fn request_data_wipe() -> ();
            Work Mutating fn cancel_data_wipe() -> bool;
            Reply Idempotent fn data_wipe_pending() -> bool;
            Work Idempotent fn export_thread(thread_id: String, format: String) -> String;
            Work Mutating fn backup_database(dest_path: String) -> ();
            Reply Idempotent fn storage_stats() -> StorageStats;
            Reply Idempotent fn wallet_daily_spend_micros() -> MoneyMicros;
            Work Idempotent fn search_mcp_registry(query: String, cursor: Option<String>) -> McpRegistryPage;
            Reply Idempotent fn thread_spend_micros(thread_id: String) -> MoneyMicros;
            Reply Idempotent fn wallet_usage_by_purpose(since_unix_ms: i64) -> Vec<PurposeUsage>;
            Reply Idempotent fn wallet_spend_breakdown(since_unix_ms: i64) -> WalletSpendBreakdown;
            Work Idempotent fn check_for_updates(feed_url_override: Option<String>) -> UpdateCheckResult;
            Work Mutating fn stage_update(expected_version: String) -> String;
            Work Mutating fn reinstall_update(expected_version: String) -> String;
            Reply Idempotent fn pending_update_version() -> Option<String>;
            Work Mutating fn install_staged_update() -> ota_install::StagedInstall;
            Reply Mutating fn cancel_active_run(thread_id: String) -> bool;
            Reply Mutating fn retry_run_now(thread_id: String) -> bool;
            Reply Idempotent fn list_nodes(thread_id: String) -> Vec<NodeRecord>;
            Reply Mutating fn save_draft(thread_id: String, text: String) -> DraftRecord;
            Reply Idempotent fn load_draft(thread_id: String) -> Option<DraftRecord>;
            Reply Idempotent fn load_settings() -> AppSettings;
            Reply Mutating fn save_settings(settings: AppSettings) -> AppSettings;
            Reply Idempotent fn wallet_spend_micros() -> MoneyMicros;
            Reply Idempotent fn search_nodes(query: String, thread_id: Option<String>, limit: u32) -> Vec<SearchHit>;
            Reply Idempotent fn list_agent_runs(
                thread_id: Option<String>,
                only_active: bool,
                limit: u32,
            ) -> Vec<AgentRunRecord>;
            Reply Idempotent fn list_background_tasks(thread_id: Option<String>, limit: u32) -> Vec<BackgroundTaskRecord>;
            Reply Mutating fn kill_background_task(task_id: String) -> bool;
            Reply Idempotent fn get_background_task_output(task_id: String) -> Option<BackgroundTaskRecord>;
            Reply Idempotent fn list_run_steps(run_id: String) -> Vec<RunStepRecord>;
            Reply Mutating fn enqueue_steering(thread_id: String, content: String) -> SteeringMessage;
            Reply Idempotent fn list_pending_steering(thread_id: String) -> Vec<SteeringMessage>;
            Reply Mutating fn delete_steering(steering_id: String) -> ();
            Reply Idempotent fn power_guard_status() -> PowerGuardStatus;
            Reply Mutating fn notify_power_event(event: SystemPowerEvent) -> u32;
            Reply Mutating fn set_android_power_state(
                fgs_active: bool,
                battery_unrestricted: bool,
            ) -> PowerGuardStatus;
            Reply Mutating fn resolve_indeterminate_run(run_id: String, confirm_completed: bool) -> AgentRunRecord;
            Reply Idempotent fn replay_events_after(after_cursor: u64, limit: u32) -> Vec<CursorEventRecord>;
            Reply Idempotent fn latest_event_cursor() -> u64;
            Reply Idempotent fn model_context_tokens(provider_id: String, model: String) -> Option<u32>;
            Work Idempotent fn context_breakdown(
                thread_id: String,
                leaf_node_id: String,
                draft: String,
            ) -> ContextBreakdown;
            Work Mutating fn refresh_prices() -> ();
            Reply Mutating fn allow_unpriced_once(thread_id: String) -> ();
            Reply Mutating fn save_provider_overrides(
                provider_id: String,
                headers_json: String,
                body_json: String,
            ) -> ();
            Reply Idempotent fn pending_tool_approvals() -> Vec<EngineEvent>;
            Reply Mutating fn respond_tool_approval(
                thread_id: String,
                run_id: String,
                call_id: String,
                decision: ToolApprovalDecision,
            ) -> bool;
            Reply Mutating fn respond_host_action(
                request_id: String,
                ok: bool,
                output_text: String,
                image_base64: Option<String>,
            ) -> bool;
            Work Mutating fn rewind_checkpoint(workspace_root: String, checkpoint_id: String) -> String;
            Reply Idempotent fn list_checkpoints(thread_id: String, limit: u32) -> Vec<CheckpointMetadata>;
            Work Mutating fn compact_thread(
                thread_id: String,
                keep_recent_turns: u32,
                custom_summary: Option<String>,
                instructions: Option<String>,
            ) -> NodeRecord;
            Reply Mutating fn rewrite_compaction_summary(
                thread_id: String,
                node_id: String,
                content: String,
            ) -> NodeRecord;
            Reply Mutating fn undo_compaction(thread_id: String, compaction_node_id: String) -> ();
            Reply Mutating fn set_context_start_pin(thread_id: String, node_id: Option<String>) -> Option<String>;
            Reply Idempotent fn get_context_start_pin(thread_id: String) -> Option<String>;
            Work Idempotent fn discover_mcp_server(server: mcp::McpServerConfig) -> mcp::McpDiscoveryReport;
            Work Mutating fn set_mcp_token(server_id: String, token: String) -> ();
            Work Idempotent fn has_mcp_token(server_id: String) -> bool;
            Reply Idempotent fn get_kv_meta(key: String) -> Option<String>;
            Reply Mutating fn set_kv_meta(key: String, value: String) -> ();
            Reply Idempotent fn list_memory_entries(scope: Option<String>) -> Vec<MemoryEntryRecord>;
            Reply Mutating fn upsert_memory_entry(
                id: Option<String>,
                scope: String,
                scope_id: String,
                key: String,
                content: String,
                pinned: bool,
            ) -> MemoryEntryRecord;
            Reply Mutating fn delete_memory_entry(entry_id: String) -> ();
            Work Idempotent fn discover_workspace_skills(workspace_root: String) -> Vec<skills::SkillIndexEntry>;
            Reply Idempotent fn load_skill_body(workspace_root: String, skill_path: String) -> String;
            Reply Idempotent fn list_thread_grounding(thread_id: String) -> Vec<NodeGrounding>;
            Reply Idempotent fn workspace_hooks_status(workspace_root: String) -> Option<hooks::WorkspaceHooksStatus>;
            Reply Mutating fn approve_workspace_hooks(workspace_root: String, digest: String) -> ();
            Reply Idempotent fn list_cron_jobs() -> Vec<CronJobRecord>;
            Reply Mutating fn upsert_cron_job(job: CronJobRecord) -> CronJobRecord;
            Reply Mutating fn delete_cron_job(job_id: String) -> ();
            Work Mutating fn start_scheduled_run(job: CronJobRecord) -> String;
            Work Idempotent fn inspect_next_request(thread_id: String, draft: String) -> InspectedRequest;
            Work Mutating fn transcribe_dictation_audio(wav_bytes: Vec<u8>) -> String;
            Work Mutating fn generate_thread_title(thread_id: String) -> ThreadSummary;
            Work Mutating fn translate_node(
                thread_id: String,
                node_id: String,
                target_language: Option<String>,
            ) -> NodeRecord;
            Reply Idempotent fn export_provider_share_code(provider_id: String, include_api_key: bool) -> String;
            Reply Mutating fn import_provider_share_code(code: String) -> ProviderProfile;
            Reply Idempotent fn list_nodes_window(
                thread_id: String,
                before_node_id: Option<String>,
                limit: usize,
            ) -> Vec<NodeRecord>;
            Reply Idempotent fn list_nodes_window_around(
                thread_id: String,
                anchor_node_id: String,
                before: u32,
                after: u32,
            ) -> Vec<NodeRecord>;
            Reply Idempotent fn list_thread_summary(thread_id: String) -> ThreadNodeSummary;
            Reply Idempotent fn list_pinned_nodes(thread_id: String) -> Vec<NodeRecord>;
            Reply Idempotent fn list_tree_outline(thread_id: String) -> Vec<TreeOutlineNode>;
            Reply Idempotent fn list_unread_done_summary() -> Vec<UnreadDoneEntry>;
            Reply Idempotent fn thread_history_rev(thread_id: String) -> i64;
            Reply Idempotent fn list_subagent_transcript(
                sub_run_id: String,
                cursor: Option<u32>,
                mode: SubagentInspectMode,
                step_range: Option<(u32, u32)>,
                max_chars: Option<u32>,
            ) -> SubagentTranscriptSlice;
            Reply Mutating fn control_subagent(request: SubagentControlRequest) -> SubagentControlResult;
            Work Mutating fn manage_subagent_worktree(
                action: String,
                sub_run_id: Option<String>,
            ) -> WorktreeConflictResult;
            Reply Idempotent fn list_skills_state(thread_id: Option<String>) -> Vec<SkillStateEntry>;
            Reply Mutating fn set_skill_enabled(
                slug: String,
                enabled: bool,
                thread_id: Option<String>,
            ) -> SkillStateEntry;
        }
    };
}

pub(crate) use with_engine_rpc_table;

macro_rules! rpc_method_names {
    ($($wait:ident $mutability:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        /// Every method name the daemon answers once (the event stream is [`SUBSCRIBE_EVENTS`]).
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_METHODS: &[&str] =
            &[$(stringify!($name),)* BYTE_METHODS[0], BYTE_METHODS[1]];
        /// Exact `(method, wait, mutability)` metadata generated from `with_engine_rpc_table!`
        /// for parity tests against `bistre_protocol::classify_rpc_method`.
        #[cfg(test)]
        pub(crate) const ENGINE_RPC_CLASSIFICATIONS: &[(&str, bistre_protocol::RpcWaitKind, bistre_protocol::RpcMutabilityKind)] = &[
            $((stringify!($name), bistre_protocol::RpcWaitKind::$wait, bistre_protocol::RpcMutabilityKind::$mutability),)*
            (BYTE_METHODS[0], bistre_protocol::RpcWaitKind::Work, bistre_protocol::RpcMutabilityKind::Mutating),
            (BYTE_METHODS[1], bistre_protocol::RpcWaitKind::Reply, bistre_protocol::RpcMutabilityKind::Idempotent),
        ];
    };
}
with_engine_rpc_table!(rpc_method_names);

fn parse_params<T: DeserializeOwned>(params: serde_json::Value) -> BistreResult<T> {
    serde_json::from_value(params)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params"))
}

fn to_payload<T: Serialize>(value: &T) -> BistreResult<serde_json::Value> {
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
                "respond_tool_approval_scoped" => {
                    let (thread_id, run_id, call_id, decision): (
                        String,
                        String,
                        String,
                        ToolApprovalDecision,
                    ) = parse_params(params)?;
                    to_payload(
                        &engine
                            .respond_tool_approval(thread_id, run_id, call_id, decision)
                            .await?,
                    )
                }
                "apply_subagent_worktree" => {
                    let (sub_run_id,): (String,) = parse_params(params)?;
                    to_payload(
                        &engine
                            .manage_subagent_worktree("apply".to_owned(), Some(sub_run_id))
                            .await?,
                    )
                }
                "discard_subagent_worktree" => {
                    let (sub_run_id,): (String,) = parse_params(params)?;
                    to_payload(
                        &engine
                            .manage_subagent_worktree("discard".to_owned(), Some(sub_run_id))
                            .await?,
                    )
                }
                "gc_subagent_worktrees" => {
                    let res = engine
                        .manage_subagent_worktree("gc".to_owned(), None)
                        .await?;
                    let pruned: u32 = res.message.parse().unwrap_or(0);
                    to_payload(&pruned)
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
                _ => Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "unknown_rpc_method",
                )),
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

impl RpcCallError {
    fn into_error(self) -> BistreError {
        match self {
            Self::NotSent(e) | Self::Transport(e) | Self::Remote(e) => e,
        }
    }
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
            .map(|(engine, _)| Arc::clone(engine))
    }

    async fn try_failover(&self) -> Option<Arc<crate::InProcessEngine>> {
        let dir = self.data_dir.as_deref()?;
        activate_failover(dir, &self.failover, &self.failover_lock, &self.events_tx).await
    }

    async fn call_rpc<P, R>(
        &self,
        method: &str,
        wait: RpcWait,
        params: &P,
    ) -> Result<R, RpcCallError>
    where
        P: Serialize,
        R: DeserializeOwned,
    {
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let request = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            method: method.to_owned(),
            params: to_payload(params).map_err(RpcCallError::Remote)?,
        };
        let response = self
            .pool
            .call(
                request,
                wait.limit(),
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
        serde_json::from_value(response.payload).map_err(|_| {
            RpcCallError::Remote(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "rpc_decode",
            ))
        })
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
                if let Some(local) = self.fallback_engine().await {
                    return local.$name($($arg),*).await;
                }
                let params = ($($arg,)*);
                match self.call_rpc(stringify!($name), RpcWait::$wait, &params).await {
                    Ok(res) => Ok(res),
                    Err(RpcCallError::NotSent(err)) => {
                        // Daemon never received the request: failing over executes it at most once.
                        if let Some(local) = self.try_failover().await {
                            let ($($arg,)*) = params;
                            return local.$name($($arg),*).await;
                        }
                        Err(err)
                    }
                    Err(RpcCallError::Transport(err)) => {
                        // Strict `D5-6`: NEVER auto-replay mutating RPCs after transport drop.
                        if RpcMutability::$mutability == RpcMutability::Idempotent {
                            if let Some(local) = self.try_failover().await {
                                let ($($arg,)*) = params;
                                return local.$name($($arg),*).await;
                            }
                            return Err(err);
                        }
                        Err(BistreError::with_detail(
                            DiagnosticKey::RunInterrupted,
                            "ipc_mutating_rpc_interrupted",
                        ))
                    }
                    Err(RpcCallError::Remote(err)) => Err(err),
                }
            })
        })*
    };
}

impl crate::sync::engine_ops::EngineSyncClient for LocalIpcEngine {
    crate::sync::engine_ops::with_sync_rpc_table!(rpc_client_methods);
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
            if let Some(local) = self.fallback_engine().await {
                return local
                    .synthesize_speech(provider_id, model_id, text, voice)
                    .await;
            }
            let params = (provider_id, model_id, text, voice);
            let audio: String = match self.call_rpc(BYTE_METHODS[0], RpcWait::Work, &params).await {
                Ok(audio) => audio,
                Err(RpcCallError::NotSent(err)) => {
                    if let Some(local) = self.try_failover().await {
                        let (provider_id, model_id, text, voice) = params;
                        return local
                            .synthesize_speech(provider_id, model_id, text, voice)
                            .await;
                    }
                    return Err(err);
                }
                Err(RpcCallError::Transport(_)) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::RunInterrupted,
                        "ipc_mutating_rpc_interrupted",
                    ));
                }
                Err(err) => return Err(err.into_error()),
            };
            from_base64(&audio)
        })
    }

    fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        Box::pin(async move {
            if let Some(local) = self.fallback_engine().await {
                return local.get_checkpoint_blob(checkpoint_id).await;
            }
            let params = (checkpoint_id,);
            let encoded: Option<String> = match self
                .call_rpc(BYTE_METHODS[1], RpcWait::Reply, &params)
                .await
            {
                Ok(blob) => blob,
                Err(RpcCallError::NotSent(err) | RpcCallError::Transport(err)) => {
                    if let Some(local) = self.try_failover().await {
                        let (checkpoint_id,) = params;
                        return local.get_checkpoint_blob(checkpoint_id).await;
                    }
                    return Err(err);
                }
                Err(RpcCallError::Remote(err)) => return Err(err),
            };
            encoded.map(|raw| from_base64(&raw)).transpose()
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
