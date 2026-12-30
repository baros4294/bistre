//! The `EngineClient` boundary shared by the in-process and daemon IPC engines.
//!
//! All standard RPC methods are generated from [`crate::engine_rpc::with_engine_rpc_table`] so
//! the trait, `InProcessEngine`, `LocalIpcEngine`, and `dispatch_engine_rpc` share a single
//! source of truth; only streaming/base64-byte methods are declared explicitly below.

use bistre_protocol::ThinDeserialize;
use bistre_protocol::{
    BackgroundTaskRecord, BootSnapshot, PurposeUsage, SkillStateEntry, SubagentControlRequest,
    SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice, ToolApprovalResponse,
    WalletSpendBreakdown,
};

use crate::chat_files::ChatFile;
use crate::context_breakdown::{ContextBreakdown, InspectedRequest};
use crate::context_prune::PruneThreadContextResult;
use crate::engine_grounding::NodeGrounding;
use crate::goal::ThreadGoal;
use crate::mcp_registry::McpRegistryPage;
use crate::raw_exchange::RawExchange;
use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    DraftRecord, EngineEvent, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros, NodeRecord,
    NodeRole, PowerGuardStatus, ProviderDialect, ProviderModelInfo, ProviderPatch, ProviderProfile,
    RunStepRecord, SearchHit, SearchNodesFilter, SteeringLane, SteeringMessage, StorageFileEntry,
    StorageStats, SystemPowerEvent, ThreadMode, ThreadNodeSummary, ThreadPatch, ThreadSummary,
    TreeOutlineNode, UnreadDoneEntry, UpdateCheckResult,
    catalog::settings_projection::EngineSettingsClient,
    engine::render_projection::EngineRenderClient, hooks, mcp, skills,
    tools::engine_ops::EngineRewindClient,
};

/// What happens after core hands an update over.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, ThinDeserialize)]
pub struct StagedInstall {
    pub version: String,
    /// Android: the verified APK the app hands to the system installer. Empty on desktop,
    /// where core already started the installer and the app quits.
    pub android_apk_path: String,
}

/// Unified engine boundary implemented by:
/// - `InProcessEngine` (Android embedded & desktop direct mode)
/// - `LocalIpcEngine` (Desktop UDS/Named Pipe to `bistre-daemon`)
type EngineFuture<'a, T> = BoxFuture<'a, BistreResult<T>>;

/// Calls `$callback!` with every `EngineClient` method the daemon answers:
/// `Wait Mutability Wire fn name(arg: Type, ...) -> Return;`, where `Wire` is:
/// - `Bin`: 54 core typed binary RPCs dispatched exclusively via `bin_rpc`.
/// - `BinExtra`: 39 secondary DTO binary RPCs dispatched via `bin_rpc_extra`
///   (`BinaryRpcPayload::RpcBytes`), excluded from JSON dispatch in shipped
///   non-`desktop-ipc` builds (`bistre-daemon`, Android `libbistre_ffi.so`) and
///   kept in JSON dispatch only when `feature = "desktop-ipc"` is enabled for
///   `LocalIpcEngine`.
/// - `Json`: dispatched via `engine_rpc`.
///
/// `subscribe_events` (a stream), `shutdown` (the app leaving, not the daemon
/// stopping), and base64-byte methods (`synthesize_speech`, `get_checkpoint_blob`)
/// are declared separately.
macro_rules! with_engine_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent Bin fn health() -> AppHealthSnapshot;
            Reply Idempotent Json fn reclaim_idle_memory() -> ();
            Reply Idempotent Bin fn boot_snapshot(node_window_limit: usize) -> BootSnapshot;
            Reply Idempotent Bin fn load_thread_snapshot(request: bistre_protocol::ThreadSnapshotRequest) -> crate::ThreadSnapshot;
            Reply Idempotent Bin fn list_providers() -> Vec<ProviderProfile>;
            Reply Mutating Bin fn update_provider(provider_id: String, patch: ProviderPatch) -> ProviderProfile;
            Reply Mutating Bin fn set_provider_api_key(provider_id: String, api_key: String) -> ProviderProfile;
            Reply Mutating Bin fn clear_provider_api_key(provider_id: String) -> ProviderProfile;
            Reply Idempotent Json fn get_provider_api_keys(provider_id: String) -> Vec<String>;
            Work Idempotent BinExtra fn lookup_model_catalog_info(provider_id: String, model_id: String) -> Option<ModelCatalogInfo>;
            Work Idempotent BinExtra fn resolve_provider_model_catalog(provider_id: String, model_ids: Vec<String>) -> std::collections::BTreeMap<String, ModelCatalogInfo>;
            Reply Mutating Bin fn create_provider(name: String, dialect: ProviderDialect, base_url: String, default_model: String, icon_slug: String, custom_icon_path: String, api_key: Option<String>) -> ProviderProfile;
            Reply Mutating Json fn delete_provider(provider_id: String) -> ();
            Work Idempotent BinExtra fn fetch_provider_models(provider_id: String) -> Vec<ProviderModelInfo>;
            Reply Idempotent Bin fn list_assistants() -> Vec<AssistantRecord>;
            Reply Mutating Bin fn create_assistant(name: String, role_subtitle: String, system_prompt: String, default_mode: ThreadMode, badge_code: String) -> AssistantRecord;
            Reply Mutating Bin fn update_assistant(assistant_id: String, patch: AssistantPatch) -> AssistantRecord;
            Reply Mutating Json fn delete_assistant(assistant_id: String) -> ();
            Reply Mutating Bin fn create_thread(workspace_id: Option<String>, title: String, mode: ThreadMode, topic: Option<String>, assistant_id: Option<String>) -> ThreadSummary;
            Reply Mutating Bin fn update_thread(thread_id: String, patch: ThreadPatch) -> ThreadSummary;
            Reply Mutating Json fn delete_thread(thread_id: String) -> ();
            Reply Mutating Json fn set_threads_pinned_batch(thread_ids: Vec<String>, is_pinned: bool) -> u32;
            Reply Mutating Json fn delete_threads_batch(thread_ids: Vec<String>) -> u32;
            Reply Idempotent Bin fn list_threads(workspace_id: Option<String>) -> Vec<ThreadSummary>;
            Reply Idempotent Bin fn list_threads_page(workspace_id: Option<String>, limit: usize, offset: usize) -> Vec<ThreadSummary>;
            Reply Mutating Bin fn append_node(thread_id: String, parent_id: Option<String>, role: NodeRole, content: String, provider_meta_json: Option<String>) -> NodeRecord;
            Work Mutating Bin fn send_and_stream_reply(thread_id: String, parent_id: Option<String>, user_content: String) -> NodeRecord;
            Work Mutating Bin fn send_and_stream_reply_with_attachments(thread_id: String, parent_id: Option<String>, user_content: String, attachments: Vec<AttachmentInput>) -> NodeRecord;
            Work Mutating Bin fn send_and_stream_reply_with_context(thread_id: String, parent_id: Option<String>, user_content: String, attachments: Vec<AttachmentInput>, context_items: Vec<bistre_protocol::ResolvedContextItem>) -> NodeRecord;
            Work Mutating Json fn import_threads_json(raw_json: String) -> u32;
            Reply Idempotent Json fn export_settings_json() -> String;
            Reply Mutating Bin fn import_settings_json(raw_json: String, allow_loosening: bool) -> AppSettings;
            Reply Mutating Bin fn reset_user_settings() -> AppSettings;
            Reply Idempotent BinExtra fn list_storage_files() -> Vec<StorageFileEntry>;
            Reply Mutating Json fn delete_storage_file(rel_path: String) -> bool;
            Work Mutating Json fn clean_unused_storage_files() -> u64;
            Work Mutating Json fn start_live_voice_session(provider_id: String, model_id: String, voice: String, system_prompt: String) -> String;
            Reply Mutating Json fn send_live_voice_pcm_chunk(session_id: String, pcm_base64: String) -> ();
            Reply Mutating Json fn stop_live_voice_session(session_id: String) -> ();
            Work Mutating Json fn regenerate_reply(thread_id: String, user_node_id: String) -> String;
            Work Mutating Bin fn edit_user_node_and_stream(thread_id: String, node_id: String, new_content: String) -> NodeRecord;
            Reply Mutating Json fn delete_node(thread_id: String, node_id: String) -> ();
            Work Mutating Bin fn fork_thread(thread_id: String, node_id: String) -> ThreadSummary;
            Work Mutating Json fn delete_from_node(thread_id: String, node_id: String) -> ();
            Work Mutating Json fn clear_thread_messages(thread_id: String) -> ();
            Reply Mutating Json fn set_node_excluded(thread_id: String, node_id: String, excluded: bool) -> Vec<String>;
            Reply Idempotent Json fn list_excluded_nodes(thread_id: String) -> Vec<String>;
            Work Mutating Bin fn edit_reply(thread_id: String, node_id: String, content: String) -> NodeRecord;
            Work Mutating Json fn ask_side_question(thread_id: String, question: String) -> String;
            Reply Idempotent Bin fn get_thread_goal(thread_id: String) -> Option<ThreadGoal>;
            Reply Mutating Bin fn set_thread_goal(thread_id: String, objective: String) -> Option<ThreadGoal>;
            Reply Idempotent BinExtra fn raw_exchange(request_id: String) -> Option<RawExchange>;
            Reply Idempotent Json fn diagnostic_log() -> String;
            Reply Mutating Json fn clear_diagnostic_log() -> ();
            Work Mutating Json fn regenerate_reply_guided(thread_id: String, user_node_id: String, guidance: String, provider_id: Option<String>, model_id: Option<String>) -> String;
            Work Mutating Json fn continue_turn(thread_id: String, assistant_node_id: String) -> String;
            Work Mutating Json fn draft_next_message(thread_id: String, note: String) -> String;
            Reply Idempotent BinExtra fn list_chat_files(thread_id: String) -> Vec<ChatFile>;
            Reply Idempotent BinExtra fn list_app_skills() -> Vec<skills::SkillIndexEntry>;
            Work Mutating BinExtra fn install_skill(source: String) -> skills::SkillIndexEntry;
            Work Mutating BinExtra fn save_reply_as_skill(thread_id: String, node_id: String) -> skills::SkillIndexEntry;
            Reply Mutating Json fn remove_app_skill(skill_path: String) -> ();
            Work Mutating Json fn export_chats_zip(dest_path: String) -> u32;
            Work Mutating Json fn import_chats_zip(src_path: String) -> u32;
            Work Mutating Json fn request_data_wipe() -> ();
            Work Mutating Json fn cancel_data_wipe() -> bool;
            Reply Idempotent Json fn data_wipe_pending() -> bool;
            Work Mutating Json fn unlock_vault(key_base64: Option<String>) -> bistre_protocol::VaultState;
            Work Mutating Json fn reset_vault(confirm: bool, key_base64: Option<String>) -> bistre_protocol::VaultState;
            Work Idempotent Json fn export_thread(thread_id: String, format: String, branch_scope: Option<String>, include_thinking: Option<bool>, include_tools: Option<bool>) -> String;
            Work Mutating Json fn backup_database(dest_path: String) -> ();
            Work Mutating BinExtra fn restore_database(src_path: String) -> bistre_protocol::RestoreDatabaseResult;
            Reply Idempotent BinExtra fn storage_stats() -> StorageStats;
            Reply Idempotent Json fn wallet_daily_spend_micros() -> MoneyMicros;
            Work Idempotent BinExtra fn search_mcp_registry(query: String, cursor: Option<String>) -> McpRegistryPage;
            Reply Idempotent Json fn thread_spend_micros(thread_id: String) -> MoneyMicros;
            Reply Idempotent Json fn wallet_usage_by_purpose(since_unix_ms: i64) -> Vec<PurposeUsage>;
            Reply Idempotent Json fn wallet_spend_breakdown(since_unix_ms: i64) -> WalletSpendBreakdown;
            Work Idempotent Json fn export_wallet_ledger(since_unix_ms: i64, format: String) -> String;
            Work Idempotent BinExtra fn check_for_updates(feed_url_override: Option<String>) -> UpdateCheckResult;
            Work Mutating Json fn stage_update(expected_version: String) -> String;
            Work Mutating Json fn reinstall_update(expected_version: String) -> String;
            Reply Idempotent Json fn pending_update_version() -> Option<String>;
            Work Mutating BinExtra fn install_staged_update() -> crate::engine_client::StagedInstall;
            Reply Mutating Json fn cancel_active_run(thread_id: String) -> bool;
            Reply Mutating Json fn retry_run_now(thread_id: String) -> bool;
            Reply Idempotent Bin fn list_nodes(thread_id: String) -> Vec<NodeRecord>;
            Reply Mutating Json fn save_draft(thread_id: String, text: String) -> DraftRecord;
            Reply Idempotent BinExtra fn load_draft(thread_id: String) -> Option<DraftRecord>;
            Reply Idempotent Bin fn load_settings() -> AppSettings;
            Reply Mutating Bin fn save_settings(settings: AppSettings) -> AppSettings;
            Reply Idempotent Json fn wallet_spend_micros() -> MoneyMicros;
            Reply Idempotent BinExtra fn search_nodes(query: String, thread_id: Option<String>, limit: u32) -> Vec<SearchHit>;
            Reply Idempotent BinExtra fn search_nodes_filtered(query: String, thread_id: Option<String>, limit: u32, filter: SearchNodesFilter) -> Vec<SearchHit>;
            Reply Idempotent Bin fn list_agent_runs(thread_id: Option<String>, only_active: bool, limit: u32) -> Vec<AgentRunRecord>;
            Reply Idempotent Bin fn list_background_tasks(thread_id: Option<String>, limit: u32) -> Vec<BackgroundTaskRecord>;
            Reply Mutating Json fn kill_background_task(task_id: String) -> bool;
            Reply Idempotent Bin fn get_background_task_output(task_id: String) -> Option<BackgroundTaskRecord>;
            Reply Idempotent Json fn list_run_steps(run_id: String) -> Vec<RunStepRecord>;
            Reply Mutating Bin fn enqueue_steering(thread_id: String, content: String, lane: SteeringLane, attachments: Vec<AttachmentInput>, context_items: Vec<bistre_protocol::ResolvedContextItem>) -> SteeringMessage;
            Reply Idempotent Bin fn list_pending_steering(thread_id: String) -> Vec<SteeringMessage>;
            Reply Mutating Bin fn promote_steering(steering_id: String) -> Option<SteeringMessage>;
            Reply Mutating Bin fn take_steering_message(thread_id: String, steering_id: Option<String>) -> Option<SteeringMessage>;
            Reply Mutating Json fn delete_steering(steering_id: String) -> ();
            Reply Idempotent BinExtra fn power_guard_status() -> PowerGuardStatus;
            Reply Mutating Json fn notify_power_event(event: SystemPowerEvent) -> u32;
            Reply Mutating BinExtra fn set_android_power_state(fgs_active: bool, battery_unrestricted: bool) -> PowerGuardStatus;
            Reply Mutating Bin fn resolve_indeterminate_run(run_id: String, confirm_completed: bool) -> AgentRunRecord;
            Reply Idempotent Json fn replay_events_after(after_cursor: u64, limit: u32) -> Vec<CursorEventRecord>;
            Reply Idempotent Json fn latest_event_cursor() -> bistre_protocol::EventStreamCursor;
            Reply Idempotent Json fn model_context_tokens(provider_id: String, model: String) -> Option<u32>;
            Work Idempotent BinExtra fn context_breakdown(thread_id: String, leaf_node_id: String, draft: String) -> ContextBreakdown;
            Work Mutating BinExtra fn prune_thread_context(thread_id: String, keep_recent_turns: u32, target_tokens: Option<u64>) -> PruneThreadContextResult;
            Work Mutating Json fn refresh_prices() -> ();
            Reply Mutating Json fn allow_unpriced_once(thread_id: String) -> ();
            Reply Mutating Json fn save_provider_overrides(provider_id: String, headers_json: String, body_json: String) -> ();
            Reply Idempotent BinExtra fn pending_tool_approvals() -> Vec<EngineEvent>;
            Reply Mutating Json fn respond_tool_approval(thread_id: String, run_id: String, call_id: String, response: ToolApprovalResponse) -> bool;
            Reply Mutating Json fn respond_host_action(request_id: String, ok: bool, output_text: String, image_base64: Option<String>) -> bool;
            Reply Idempotent Bin fn list_checkpoints(thread_id: String, limit: u32) -> Vec<CheckpointMetadata>;
            Reply Mutating Json fn set_context_start_pin(thread_id: String, node_id: Option<String>) -> Option<String>;
            Reply Idempotent Json fn get_context_start_pin(thread_id: String) -> Option<String>;
            Work Idempotent BinExtra fn discover_mcp_server(server: mcp::McpServerConfig) -> mcp::McpDiscoveryReport;
            Work Mutating Json fn set_mcp_token(server_id: String, token: String) -> ();
            Work Idempotent Json fn has_mcp_token(server_id: String) -> bool;
            Reply Idempotent Json fn get_kv_meta(key: String) -> Option<String>;
            Reply Mutating Json fn set_kv_meta(key: String, value: String) -> ();
            Reply Idempotent BinExtra fn list_memory_entries(scope: Option<String>) -> Vec<MemoryEntryRecord>;
            Reply Mutating BinExtra fn upsert_memory_entry(id: Option<String>, scope: String, scope_id: String, key: String, content: String, pinned: bool) -> MemoryEntryRecord;
            Reply Mutating Json fn delete_memory_entry(entry_id: String) -> ();
            Work Idempotent BinExtra fn discover_skills(thread_id: Option<String>) -> Vec<skills::SkillIndexEntry>;
            Reply Idempotent Json fn load_skill_body(thread_id: Option<String>, skill_path: String) -> String;
            Reply Idempotent BinExtra fn list_thread_grounding(thread_id: String) -> Vec<NodeGrounding>;
            Reply Idempotent BinExtra fn workspace_hooks_status(workspace_root: String) -> Option<hooks::WorkspaceHooksStatus>;
            Reply Mutating Json fn approve_workspace_hooks(workspace_root: String, digest: String) -> ();
            Reply Idempotent BinExtra fn list_cron_jobs() -> Vec<CronJobRecord>;
            Reply Mutating BinExtra fn upsert_cron_job(job: CronJobRecord) -> CronJobRecord;
            Reply Mutating Json fn delete_cron_job(job_id: String) -> ();
            Work Mutating Json fn start_scheduled_run(job: CronJobRecord) -> String;
            Work Idempotent BinExtra fn inspect_next_request(thread_id: String, draft: String) -> InspectedRequest;
            Work Mutating Bin fn generate_thread_title(thread_id: String) -> ThreadSummary;
            Work Mutating Bin fn translate_node(thread_id: String, node_id: String, target_language: Option<String>) -> NodeRecord;
            Reply Idempotent Json fn export_provider_share_code(provider_id: String, include_api_key: bool) -> String;
            Reply Mutating Bin fn import_provider_share_code(code: String) -> ProviderProfile;
            Reply Idempotent Bin fn list_nodes_window(thread_id: String, before_node_id: Option<String>, limit: usize) -> Vec<NodeRecord>;
            Reply Idempotent Bin fn list_nodes_window_around(thread_id: String, anchor_node_id: String, before: u32, after: u32) -> Vec<NodeRecord>;
            Reply Idempotent Bin fn list_thread_summary(thread_id: String) -> ThreadNodeSummary;
            Reply Idempotent Bin fn list_pinned_nodes(thread_id: String) -> Vec<NodeRecord>;
            Reply Idempotent Bin fn list_tree_outline(thread_id: String) -> Vec<TreeOutlineNode>;
            Reply Idempotent BinExtra fn list_unread_done_summary() -> Vec<UnreadDoneEntry>;
            Reply Idempotent Json fn thread_history_rev(thread_id: String) -> i64;
            Reply Idempotent BinExtra fn list_subagent_transcript(sub_run_id: String, cursor: Option<u32>, mode: SubagentInspectMode, step_range: Option<(u32, u32)>, max_chars: Option<u32>) -> SubagentTranscriptSlice;
            Reply Mutating BinExtra fn control_subagent(request: SubagentControlRequest) -> SubagentControlResult;
            Reply Idempotent BinExtra fn list_skills_state(thread_id: Option<String>) -> Vec<SkillStateEntry>;
            Reply Mutating BinExtra fn set_skill_enabled(slug: String, enabled: bool, thread_id: Option<String>) -> SkillStateEntry;
            Work Idempotent BinExtra fn resolve_context_mentions(thread_id: String, mentions: Vec<bistre_protocol::ContextMentionRequest>) -> bistre_protocol::ResolveContextResponse;
            Reply Idempotent Bin fn list_todos_for_branch(thread_id: String, head_node_id: Option<String>) -> Vec<bistre_protocol::TodoItemRecord>;
            Reply Mutating Json fn create_todo(input: bistre_protocol::CreateTodoInput) -> bistre_protocol::TodoItemRecord;
            Reply Mutating Json fn update_todo(id: String, patch: bistre_protocol::UpdateTodoPatch) -> bistre_protocol::TodoItemRecord;
            Reply Mutating Json fn delete_todo(id: String) -> bool;
            Reply Idempotent BinExtra fn local_stt_status() -> bistre_protocol::LocalSttStatus;
            Work Mutating BinExtra fn local_stt_download_model(model_id: String) -> bistre_protocol::LocalSttStatus;
            Reply Mutating BinExtra fn local_stt_cancel_download(model_id: String) -> bistre_protocol::LocalSttStatus;
            Reply Mutating BinExtra fn local_stt_select_model(model_id: String) -> bistre_protocol::LocalSttStatus;
            Work Mutating BinExtra fn local_stt_remove_model(model_id: String) -> bistre_protocol::LocalSttStatus;
            Reply Mutating BinExtra fn local_stt_unload() -> bistre_protocol::LocalSttStatus;
        }
    };
}

pub(crate) use with_engine_rpc_table;

macro_rules! engine_client_trait_methods {
    ($($wait:ident $mutability:ident $wire:ident fn $name:ident ($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty;)*) => {
        $(fn $name(&self, $($arg: $ty),*) -> EngineFuture<'_, $ret>;)*
    };
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit provider creation fields map directly across EngineClient implementations."
)]
pub trait EngineClient:
    EngineRewindClient + EngineSettingsClient + EngineRenderClient + Send + Sync
{
    with_engine_rpc_table!(engine_client_trait_methods);

    fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> EngineFuture<'_, Vec<u8>>;
    fn get_checkpoint_blob(&self, checkpoint_id: String) -> EngineFuture<'_, Option<Vec<u8>>>;
    fn transcribe_dictation_audio(&self, wav_bytes: Vec<u8>) -> EngineFuture<'_, String>;
    fn subscribe_events(&self) -> crate::EngineEventReceiver;
    fn shutdown(&self) -> EngineFuture<'_, ()>;
}
