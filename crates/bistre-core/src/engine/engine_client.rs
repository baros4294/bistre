//! The `EngineClient` boundary shared by the in-process and daemon IPC engines.

use bistre_protocol::{
    BackgroundTaskRecord, BootSnapshot, PurposeUsage, SkillStateEntry, SubagentControlRequest,
    SubagentControlResult, SubagentInspectMode, SubagentTranscriptSlice, ToolApprovalDecision,
    WalletSpendBreakdown, WorktreeConflictResult,
};

use crate::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreResult, BoxFuture, CheckpointMetadata, CronJobRecord, CursorEventRecord,
    DraftRecord, EngineEvent, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros, NodeRecord,
    NodeRole, PowerGuardStatus, ProjectRecord, ProviderDialect, ProviderModelInfo, ProviderPatch,
    ProviderProfile, RunStepRecord, SearchHit, SearchNodesFilter, SteeringMessage,
    StorageFileEntry, StorageStats, SystemPowerEvent, ThreadMode, ThreadNodeSummary, ThreadPatch,
    ThreadSummary, TreeOutlineNode, UnreadDoneEntry, UpdateCheckResult, broadcast,
    catalog::prompts::EnginePromptClient,
    chat_files::ChatFile,
    context_breakdown::{ContextBreakdown, InspectedRequest},
    engine_grounding::NodeGrounding,
    goal::ThreadGoal,
    hooks::WorkspaceHooksStatus,
    mcp::{McpDiscoveryReport, McpServerConfig},
    mcp_registry::McpRegistryPage,
    ota_install::StagedInstall,
    raw_exchange::RawExchange,
    skills::SkillIndexEntry,
    sync::engine_ops::EngineSyncClient,
    tools::engine_ops::EngineRewindClient,
};

/// Unified engine boundary implemented by:
/// - `InProcessEngine` (Android embedded & desktop direct mode)
/// - `LocalIpcEngine` (Desktop UDS/Named Pipe to `bistre-daemon`)
type EngineFuture<'a, T> = BoxFuture<'a, BistreResult<T>>;

pub trait EngineClient:
    EngineSyncClient + EnginePromptClient + EngineRewindClient + Send + Sync
{
    fn health(&self) -> EngineFuture<'_, AppHealthSnapshot>;
    fn boot_snapshot(&self, node_window_limit: usize) -> EngineFuture<'_, BootSnapshot>;
    fn list_projects(&self) -> EngineFuture<'_, Vec<ProjectRecord>>;
    /// Creates (empty id) or updates a project.
    fn save_project(&self, project: ProjectRecord) -> EngineFuture<'_, ProjectRecord>;
    /// Deletes a project; its chats stay, outside any project.
    fn delete_project(&self, project_id: String) -> EngineFuture<'_, ()>;
    /// Moves a chat into a project, or out of every project with `None`.
    fn move_thread_to_project(
        &self,
        thread_id: String,
        project_id: Option<String>,
    ) -> EngineFuture<'_, ()>;
    /// Moves multiple chats into a project (or out of every project with `None`) atomically.
    fn move_threads_to_project_batch(
        &self,
        thread_ids: Vec<String>,
        project_id: Option<String>,
    ) -> EngineFuture<'_, u32>;
    fn list_providers(&self) -> EngineFuture<'_, Vec<ProviderProfile>>;
    fn update_provider(
        &self,
        provider_id: String,
        patch: ProviderPatch,
    ) -> EngineFuture<'_, ProviderProfile>;
    fn set_provider_api_key(
        &self,
        provider_id: String,
        api_key: String,
    ) -> EngineFuture<'_, ProviderProfile>;
    fn clear_provider_api_key(&self, provider_id: String) -> EngineFuture<'_, ProviderProfile>;
    fn get_provider_api_keys(&self, provider_id: String) -> EngineFuture<'_, Vec<String>>;
    /// The catalog's prices and limits for `model_id` as `provider_id` serves it.
    fn lookup_model_catalog_info(
        &self,
        provider_id: String,
        model_id: String,
    ) -> EngineFuture<'_, Option<ModelCatalogInfo>>;
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit provider creation fields map directly across EngineClient implementations."
    )]
    fn create_provider(
        &self,
        name: String,
        dialect: ProviderDialect,
        base_url: String,
        default_model: String,
        icon_slug: String,
        custom_icon_path: String,
        api_key: Option<String>,
    ) -> EngineFuture<'_, ProviderProfile>;
    fn delete_provider(&self, provider_id: String) -> EngineFuture<'_, ()>;
    fn fetch_provider_models(
        &self,
        provider_id: String,
    ) -> EngineFuture<'_, Vec<ProviderModelInfo>>;
    fn list_assistants(&self) -> EngineFuture<'_, Vec<AssistantRecord>>;
    fn create_assistant(
        &self,
        name: String,
        role_subtitle: String,
        system_prompt: String,
        default_mode: ThreadMode,
        badge_code: String,
    ) -> EngineFuture<'_, AssistantRecord>;
    fn update_assistant(
        &self,
        assistant_id: String,
        patch: AssistantPatch,
    ) -> EngineFuture<'_, AssistantRecord>;
    fn delete_assistant(&self, assistant_id: String) -> EngineFuture<'_, ()>;
    fn create_thread(
        &self,
        workspace_id: Option<String>,
        title: String,
        mode: ThreadMode,
        topic: Option<String>,
        assistant_id: Option<String>,
    ) -> EngineFuture<'_, ThreadSummary>;
    fn update_thread(
        &self,
        thread_id: String,
        patch: ThreadPatch,
    ) -> EngineFuture<'_, ThreadSummary>;
    fn delete_thread(&self, thread_id: String) -> EngineFuture<'_, ()>;
    /// Sets `is_pinned` for multiple chats in one transaction.
    fn set_threads_pinned_batch(
        &self,
        thread_ids: Vec<String>,
        is_pinned: bool,
    ) -> EngineFuture<'_, u32>;
    /// Deletes multiple chats in one forensic transaction.
    fn delete_threads_batch(&self, thread_ids: Vec<String>) -> EngineFuture<'_, u32>;
    fn list_threads(&self, workspace_id: Option<String>) -> EngineFuture<'_, Vec<ThreadSummary>>;
    fn append_node(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        role: NodeRole,
        content: String,
        provider_meta_json: Option<String>,
    ) -> EngineFuture<'_, NodeRecord>;
    fn send_and_stream_reply(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
    ) -> EngineFuture<'_, NodeRecord>;
    fn send_and_stream_reply_with_attachments(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: String,
        attachments: Vec<AttachmentInput>,
    ) -> EngineFuture<'_, NodeRecord>;
    fn steer_active_run_now(
        &self,
        thread_id: String,
        content: String,
    ) -> EngineFuture<'_, NodeRecord>;
    fn import_threads_json(&self, raw_json: String) -> EngineFuture<'_, u32>;
    fn export_settings_json(&self) -> EngineFuture<'_, String>;
    /// Imports settings JSON. A file that would loosen trust or the spending limit fails with
    /// `diag.import.loosens_safety` unless `allow_loosening` (the user confirmed); every import
    /// revokes outstanding tool permits.
    fn import_settings_json(
        &self,
        raw_json: String,
        allow_loosening: bool,
    ) -> EngineFuture<'_, AppSettings>;
    fn reset_user_settings(&self) -> EngineFuture<'_, AppSettings>;
    fn list_storage_files(&self) -> EngineFuture<'_, Vec<StorageFileEntry>>;
    fn delete_storage_file(&self, rel_path: String) -> EngineFuture<'_, bool>;
    fn clean_unused_storage_files(&self) -> EngineFuture<'_, u64>;
    fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> EngineFuture<'_, Vec<u8>>;
    fn start_live_voice_session(
        &self,
        provider_id: String,
        model_id: String,
        voice: String,
        system_prompt: String,
    ) -> EngineFuture<'_, String>;
    fn send_live_voice_pcm_chunk(
        &self,
        session_id: String,
        pcm_base64: String,
    ) -> EngineFuture<'_, ()>;
    fn stop_live_voice_session(&self, session_id: String) -> EngineFuture<'_, ()>;
    fn regenerate_reply(&self, thread_id: String, user_node_id: String)
    -> EngineFuture<'_, String>;
    fn edit_user_node_and_stream(
        &self,
        thread_id: String,
        node_id: String,
        new_content: String,
    ) -> EngineFuture<'_, NodeRecord>;
    fn delete_node(&self, thread_id: String, node_id: String) -> EngineFuture<'_, ()>;
    fn fork_thread(&self, thread_id: String, node_id: String) -> EngineFuture<'_, ThreadSummary>;
    fn delete_from_node(&self, thread_id: String, node_id: String) -> EngineFuture<'_, ()>;
    fn clear_thread_messages(&self, thread_id: String) -> EngineFuture<'_, ()>;
    /// Leaves `node_id` out of the chat's context (or brings it back); returns the new list.
    fn set_node_excluded(
        &self,
        thread_id: String,
        node_id: String,
        excluded: bool,
    ) -> EngineFuture<'_, Vec<String>>;
    fn list_excluded_nodes(&self, thread_id: String) -> EngineFuture<'_, Vec<String>>;
    /// Saves `content` as a new version of the reply `node_id`.
    fn edit_reply(
        &self,
        thread_id: String,
        node_id: String,
        content: String,
    ) -> EngineFuture<'_, NodeRecord>;
    /// Answers a question about the chat without adding it to the chat.
    fn ask_side_question(&self, thread_id: String, question: String) -> EngineFuture<'_, String>;
    /// Opens a new chat that starts from a summary of this one.
    fn summarize_into_new_chat(&self, thread_id: String) -> EngineFuture<'_, ThreadSummary>;
    fn get_thread_goal(&self, thread_id: String) -> EngineFuture<'_, Option<ThreadGoal>>;
    /// Sets a new open goal for the chat; blank text clears it.
    fn set_thread_goal(
        &self,
        thread_id: String,
        objective: String,
    ) -> EngineFuture<'_, Option<ThreadGoal>>;
    /// The raw request and response of a recent reply (`request_id` metadata).
    fn raw_exchange(&self, request_id: String) -> EngineFuture<'_, Option<RawExchange>>;
    /// Formatted, secret-redacted in-memory diagnostic log lines from core.
    fn diagnostic_log(&self) -> EngineFuture<'_, String>;
    /// Clears the in-memory diagnostic log buffer.
    fn clear_diagnostic_log(&self) -> EngineFuture<'_, ()>;
    /// Regenerate whose reply follows `guidance`; empty guidance is a plain Regenerate.
    fn regenerate_reply_guided(
        &self,
        thread_id: String,
        user_node_id: String,
        guidance: String,
    ) -> EngineFuture<'_, String>;
    /// Continues an incomplete or interrupted assistant reply directly without adding a user bubble.
    fn continue_turn(
        &self,
        thread_id: String,
        assistant_node_id: String,
    ) -> EngineFuture<'_, String>;
    /// Drafts the user's next message, following `note` when given; nothing is saved.
    fn draft_next_message(&self, thread_id: String, note: String) -> EngineFuture<'_, String>;
    /// Every file of the chat, newest first.
    fn list_chat_files(&self, thread_id: String) -> EngineFuture<'_, Vec<ChatFile>>;
    /// Bistre's own skills (`<data dir>/skills`).
    fn list_app_skills(&self) -> EngineFuture<'_, Vec<SkillIndexEntry>>;
    /// Installs a skill from a GitHub link or a folder, `SKILL.md`, or zip path.
    fn install_skill(&self, source: String) -> EngineFuture<'_, SkillIndexEntry>;
    /// Saves a reply as a new skill named by its chat.
    fn save_reply_as_skill(
        &self,
        thread_id: String,
        node_id: String,
    ) -> EngineFuture<'_, SkillIndexEntry>;
    fn remove_app_skill(&self, skill_path: String) -> EngineFuture<'_, ()>;
    /// Writes every chat with its files to a zip; returns the files written.
    fn export_chats_zip(&self, dest_path: String) -> EngineFuture<'_, u32>;
    /// Imports the chats and files of a chats zip; returns the chats imported.
    fn import_chats_zip(&self, src_path: String) -> EngineFuture<'_, u32>;
    /// Asks the next start to erase everything Bistre keeps on this device.
    fn request_data_wipe(&self) -> EngineFuture<'_, ()>;
    /// Withdraws a pending erase; returns whether one was pending.
    fn cancel_data_wipe(&self) -> EngineFuture<'_, bool>;
    fn data_wipe_pending(&self) -> EngineFuture<'_, bool>;
    fn export_thread(&self, thread_id: String, format: String) -> EngineFuture<'_, String>;
    fn backup_database(&self, dest_path: String) -> EngineFuture<'_, ()>;
    fn storage_stats(&self) -> EngineFuture<'_, StorageStats>;
    fn wallet_daily_spend_micros(&self) -> EngineFuture<'_, MoneyMicros>;
    /// Searches the public MCP Registry; entries come back turned off, ready to add.
    fn search_mcp_registry(
        &self,
        query: String,
        cursor: Option<String>,
    ) -> EngineFuture<'_, McpRegistryPage>;
    /// Settled spend of one chat, all purposes, all time.
    fn thread_spend_micros(&self, thread_id: String) -> EngineFuture<'_, MoneyMicros>;
    /// Settled spend since `since_unix_ms`, one entry per purpose with any use.
    fn wallet_usage_by_purpose(&self, since_unix_ms: i64) -> EngineFuture<'_, Vec<PurposeUsage>>;
    /// Unified settled spend breakdown since `since_unix_ms` by model, provider, purpose, and day.
    fn wallet_spend_breakdown(&self, since_unix_ms: i64) -> EngineFuture<'_, WalletSpendBreakdown>;
    /// Exports settled wallet ledger entries since `since_unix_ms` as CSV or JSON.
    fn export_wallet_ledger(&self, since_unix_ms: i64, format: String) -> EngineFuture<'_, String>;
    fn check_for_updates(
        &self,
        feed_url_override: Option<String>,
    ) -> EngineFuture<'_, UpdateCheckResult>;
    fn stage_update(&self, expected_version: String) -> EngineFuture<'_, String>;
    fn reinstall_update(&self, expected_version: String) -> EngineFuture<'_, String>;
    /// The staged update a restart would install, if any.
    fn pending_update_version(&self) -> EngineFuture<'_, Option<String>>;
    /// Hands the staged update to the platform installer; desktop apps quit after it.
    fn install_staged_update(&self) -> EngineFuture<'_, StagedInstall>;
    fn cancel_active_run(&self, thread_id: String) -> EngineFuture<'_, bool>;
    /// Ends a backoff wait immediately (`Retry now`). Returns `false` when no run is waiting.
    fn retry_run_now(&self, thread_id: String) -> EngineFuture<'_, bool>;
    fn list_nodes(&self, thread_id: String) -> EngineFuture<'_, Vec<NodeRecord>>;
    fn save_draft(&self, thread_id: String, text: String) -> EngineFuture<'_, DraftRecord>;
    fn load_draft(&self, thread_id: String) -> EngineFuture<'_, Option<DraftRecord>>;
    fn load_settings(&self) -> EngineFuture<'_, AppSettings>;
    fn save_settings(&self, settings: AppSettings) -> EngineFuture<'_, AppSettings>;
    fn wallet_spend_micros(&self) -> EngineFuture<'_, MoneyMicros>;
    fn search_nodes(
        &self,
        query: String,
        thread_id: Option<String>,
        limit: u32,
    ) -> EngineFuture<'_, Vec<SearchHit>>;
    fn search_nodes_filtered(
        &self,
        query: String,
        thread_id: Option<String>,
        limit: u32,
        filter: SearchNodesFilter,
    ) -> EngineFuture<'_, Vec<SearchHit>>;
    fn list_agent_runs(
        &self,
        thread_id: Option<String>,
        only_active: bool,
        limit: u32,
    ) -> EngineFuture<'_, Vec<AgentRunRecord>>;
    fn list_run_steps(&self, run_id: String) -> EngineFuture<'_, Vec<RunStepRecord>>;
    fn enqueue_steering(
        &self,
        thread_id: String,
        content: String,
    ) -> EngineFuture<'_, SteeringMessage>;
    fn list_pending_steering(&self, thread_id: String) -> EngineFuture<'_, Vec<SteeringMessage>>;
    fn delete_steering(&self, steering_id: String) -> EngineFuture<'_, ()>;
    fn power_guard_status(&self) -> EngineFuture<'_, PowerGuardStatus>;
    fn notify_power_event(&self, event: SystemPowerEvent) -> EngineFuture<'_, u32>;
    fn set_android_power_state(
        &self,
        fgs_active: bool,
        battery_unrestricted: bool,
    ) -> EngineFuture<'_, PowerGuardStatus>;
    fn resolve_indeterminate_run(
        &self,
        run_id: String,
        confirm_completed: bool,
    ) -> EngineFuture<'_, AgentRunRecord>;
    fn replay_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> EngineFuture<'_, Vec<CursorEventRecord>>;
    fn latest_event_cursor(&self) -> EngineFuture<'_, u64>;
    /// The model's conversation limit in tokens as `provider_id` serves it: a saved
    /// override, else the cached public model lists.
    fn model_context_tokens(
        &self,
        provider_id: String,
        model: String,
    ) -> EngineFuture<'_, Option<u32>>;
    /// What the next request sends for the branch ending at `leaf_node_id`, by category
    /// , counting `draft` as the message about to be sent.
    fn context_breakdown(
        &self,
        thread_id: String,
        leaf_node_id: String,
        draft: String,
    ) -> EngineFuture<'_, ContextBreakdown>;
    /// Starts a public price-list refresh now (the user's "Update prices now").
    fn refresh_prices(&self) -> EngineFuture<'_, ()>;
    /// Lets the chat's next run send requests whose price is unknown while a spending cap is
    /// active ("Allow once"); the allowance ends with that run.
    fn allow_unpriced_once(&self, thread_id: String) -> EngineFuture<'_, ()>;
    /// Validates and saves a provider's custom headers and body fields, bound to its
    /// current origin; an invalid header or body is refused with a `DiagnosticKey`.
    fn save_provider_overrides(
        &self,
        provider_id: String,
        headers_json: String,
        body_json: String,
    ) -> EngineFuture<'_, ()>;
    /// The `ToolApprovalRequested` events whose runs still wait for the user, for an app that
    /// missed them (lagged events, a window opened while a run waited).
    fn pending_tool_approvals(&self) -> EngineFuture<'_, Vec<EngineEvent>>;
    /// Delivers the user's decision (`approve_once` / `approve_for_thread` / `deny` / `stop`)
    /// to the run paused at `ToolApprovalRequested` with exactly this thread, run, and call id.
    fn respond_tool_approval(
        &self,
        thread_id: String,
        run_id: String,
        call_id: String,
        decision: ToolApprovalDecision,
    ) -> EngineFuture<'_, bool>;
    /// Delivers the native host-bridge result for a `HostActionRequested` event (`computer_use`).
    fn respond_host_action(
        &self,
        request_id: String,
        ok: bool,
        output_text: String,
        image_base64: Option<String>,
    ) -> EngineFuture<'_, bool>;
    fn list_checkpoints(
        &self,
        thread_id: String,
        limit: u32,
    ) -> EngineFuture<'_, Vec<CheckpointMetadata>>;
    fn get_checkpoint_blob(&self, checkpoint_id: String) -> EngineFuture<'_, Option<Vec<u8>>>;
    /// Condenses the chat into a summary (`custom_summary` as written, or one the Summary
    /// model writes, following the user's `instructions` on what to keep).
    fn compact_thread(
        &self,
        thread_id: String,
        keep_recent_turns: u32,
        custom_summary: Option<String>,
        instructions: Option<String>,
    ) -> EngineFuture<'_, NodeRecord>;
    /// Replaces the text of a compaction summary; the messages it condenses stay saved.
    fn rewrite_compaction_summary(
        &self,
        thread_id: String,
        node_id: String,
        content: String,
    ) -> EngineFuture<'_, NodeRecord>;
    fn undo_compaction(
        &self,
        thread_id: String,
        compaction_node_id: String,
    ) -> EngineFuture<'_, ()>;
    fn set_context_start_pin(
        &self,
        thread_id: String,
        node_id: Option<String>,
    ) -> EngineFuture<'_, Option<String>>;
    fn get_context_start_pin(&self, thread_id: String) -> EngineFuture<'_, Option<String>>;
    fn discover_mcp_server(&self, server: McpServerConfig) -> EngineFuture<'_, McpDiscoveryReport>;
    /// Saves the server's Bearer token in the vault; a blank token removes it.
    fn set_mcp_token(&self, server_id: String, token: String) -> EngineFuture<'_, ()>;
    /// Whether the server has a token saved.
    fn has_mcp_token(&self, server_id: String) -> EngineFuture<'_, bool>;
    fn get_kv_meta(&self, key: String) -> EngineFuture<'_, Option<String>>;
    fn set_kv_meta(&self, key: String, value: String) -> EngineFuture<'_, ()>;
    fn list_memory_entries(
        &self,
        scope: Option<String>,
    ) -> EngineFuture<'_, Vec<MemoryEntryRecord>>;
    fn upsert_memory_entry(
        &self,
        id: Option<String>,
        scope: String,
        scope_id: String,
        key: String,
        content: String,
        pinned: bool,
    ) -> BoxFuture<'_, BistreResult<MemoryEntryRecord>>;
    fn delete_memory_entry(&self, entry_id: String) -> EngineFuture<'_, ()>;
    fn discover_workspace_skills(&self, root: String) -> EngineFuture<'_, Vec<SkillIndexEntry>>;
    fn load_skill_body(&self, root: String, path: String) -> EngineFuture<'_, String>;
    /// Web sources used by the replies in a chat (search results and citations).
    fn list_thread_grounding(&self, thread_id: String) -> EngineFuture<'_, Vec<NodeGrounding>>;
    /// The workspace's `.bistre/hooks.json` hooks, their digest, and whether the user approved
    /// exactly this file. `None` when the workspace has no hooks file.
    fn workspace_hooks_status(
        &self,
        root: String,
    ) -> EngineFuture<'_, Option<WorkspaceHooksStatus>>;
    /// Approves the hooks file whose digest the user reviewed; a file changed since then is
    /// refused (`hooks_changed`) so the user approves only what they saw.
    fn approve_workspace_hooks(&self, root: String, digest: String) -> EngineFuture<'_, ()>;
    fn list_cron_jobs(&self) -> EngineFuture<'_, Vec<CronJobRecord>>;
    fn upsert_cron_job(&self, job: CronJobRecord) -> EngineFuture<'_, CronJobRecord>;
    fn delete_cron_job(&self, job_id: String) -> EngineFuture<'_, ()>;
    /// Starts a due job's run in a new chat under its unattended policy; returns the chat id.
    fn start_scheduled_run(&self, job: CronJobRecord) -> EngineFuture<'_, String>;
    /// Builds the exact credential-free wire request core would send next for `thread_id`.
    fn inspect_next_request(
        &self,
        tid: String,
        draft: String,
    ) -> EngineFuture<'_, InspectedRequest>;
    /// Transcribes a desktop dictation WAV clip through an audio-capable provider (Wallet Shield gated).
    fn transcribe_dictation_audio(&self, wav_bytes: Vec<u8>) -> EngineFuture<'_, String>;
    /// Generates and saves a short title for `thread_id` using Settings > Default models > Chat titles.
    fn generate_thread_title(&self, thread_id: String) -> EngineFuture<'_, ThreadSummary>;
    /// Translates `node_id` into `target_language` (or Settings > Default models > Target language)
    /// and commits the translation as a new sibling version on the same parent.
    fn translate_node(
        &self,
        thread_id: String,
        node_id: String,
        target_language: Option<String>,
    ) -> EngineFuture<'_, NodeRecord>;
    fn export_provider_share_code(&self, id: String, with_key: bool) -> EngineFuture<'_, String>;
    fn import_provider_share_code(&self, code: String) -> EngineFuture<'_, ProviderProfile>;
    fn list_nodes_window(
        &self,
        thread_id: String,
        before_node_id: Option<String>,
        limit: usize,
    ) -> EngineFuture<'_, Vec<NodeRecord>>;
    fn list_nodes_window_around(
        &self,
        thread_id: String,
        anchor_node_id: String,
        before: u32,
        after: u32,
    ) -> EngineFuture<'_, Vec<NodeRecord>>;
    fn list_thread_summary(&self, thread_id: String) -> EngineFuture<'_, ThreadNodeSummary>;
    fn list_pinned_nodes(&self, thread_id: String) -> EngineFuture<'_, Vec<NodeRecord>>;
    fn list_tree_outline(&self, thread_id: String) -> EngineFuture<'_, Vec<TreeOutlineNode>>;
    fn list_unread_done_summary(&self) -> EngineFuture<'_, Vec<UnreadDoneEntry>>;
    fn thread_history_rev(&self, thread_id: String) -> EngineFuture<'_, i64>;
    fn list_background_tasks(
        &self,
        thread_id: Option<String>,
        limit: u32,
    ) -> EngineFuture<'_, Vec<BackgroundTaskRecord>>;
    fn kill_background_task(&self, task_id: String) -> EngineFuture<'_, bool>;
    fn get_background_task_output(
        &self,
        id: String,
    ) -> EngineFuture<'_, Option<BackgroundTaskRecord>>;
    fn list_subagent_transcript(
        &self,
        sub_run_id: String,
        cursor: Option<u32>,
        mode: SubagentInspectMode,
        step_range: Option<(u32, u32)>,
        max_chars: Option<u32>,
    ) -> EngineFuture<'_, SubagentTranscriptSlice>;
    fn control_subagent(
        &self,
        request: SubagentControlRequest,
    ) -> EngineFuture<'_, SubagentControlResult>;
    fn manage_subagent_worktree(
        &self,
        action: String,
        sub_run_id: Option<String>,
    ) -> EngineFuture<'_, WorktreeConflictResult>;
    fn list_skills_state(&self, tid: Option<String>) -> EngineFuture<'_, Vec<SkillStateEntry>>;
    fn set_skill_enabled(
        &self,
        slug: String,
        enabled: bool,
        thread_id: Option<String>,
    ) -> EngineFuture<'_, SkillStateEntry>;
    fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent>;
    fn shutdown(&self) -> EngineFuture<'_, ()>;
}
