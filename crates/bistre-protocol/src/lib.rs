//! Shared protocol types, typed diagnostic keys, exact fixed-point money accounting,
//! and engine DTOs shared across pure Rust core, storage, crypto, FFI, and daemon.
//!
//! Invariants:
//! - Zero English UI sentences; all user-facing diagnostics flow as stable `DiagnosticKey` codes.
//! - Zero floating-point monetary arithmetic; all financial amounts use `MoneyMicros(i64)`.
//! - Forward-compatible wire evolution: deserialized public wire enums (such as `DiagnosticKey`
//!   and `EngineEvent`) must define a `#[serde(other)]` fallback variant (e.g. `Unknown`) so older
//!   clients and rollback binaries survive additive variants from newer releases without closing
//!   shared IPC connections or treating forward-version log rows as corrupt. Safety-critical
//!   policy enums (`TrustPreset`, `ToolRiskTier`, `ToolApprovalDecision`, `UnattendedPolicy`)
//!   intentionally remain fail-closed.

pub use bistre_protocol_macros::MapDeserialize;
use core::fmt;
use serde::{Deserialize, Serialize};

pub mod action_stream;
mod action_stream_bin;
pub use action_stream::{
    ACTION_STREAM_SCHEMA_VERSION, ActionItemInput, ActionQueryRequest, ActionSourceKind,
    ActionStreamItem, ActionStreamProjection, ActionTriggerKind, ActionTriggerRoute,
    DEFAULT_ACTION_STREAM_LIMIT, MAX_ACTION_STREAM_LIMIT, parse_action_trigger,
    query_action_stream,
};
pub use action_stream_bin::{
    decode_action_query_request, decode_action_stream_projection, decode_action_trigger_route,
    encode_action_query_request, encode_action_stream_projection, encode_action_trigger_route,
};
pub mod atomic_io;
pub use atomic_io::{
    TempDirGuard, TempFileGuard, atomic_write_bytes, atomic_write_bytes_private,
    ensure_private_dir, is_transient_sharing_error, open_private_new_file, read_bounded_bytes,
    read_bounded_to_string, rename_with_sharing_retry_sync, restrict_file_permissions, sync_file,
    sync_parent_dir, unique_sibling_tmp,
};
pub mod binary_ipc;
pub use binary_ipc::{
    AGENT_RUN_PARTIAL_TEXT_MAX_CHARS, AGENT_RUN_PARTIAL_THINKING_MAX_CHARS, BinWriter,
    BinaryIpcFrame, BinaryRpcPayload, FrameKind, IDLE_SCRATCH_SHRINK_BYTES,
    MAX_RETAINED_SCRATCH_BYTES, ProjectedBootSnapshot, ProjectedNodeAttachment,
    ProjectedNodeRecord, ProjectedProviderProfile, ProjectedThreadSnapshot, RawDaemonEventFrame,
    SNAPSHOT_BIN_VERSION, boot_snapshot_event_cursor, clip_chars, decode_assistant,
    decode_assistants, decode_background_tasks, decode_boot_snapshot_ui, decode_checkpoints,
    decode_default_models, decode_health, decode_linux_clipboard, decode_node_records,
    decode_opt_background_task, decode_opt_goal, decode_opt_raw_bytes, decode_opt_steering_message,
    decode_projected_agent_run, decode_projected_agent_runs, decode_projected_node,
    decode_projected_nodes, decode_projected_provider, decode_projected_providers, decode_settings,
    decode_steering_message, decode_steering_messages, decode_thread_node_summary,
    decode_thread_snapshot_ui, decode_thread_summaries, decode_thread_summary, decode_todos,
    decode_tree_outline, encode_assistant, encode_assistants, encode_background_tasks,
    encode_boot_snapshot_ui, encode_checkpoints, encode_default_models, encode_health,
    encode_linux_clipboard, encode_node_records, encode_opt_background_task, encode_opt_goal,
    encode_opt_raw_bytes, encode_opt_steering_message, encode_projected_agent_run,
    encode_projected_agent_runs, encode_projected_node, encode_projected_nodes,
    encode_projected_provider, encode_projected_providers, encode_rpc_request_bin_parts,
    encode_rpc_request_parts, encode_settings, encode_steering_message, encode_steering_messages,
    encode_thread_node_summary, encode_thread_snapshot_ui, encode_thread_summaries,
    encode_thread_summary, encode_todos, encode_tree_outline, reset_scratch_after_frame,
    shrink_scratch_if_idle, truncate_chars_in_place, write_background_task,
};
pub mod branch_compare;
mod branch_compare_bin;
pub use branch_compare::{
    BRANCH_COMPARE_SCHEMA_VERSION, BranchCompareFrame, BranchCompareRequest, BranchDiffRow,
    BranchDiffRowKind, BranchSiblingInput, BranchSiblingSummary, MAX_BRANCH_COMPARE_DIFF_ROWS,
    MAX_BRANCH_COMPARE_SIBLINGS, project_branch_compare,
};
pub use branch_compare_bin::{
    decode_branch_compare_frame, decode_branch_compare_request, encode_branch_compare_frame,
    encode_branch_compare_request,
};
pub mod status_enums;
pub use status_enums::{
    CronJobStatus, RunStepStatus, SubagentMailboxDeliveryMode, SubagentMailboxSender,
    WalletLedgerStatus,
};
pub mod streaming_ring;
pub use streaming_ring::{
    DEFAULT_STREAM_RING_BYTES, DEFAULT_STREAM_RING_SLOTS, MAX_COALESCED_CHUNK_BYTES,
    RingPushOutcome, StreamingEventRing,
};
pub mod capability;
pub use capability::{
    CapabilityAuthority, CapabilityClaims, CapabilityError, CapabilityNarrowRequest,
    CapabilityToken, DEFAULT_TURN_CAPABILITY_TTL_MS, NetworkHostScope, SpendBudgetNarrow,
    ToolScope, VerifiedCapability,
};
pub mod civil_date;
pub mod context_resolve;
pub use context_resolve::{
    ContextAttachmentChip, ContextMentionKind, ContextMentionRequest, ResolveContextResponse,
    ResolvedContextItem, format_context_attachment_blocks,
};
pub mod dag;
pub use dag::{
    DagNode, DagRef, FoldBranchRequest, FoldBudget, FoldOutcome, FoldPlan, FoldProjection,
    InMemoryDag, NodeId, NodeKind, NodeParents, NodePayload, PlanScope, ProjectedSlots,
};
pub mod display_frame;
pub use display_frame::{
    CalloutKind, DISPLAY_FRAME_SCHEMA_VERSION, DiffDisplayFrame, DiffLine, DiffLineKind,
    DiffSummary, DisplayBlock, DisplayBlockKind, DisplayFrame, DisplayFrameDelta, DisplayFrameOp,
    DisplayListItem, DisplayRun, DisplayRunKind, DisplayTableCell, MarkdownTableAlignment,
    RUN_STYLE_BOLD, RUN_STYLE_ITALIC, RUN_STYLE_STRIKE, SplitDiffRow, TextDir, TimelineDeltaOp,
    TimelineFrameDelta, decode_diff_display_frame, decode_display_frame,
    decode_display_frame_delta, detect_text_dir, diff_render_rows, encode_diff_display_frame,
    encode_display_frame, encode_display_frame_delta, project_diff_frame, project_diff_summary,
};
#[cfg(feature = "markdown")]
pub use display_frame::{
    StreamFrameProjector, diff_display_frames, project_markdown_display_frame,
    project_markdown_plain_text,
};
pub mod todo;
pub use todo::{
    CreateTodoInput, TodoItemRecord, TodoProofKind, TodoProofLink, TodoStatus, UpdateTodoPatch,
    resolve_branch_todos,
};
pub mod dialect;
pub mod failpoints;
pub mod fast_delta;
pub use fast_delta::{FastDeltaKind, FastTextDelta, try_parse_fast_text_delta};
pub mod json_indent;
pub use json_indent::{indent_compact_json, indent_compact_json_bytes};
pub mod mime_sniff;
pub mod ota_handover;
#[cfg(windows)]
pub mod win32_acl;
pub use dialect::{
    DEFAULT_TITLE_PROMPT, ProviderDialect, ResolvedEndpoint, is_loopback_url, resolve_base_url,
    resolve_endpoint,
};
pub mod export;
pub use export::{
    ExportBranchScope, ImportedNodeInput, ImportedThreadInput, SettingsBundleTxInput,
    ThreadExportOptions, toposort_imported_nodes,
};
pub mod export_format;
pub use export_format::{
    format_exported_thread_json, format_thread_export, sanitize_portable_meta,
};
pub mod finish;
mod generation;
pub use generation::{GenerationParams, ReasoningEffort};
pub mod path_utils;
pub use path_utils::{
    canonical_data_dir, canonicalize_existing_ancestor, normalize_path_lexical,
    normalize_windows_verbatim,
};
pub mod presets;
pub use presets::{PROVIDER_PRESETS, ProviderPresetDescriptor, requires_api_key_for_endpoint};
mod queries;
mod records;
pub mod render_row;
#[cfg(any(test, feature = "replay-harness"))]
pub mod replay;
mod rewind;
mod rpc_meta;
pub mod run_machine;
pub use run_machine::{replay_types, stream_stitch};
pub mod hybrid_search;
pub use hybrid_search::{
    DagBranchRelation, HybridCandidate, HybridScoreBreakdown, HybridSearchHit, HybridSourceKind,
    MemoryScopeKind, RECENCY_HALF_LIFE_DAYS, ToolOutcomeSignal, WEIGHT_ANCESTRY, WEIGHT_BM25,
    WEIGHT_PINNED, WEIGHT_RECENCY, WEIGHT_TOOL_OUTCOME, classify_tool_outcome, normalize_fts5_bm25,
    rank_hybrid_candidates, recency_decay, scan_lexical_relevance, score_hybrid_candidate,
};
mod search_filter;
pub mod semver;
mod settings;
pub mod settings_ui;
mod snapshots;
pub mod speculative_edit;
pub use speculative_edit::{
    CapturedSnapshot, DEFAULT_VERIFY_TIMEOUT_SECS, MAX_SPECULATIVE_OPERATIONS,
    MAX_SPECULATIVE_VERIFICATION_CHECKS, MAX_VERIFICATION_OUTPUT_BYTES, MAX_VERIFY_TIMEOUT_SECS,
    PreEditFileState, RollbackAction, RollbackPlan, RollbackReport, RollbackStep, RollbackTrigger,
    SPECULATIVE_ABSENT_DIGEST, SpeculativeBatchMachine, SpeculativeEditOutcome,
    SpeculativeEditPhase, SpeculativeEditRequest, SpeculativeFileOp, VerificationCheckResult,
    VerificationCheckStatus, VerificationCommand, bound_verification_output,
    classify_verification_outcome, format_rollback_confirmation, format_speculative_summary,
    validate_speculative_request,
};
pub mod spend;
pub mod stage_handoff;
pub mod storage_dto;
mod storage_errors;
pub use storage_errors::{
    STORAGE_DETAIL_CORRUPT, STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED, STORAGE_DETAIL_READONLY,
    StorageErrorKind, classify_storage_error,
};
mod subagent;
mod sync;
pub mod thin_serde;
pub mod thin_sort;
pub use thin_serde::{from_json_value, to_json_value};
pub use thin_sort::{sort_by_thin, sort_stable_by_thin};
mod default_models;
mod snippet_latex;
mod snippet_markdown;
mod text_utils;
pub mod token_count_wire;
pub mod token_estimate;
pub mod url_parse;
pub use default_models::DefaultModelsPrefs;
pub use queries::{
    AttachmentRef, BootSnapshot, CheckpointMetadata, CheckpointStats, LiveAttachmentRefs,
    LiveStorageRefSnapshot, MAX_NODE_ROLE_LOOKUP_IDS, ProjectedNodeMeta, SteeringLane,
    SteeringMessage, StorageHealth, ThreadNodeSummary, ThreadSnapshotRequest, TreeOutlineNode,
    UI_HIDDEN_META_KEYS, UnreadDoneEntry, project_node_meta_single_pass, ui_node_meta,
};
pub use records::{
    AssistantPatch, AssistantRecord, AttachmentInput, CronJobRecord, DraftRecord,
    MemoryEntryRecord, ModelCatalogInfo, NodeRecord, PowerGuardStatus, ProviderModelInfo,
    ProviderPatch, ProviderProfile, RunStatus, RunStepKind, RunStepRecord, StorageFileCategory,
    StorageFileEntry, StorageStats, StoredAttachment, StreamChunk, SystemPowerEvent, ThreadPatch,
    ThreadSummary, ToolRiskTier, UpdateCheckResult, UsageMetrics, WorkspaceCheckpointRecord,
};
pub use render_row::{
    RENDER_PROJECTION_SCHEMA_VERSION, RenderAskUserPayload, RenderBadgeKind,
    RenderBranchFoldPayload, RenderBranchPager, RenderPlanApprovalPayload, RenderProjection,
    RenderProjectionInput, RenderProjectionRequest, RenderRow, RenderRowAction, RenderRowBadge,
    RenderRowKind, RenderRowRole, RenderRowStyle, RenderStepKind, RenderTimelineStep, RenderTone,
    RenderTurnPayload, RenderTurnUsage, UnfoldBranchRequest, UnfoldBranchResponse,
    decode_render_projection, decode_unfold_branch_response, encode_render_projection,
    encode_unfold_branch_response, project_thread_render_rows,
};
pub use rewind::{
    RewindExecutionResult, RewindFileAction, RewindFilePreview, RewindMode, RewindPreview,
    RewindTarget,
};
pub use rpc_meta::{RpcMutabilityKind, RpcWaitKind, classify_rpc_method};
pub use search_filter::{SearchHighlightRange, SearchHit, SearchNodesFilter};
pub use settings::{
    AppSettings, DEFAULT_OTA_MANIFEST_URL, HtmlExportLocale, ServiceTier, UnattendedPolicy,
    normalize_ota_feed_url,
};
pub use settings_ui::{
    ACCENT_PRESET_CHOICES, ChoicePresentation, ControlChoice, ControlSpec, CustomThemeOverrides,
    KV_UI_PREFS_KEY, SETTINGS_PROJECTION_SCHEMA_VERSION, SettingId, SettingMutation,
    SettingMutationResult, SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingValue,
    SettingsProjection, UiPrefsRecord, apply_setting_mutation_in_memory,
    decode_setting_mutation_result, decode_settings_projection, encode_setting_mutation_result,
    encode_settings_projection, normalize_theme_id, parse_slash_setting, parse_usd_micros,
    project_settings,
};
pub use snapshots::{ChatFile, GroundingSource, NodeGrounding, ThreadGoal, ThreadSnapshot};
pub use spend::{
    DailySpendRow, PurposeUsage, SpendBreakdownRow, SpendPurpose, WalletSpendBreakdown,
};
pub use subagent::{
    AgentRunRecord, SkillStateEntry, SubagentControlAction, SubagentControlRequest,
    SubagentControlResult, SubagentInspectMode, SubagentTranscriptEntry,
    SubagentTranscriptIndexRow, SubagentTranscriptSlice, WorktreeConflictResult,
    WorktreePreviewResult,
};
pub use sync::*;
pub use text_utils::{
    DATA_DIR_PATH_PREFIX, IdRefRewriter, SearchSnippet, build_search_snippet, escape_html,
    parse_rust_log_level, relativize_under_data_dir, resolve_under_data_dir,
    rewrite_relocatable_kv, rust_log_level_from_env, strip_markdown_snippet,
};

/// Exact fixed-point currency amount in micro-USD (`1 USD = 1_000_000` micros).
///
/// Guarantees deterministic, lossless accounting for Wallet Shield budgets and ledgers.
#[must_use]
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(transparent)]
pub struct MoneyMicros(pub i64);

impl MoneyMicros {
    /// Zero micro-USD.
    pub const ZERO: Self = Self(0);

    /// Constructs a monetary value from exact micro-USD.
    pub const fn from_micros(micros: i64) -> Self {
        Self(micros)
    }

    pub const fn as_micros(self) -> i64 {
        self.0
    }

    /// Saturating addition guaranteed never to wrap or panic.
    pub const fn saturating_add(self, rhs: Self) -> Self {
        Self(self.0.saturating_add(rhs.0))
    }
}

/// Stable, localization-keyed diagnostic codes emitted by pure Rust crates.
///
/// UI layers resolve each dot-key through the active ICU localization catalog.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[non_exhaustive]
pub enum DiagnosticKey {
    #[serde(rename = "diag.ok")]
    Ok,
    #[serde(rename = "diag.storage.busy")]
    StorageBusy,
    #[serde(rename = "diag.storage.disk_full")]
    StorageDiskFull,
    #[serde(rename = "diag.storage.migration_failed")]
    StorageMigrationFailed,
    #[serde(rename = "diag.storage.not_found")]
    StorageNotFound,
    #[serde(rename = "diag.crypto.signature_invalid")]
    CryptoSignatureInvalid,
    #[serde(rename = "diag.crypto.vault_unavailable")]
    CryptoVaultUnavailable,
    #[serde(rename = "diag.network.captive_portal")]
    NetworkCaptivePortal,
    #[serde(rename = "diag.tool.edit_hash_mismatch")]
    ToolEditHashMismatch,
    #[serde(rename = "diag.wallet.ceiling_exceeded")]
    WalletCeilingExceeded,
    #[serde(rename = "diag.provider.not_configured")]
    ProviderNotConfigured,
    #[serde(rename = "diag.provider.model_required")]
    ProviderModelRequired,
    #[serde(rename = "diag.provider.auth_failed")]
    ProviderAuthFailed,
    #[serde(rename = "diag.provider.request_failed")]
    ProviderRequestFailed,
    #[serde(rename = "diag.ota.check_failed")]
    OtaCheckFailed,
    #[serde(rename = "diag.ota.active_runs_deferred")]
    OtaActiveRunsDeferred,
    #[serde(rename = "diag.ota.managed_externally")]
    OtaManagedExternally,
    /// The system installer did not install the update (password prompt dismissed, or the
    /// package tool failed or is missing).
    #[serde(rename = "diag.ota.install_failed")]
    OtaInstallFailed,
    #[serde(rename = "diag.export.failed")]
    ExportFailed,
    #[serde(rename = "diag.validation.invalid_input")]
    InvalidInput,
    #[serde(rename = "diag.runtime.already_running")]
    RuntimeAlreadyRunning,
    #[serde(rename = "diag.runtime.not_initialized")]
    RuntimeNotInitialized,
    #[serde(rename = "diag.run.indeterminate_halt")]
    RunIndeterminateHalt,
    #[serde(rename = "diag.run.interrupted")]
    RunInterrupted,
    #[serde(rename = "diag.run.backoff_waiting")]
    RunBackoffWaiting,
    #[serde(rename = "diag.power.guard_degraded")]
    PowerGuardDegraded,
    #[serde(rename = "diag.daemon.unavailable")]
    DaemonUnavailable,
    /// The desktop IPC event stream disconnected from `bistre-daemon` after reconnect exhaustion.
    #[serde(rename = "diag.daemon.disconnected")]
    DaemonDisconnected,
    #[serde(rename = "diag.network.destination_blocked")]
    NetworkDestinationBlocked,
    #[serde(rename = "diag.provider.rate_limited")]
    ProviderRateLimited,
    #[serde(rename = "diag.provider.quota_exhausted")]
    ProviderQuotaExhausted,
    #[serde(rename = "diag.provider.stream_interrupted")]
    ProviderStreamInterrupted,
    /// Persistent mode is automatically continuing an interrupted or incomplete reply.
    #[serde(rename = "diag.provider.auto_continuing")]
    ProviderAutoContinuing,
    #[serde(rename = "diag.provider.context_overflow")]
    ProviderContextOverflow,
    #[serde(rename = "diag.provider.request_healed")]
    ProviderRequestHealed,
    #[serde(rename = "diag.tool.stale_read")]
    ToolStaleRead,
    #[serde(rename = "diag.tool.approval_required")]
    ToolApprovalRequired,
    #[serde(rename = "diag.ota.integrity_failed")]
    OtaIntegrityFailed,
    #[serde(rename = "diag.ota.signing_key_missing")]
    OtaSigningKeyMissing,
    #[serde(rename = "diag.wallet.check_unavailable")]
    WalletCheckUnavailable,
    /// The model's price is unknown, so the request cannot be checked against an active cap.
    #[serde(rename = "diag.wallet.price_unknown")]
    WalletPriceUnknown,
    /// The provider reported no usage (stream stopped before its usage frame); the request was
    /// billed from the input estimate plus the output counted locally.
    #[serde(rename = "diag.wallet.usage_estimated")]
    WalletUsageEstimated,
    /// A disk read or write failed (for example after the computer woke from sleep). The
    /// database connection is reopened; trying again usually works.
    #[serde(rename = "diag.storage.io_error")]
    StorageIoError,
    /// A path outside what a tool or import may touch was refused.
    #[serde(rename = "diag.tool.path_denied")]
    ToolPathDenied,
    /// The run reached its step limit while the model still wanted to go on.
    #[serde(rename = "diag.run.step_limit_reached")]
    RunStepLimitReached,
    /// An attachment could not be sent (missing or too large); the model got a note instead.
    #[serde(rename = "diag.attachment.not_sent")]
    AttachmentNotSent,
    /// Live voice could not start the microphone, so the session was ended.
    #[serde(rename = "diag.voice.mic_unavailable")]
    VoiceMicUnavailable,
    /// The reply hit the model's output limit and stopped early; Continue asks for more.
    #[serde(rename = "diag.provider.reply_truncated")]
    ProviderReplyTruncated,
    /// The provider declined or filtered the reply.
    #[serde(rename = "diag.provider.reply_refused")]
    ProviderReplyRefused,
    /// The update manifest is in a format this version cannot read.
    #[serde(rename = "diag.ota.manifest_unsupported")]
    OtaManifestUnsupported,
    /// The release has no update file for this kind of device.
    #[serde(rename = "diag.ota.no_asset_for_platform")]
    OtaNoAssetForPlatform,
    /// The full-text search index is corrupt; search runs as a slower plain scan until rebuilt.
    #[serde(rename = "diag.storage.search_index_corrupt")]
    StorageSearchIndexCorrupt,
    /// A node's parent belongs to another thread (or does not exist).
    #[serde(rename = "diag.storage.parent_thread_mismatch")]
    StorageParentThreadMismatch,
    /// The workspace has hooks in `.bistre/hooks.json` that the user has not approved yet.
    #[serde(rename = "diag.hooks.approval_required")]
    HooksApprovalRequired,
    /// An imported settings file loosens trust or spend limits and requires confirmation.
    #[serde(rename = "diag.import.loosens_safety")]
    ImportLoosensSafety,
    /// The provider this chat or assistant is pinned to is turned off, missing, or has no key.
    #[serde(rename = "diag.provider.pinned_unavailable")]
    ProviderPinnedUnavailable,
    /// A custom provider header is not allowed (reserved, credential, or invalid).
    #[serde(rename = "diag.provider.headers_invalid")]
    ProviderHeadersInvalid,
    /// Saved custom headers were removed because the provider's server address changed.
    #[serde(rename = "diag.provider.headers_cleared")]
    ProviderHeadersCleared,
    /// The custom request body is not a JSON object.
    #[serde(rename = "diag.provider.body_invalid")]
    ProviderBodyInvalid,
    #[serde(rename = "diag.tool.tier_blocked")]
    ToolTierBlocked,
    /// The remote sync snapshot is newer than the local revision; pull first or confirm overwrite.
    #[serde(rename = "diag.sync.conflict")]
    SyncConflict,
    /// Snapshot sync transfer, authentication, or decryption failed.
    #[serde(rename = "diag.sync.failed")]
    SyncFailed,
    /// An MCP server connection, handshake, or JSON-RPC request failed.
    #[serde(rename = "diag.mcp.request_failed")]
    McpRequestFailed,
    #[serde(rename = "diag.internal.error")]
    InternalError,
    /// Unrecognized diagnostic key emitted by a newer protocol peer.
    #[serde(other)]
    Unknown,
}

impl fmt::Display for DiagnosticKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_key())
    }
}

impl std::error::Error for DiagnosticKey {}

impl DiagnosticKey {
    /// Returns the canonical ICU catalog lookup key.
    pub const fn as_key(self) -> &'static str {
        match self {
            Self::Ok => "diag.ok",
            Self::StorageBusy => "diag.storage.busy",
            Self::StorageDiskFull => "diag.storage.disk_full",
            Self::StorageMigrationFailed => "diag.storage.migration_failed",
            Self::StorageNotFound => "diag.storage.not_found",
            Self::CryptoSignatureInvalid => "diag.crypto.signature_invalid",
            Self::CryptoVaultUnavailable => "diag.crypto.vault_unavailable",
            Self::NetworkCaptivePortal => "diag.network.captive_portal",
            Self::ToolEditHashMismatch => "diag.tool.edit_hash_mismatch",
            Self::WalletCeilingExceeded => "diag.wallet.ceiling_exceeded",
            Self::ProviderNotConfigured => "diag.provider.not_configured",
            Self::ProviderModelRequired => "diag.provider.model_required",
            Self::ProviderAuthFailed => "diag.provider.auth_failed",
            Self::ProviderRequestFailed => "diag.provider.request_failed",
            Self::OtaCheckFailed => "diag.ota.check_failed",
            Self::OtaActiveRunsDeferred => "diag.ota.active_runs_deferred",
            Self::OtaManagedExternally => "diag.ota.managed_externally",
            Self::OtaInstallFailed => "diag.ota.install_failed",
            Self::ExportFailed => "diag.export.failed",
            Self::InvalidInput => "diag.validation.invalid_input",
            Self::RuntimeAlreadyRunning => "diag.runtime.already_running",
            Self::RuntimeNotInitialized => "diag.runtime.not_initialized",
            Self::RunIndeterminateHalt => "diag.run.indeterminate_halt",
            Self::RunInterrupted => "diag.run.interrupted",
            Self::RunBackoffWaiting => "diag.run.backoff_waiting",
            Self::PowerGuardDegraded => "diag.power.guard_degraded",
            Self::DaemonUnavailable => "diag.daemon.unavailable",
            Self::DaemonDisconnected => "diag.daemon.disconnected",
            Self::NetworkDestinationBlocked => "diag.network.destination_blocked",
            Self::ProviderRateLimited => "diag.provider.rate_limited",
            Self::ProviderQuotaExhausted => "diag.provider.quota_exhausted",
            Self::ProviderStreamInterrupted => "diag.provider.stream_interrupted",
            Self::ProviderAutoContinuing => "diag.provider.auto_continuing",
            Self::ProviderContextOverflow => "diag.provider.context_overflow",
            Self::ProviderRequestHealed => "diag.provider.request_healed",
            Self::ToolStaleRead => "diag.tool.stale_read",
            Self::ToolApprovalRequired => "diag.tool.approval_required",
            Self::OtaIntegrityFailed => "diag.ota.integrity_failed",
            Self::OtaSigningKeyMissing => "diag.ota.signing_key_missing",
            Self::WalletCheckUnavailable => "diag.wallet.check_unavailable",
            Self::WalletUsageEstimated => "diag.wallet.usage_estimated",
            Self::WalletPriceUnknown => "diag.wallet.price_unknown",
            Self::ToolPathDenied => "diag.tool.path_denied",
            Self::RunStepLimitReached => "diag.run.step_limit_reached",
            Self::AttachmentNotSent => "diag.attachment.not_sent",
            Self::VoiceMicUnavailable => "diag.voice.mic_unavailable",
            Self::ProviderReplyTruncated => "diag.provider.reply_truncated",
            Self::ProviderReplyRefused => "diag.provider.reply_refused",
            Self::OtaManifestUnsupported => "diag.ota.manifest_unsupported",
            Self::OtaNoAssetForPlatform => "diag.ota.no_asset_for_platform",
            Self::StorageIoError => "diag.storage.io_error",
            Self::StorageSearchIndexCorrupt => "diag.storage.search_index_corrupt",
            Self::StorageParentThreadMismatch => "diag.storage.parent_thread_mismatch",
            Self::HooksApprovalRequired => "diag.hooks.approval_required",
            Self::ImportLoosensSafety => "diag.import.loosens_safety",
            Self::ProviderPinnedUnavailable => "diag.provider.pinned_unavailable",
            Self::ProviderHeadersInvalid => "diag.provider.headers_invalid",
            Self::ProviderBodyInvalid => "diag.provider.body_invalid",
            Self::ProviderHeadersCleared => "diag.provider.headers_cleared",
            Self::ToolTierBlocked => "diag.tool.tier_blocked",
            Self::SyncConflict => "diag.sync.conflict",
            Self::SyncFailed => "diag.sync.failed",
            Self::McpRequestFailed => "diag.mcp.request_failed",
            Self::InternalError => "diag.internal.error",
            Self::Unknown => "diag.unknown",
        }
    }
}

/// Typed HTTP retry metadata carried on provider HTTP failure errors.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct HttpRetryMeta {
    pub status: u16,
    pub transient: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl HttpRetryMeta {
    /// Formats a bounded diagnostic detail string for UI display and logs.
    #[must_use]
    pub fn format_detail(&self) -> String {
        let mut detail = format!("http_{}", self.status);
        if self.transient && self.status == 400 {
            detail.push_str(";transient");
        }
        if let Some(ms) = self.retry_after_ms {
            detail.push_str(";retry_after_ms=");
            detail.push_str(&ms.to_string());
        }
        if let Some(reason) = self.reason.as_deref().filter(|r| !r.is_empty()) {
            detail.push_str(";reason=");
            detail.push_str(reason);
        }
        detail
    }
}

/// Structured domain error pairing a typed `DiagnosticKey` with an optional non-localized technical code.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct BistreError {
    pub key: DiagnosticKey,
    pub detail_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_meta: Option<HttpRetryMeta>,
}

impl BistreError {
    pub const fn new(key: DiagnosticKey) -> Self {
        Self {
            key,
            detail_code: None,
            retry_meta: None,
        }
    }

    pub fn with_detail(key: DiagnosticKey, detail_code: impl Into<String>) -> Self {
        Self {
            key,
            detail_code: Some(detail_code.into()),
            retry_meta: None,
        }
    }

    pub fn with_http_retry(key: DiagnosticKey, meta: HttpRetryMeta) -> Self {
        let detail_code = Some(meta.format_detail());
        Self {
            key,
            detail_code,
            retry_meta: Some(meta),
        }
    }
}

impl fmt::Display for BistreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.detail_code {
            Some(code) => write!(f, "{} ({code})", self.key.as_key()),
            None => f.write_str(self.key.as_key()),
        }
    }
}

impl std::error::Error for BistreError {}

impl From<DiagnosticKey> for BistreError {
    fn from(key: DiagnosticKey) -> Self {
        Self::new(key)
    }
}

/// Canonical result alias for Bistre pure-Rust APIs.
pub type BistreResult<T> = Result<T, BistreError>;

/// Universal conversation interaction mode for a thread: `Act` (full replies and tool
/// execution) or `Plan` (read-only analysis, research, and planning).
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum ThreadMode {
    Plan,
    #[serde(other)]
    Act,
}

impl ThreadMode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Act => "act",
            Self::Plan => "plan",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "act" | "chat" | "code" | "build" => Some(Self::Act),
            "plan" => Some(Self::Plan),
            _ => None,
        }
    }
}

impl TryFrom<&str> for ThreadMode {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_thread_mode")
        })
    }
}

/// Role of a canonical DAG node in local conversation history.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum NodeRole {
    System,
    User,
    Assistant,
    Tool,
    #[serde(other)]
    Unknown,
}

impl NodeRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "user",
            Self::Assistant => "assistant",
            Self::Tool => "tool",
            Self::Unknown => "unknown",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "system" => Some(Self::System),
            "user" => Some(Self::User),
            "assistant" => Some(Self::Assistant),
            "tool" => Some(Self::Tool),
            _ => None,
        }
    }
}

impl TryFrom<&str> for NodeRole {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_node_role")
        })
    }
}

/// Runtime health state of the node-local secret vault.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum VaultState {
    /// Vault key is loaded and verified; reads and writes succeed.
    #[default]
    Unlocked,
    /// Provided key does not match the vault check entry; existing vault is preserved intact.
    KeyMismatch,
    /// Vault JSON is malformed or contains an unsupported sealed format version.
    Corrupt,
    /// No vault key is currently available; sealed entries are unreadable and writes fail closed.
    #[serde(other)]
    Locked,
}

/// Live health and telemetry-free diagnostic snapshot of the Rust engine & SQLite WAL store.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct AppHealthSnapshot {
    pub core_version: String,
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
    pub active_runs: u32,
    pub status_key: DiagnosticKey,
    #[serde(default)]
    pub vault_state: VaultState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vault_detail: Option<String>,
}

pub use settings::TrustPreset;

pub mod events;
pub use events::{
    BackgroundTaskRecord, BackgroundTaskStatus, CursorEventRecord, DaemonEventFrame,
    DaemonRpcRequest, DaemonRpcResponse, EngineEvent, EventStreamCursor, GoalStatus,
    IPC_PROTOCOL_VERSION, SequencedEngineEvent, ToolApprovalDecision, ToolApprovalResponse,
};

/// Locks `mutex`, recovering the inner value if a previous holder panicked (`clippy.toml` bans raw `Mutex::lock`).
pub fn lock_or_recover<'a, T>(
    mutex: &'a std::sync::Mutex<T>,
    what: &'static str,
) -> std::sync::MutexGuard<'a, T> {
    #[expect(clippy::disallowed_methods, reason = "the single sanctioned lock site")]
    let result = mutex.lock();
    result.unwrap_or_else(|poisoned| {
        tracing::error!(lock = what, "mutex poisoned; recovering its data");
        poisoned.into_inner()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn money_micros_and_diagnostic_keys() -> Result<(), Box<dyn std::error::Error>> {
        assert_eq!(MoneyMicros::from_micros(1_000_000).as_micros(), 1_000_000);
        assert_eq!(
            MoneyMicros(i64::MAX).saturating_add(MoneyMicros(1)),
            MoneyMicros(i64::MAX)
        );
        assert_eq!(
            serde_json::to_string(&DiagnosticKey::StorageDiskFull)?,
            "\"diag.storage.disk_full\""
        );
        assert_eq!(
            DiagnosticKey::CryptoSignatureInvalid.to_string(),
            "diag.crypto.signature_invalid"
        );
        assert_eq!(
            serde_json::to_string(&DiagnosticKey::McpRequestFailed)?,
            "\"diag.mcp.request_failed\""
        );
        assert_eq!(
            DiagnosticKey::McpRequestFailed.to_string(),
            "diag.mcp.request_failed"
        );
        Ok(())
    }

    #[test]
    fn unknown_wire_enum_variants_decode_to_fallbacks() -> Result<(), Box<dyn std::error::Error>> {
        let diag: DiagnosticKey = serde_json::from_str("\"diag.future.feature\"")?;
        assert_eq!(diag, DiagnosticKey::Unknown);
        assert_eq!(diag.as_key(), "diag.unknown");

        let ev: EngineEvent =
            serde_json::from_str(r#"{"kind":"future_event_kind","extra_field":42}"#)?;
        assert_eq!(ev, EngineEvent::Unknown);
        assert_eq!(ev.without_content(), EngineEvent::Unknown);

        let frame_without_epoch: DaemonEventFrame =
            serde_json::from_str(r#"{"protocol_version":2,"cursor":9,"event":{"kind":"future"}}"#)?;
        assert_eq!(frame_without_epoch.daemon_epoch, 0);
        assert_eq!(frame_without_epoch.cursor, 9);
        assert_eq!(frame_without_epoch.event, Some(EngineEvent::Unknown));

        let frame_with_epoch: DaemonEventFrame = serde_json::from_str(
            r#"{"protocol_version":2,"daemon_epoch":77,"cursor":10,"event":null}"#,
        )?;
        assert_eq!(frame_with_epoch.daemon_epoch, 77);
        assert_eq!(frame_with_epoch.cursor, 10);
        Ok(())
    }

    #[test]
    fn storage_file_category_serde_and_parse_round_trip() -> Result<(), Box<dyn std::error::Error>>
    {
        let cases = [
            (StorageFileCategory::Database, "database"),
            (StorageFileCategory::Attachments, "attachments"),
            (StorageFileCategory::Media, "media"),
            (StorageFileCategory::Updates, "updates"),
            (StorageFileCategory::Cache, "cache"),
            (StorageFileCategory::Other, "other"),
        ];
        for (variant, expected_wire) in cases {
            assert_eq!(variant.as_str(), expected_wire);
            assert_eq!(StorageFileCategory::parse(expected_wire), variant);
            let encoded = serde_json::to_string(&variant)?;
            assert_eq!(encoded, format!("\"{expected_wire}\""));
            let decoded: StorageFileCategory = serde_json::from_str(&encoded)?;
            assert_eq!(decoded, variant);
        }
        assert_eq!(
            StorageFileCategory::parse("  UPDATES "),
            StorageFileCategory::Updates
        );
        assert_eq!(
            StorageFileCategory::parse("unknown_future_bucket"),
            StorageFileCategory::Other
        );
        let fallback: StorageFileCategory = serde_json::from_str("\"future_bucket\"")?;
        assert_eq!(fallback, StorageFileCategory::Other);
        Ok(())
    }
}
