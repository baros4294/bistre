//! Wire types, slice bitmask constants, typed commands, and projected snapshots
//! for the Rust-owned `ShellState` reducer.

use serde::{Deserialize, Serialize};

/// Schema version for serialized `ShellStateSnapshot` and `ShellStateDelta` payloads.
pub const SHELL_STATE_SCHEMA_VERSION: u32 = 1;

/// Slice bitmask flags indicating which thin-glass UI slices changed after a command.
pub const SLICE_HEADER: u32 = 1 << 0;
pub const SLICE_SIDEBAR: u32 = 1 << 1;
pub const SLICE_SIDEBAR_LIST: u32 = 1 << 2;
pub const SLICE_FEED: u32 = 1 << 3;
pub const SLICE_COMPOSER: u32 = 1 << 4;
pub const SLICE_WORKSPACE: u32 = 1 << 5;
pub const SLICE_PANES: u32 = 1 << 6;
pub const SLICE_MODAL: u32 = 1 << 7;
pub const SLICE_SETTINGS: u32 = 1 << 8;
pub const SLICE_WINDOW_TITLE: u32 = 1 << 9;
pub const SLICE_MODEL_PICKER: u32 = 1 << 10;
pub const SLICE_APPEARANCE: u32 = 1 << 11;
pub const SLICE_CONTEXT_USAGE: u32 = 1 << 12;
pub const SLICE_ALL: u32 = (1 << 13) - 1;

/// Engine boot lifecycle state projected to the shell glass.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ShellBootState {
    Ready,
    Failed,
    #[default]
    #[serde(other)]
    Loading,
}

/// Active sidebar tab.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ShellSidebarTab {
    Assistant,
    #[default]
    #[serde(other)]
    Chat,
}

/// Target scope for setting or clearing a diagnostic banner.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ShellDiagnosticScope {
    Global,
    Settings,
    #[default]
    #[serde(other)]
    Thread,
}

/// Minimal provider summary needed for active provider/model resolution and readiness.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellProviderInput {
    pub id: String,
    pub default_model: String,
    pub is_enabled: bool,
    pub is_ready: bool,
}

/// Minimal assistant summary needed for resolution and sidebar filtering.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellAssistantInput {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub role_subtitle: String,
    #[serde(default)]
    pub badge_code: String,
    #[serde(default)]
    pub default_provider_id: String,
    #[serde(default)]
    pub default_model_id: String,
}

/// Minimal thread summary needed for ordering, filtering, and provider/model override resolution.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellThreadInput {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub topic: String,
    #[serde(default = "default_thread_mode")]
    pub mode: String,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub updated_at_ms: i64,
    #[serde(default)]
    pub assistant_id: String,
    #[serde(default)]
    pub provider_id_override: String,
    #[serde(default)]
    pub model_id_override: String,
}

fn default_thread_mode() -> String {
    "act".to_owned()
}

/// Minimal pinned-node summary for sidebar search filtering.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellPinnedNodeInput {
    pub id: String,
    pub content: String,
}

/// Minimal agent-run summary matching #632 active run projection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellRunInput {
    pub thread_id: String,
    pub is_active: bool,
    #[serde(default)]
    pub is_subagent: bool,
}

/// Global default provider/model settings from `settings.default_models`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellDefaultModelsInput {
    #[serde(default)]
    pub global_provider_id: String,
    #[serde(default)]
    pub global_model_id: String,
}

/// Relevant shell settings fields for resolution and appearance sync.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Wire DTO mirrors independent boolean user preferences."
)]
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellSettingsInput {
    #[serde(default)]
    pub active_provider_id: String,
    #[serde(default)]
    pub active_model_id: String,
    #[serde(default = "default_theme")]
    pub theme: String,
    #[serde(default)]
    pub accent_preset: String,
    #[serde(default)]
    pub custom_accent_hex: String,
    #[serde(default)]
    pub reduce_motion_override: bool,
    #[serde(default)]
    pub send_on_enter: bool,
    #[serde(default)]
    pub show_token_metrics: bool,
    #[serde(default = "default_true")]
    pub sidebar_open: bool,
    #[serde(default)]
    pub mask_window_title: bool,
}

fn default_theme() -> String {
    "day".to_owned()
}

const fn default_true() -> bool {
    true
}

/// Model capability metadata for composer readiness and controls.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellModelCapabilityInput {
    #[serde(default)]
    pub provider_id: String,
    #[serde(default)]
    pub model_id: String,
    #[serde(default)]
    pub context_limit: Option<u32>,
    #[serde(default)]
    pub supports_vision: bool,
    #[serde(default)]
    pub supports_tools: bool,
    #[serde(default)]
    pub supports_thinking: bool,
}

/// Parsed diagnostic banner state owned by Rust.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellDiagnostic {
    pub diagnostic_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// Per-thread retry backoff state projected to composer and banner slices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellBackoff {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attempt: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason_detail: Option<String>,
}

/// Projected composer readiness and active capability flags.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Wire DTO projects independent composer capability and readiness booleans."
)]
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellComposerReadiness {
    pub has_configured_provider: bool,
    pub can_submit: bool,
    pub is_streaming: bool,
    pub is_switching_thread: bool,
    pub active_thread_mode: String,
    pub pending_steering_count: u32,
    pub has_active_diagnostic: bool,
    pub has_active_backoff: bool,
    pub supports_vision: bool,
    pub supports_tools: bool,
    pub supports_thinking: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_context_limit: Option<u32>,
}

/// Projected sidebar threads, pinned items, and assistants view state.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellSidebarView {
    pub sidebar_open: bool,
    pub sidebar_tab: ShellSidebarTab,
    pub filter_query: String,
    pub ordered_thread_ids: Vec<String>,
    pub filtered_thread_ids: Vec<String>,
    pub pinned_thread_ids: Vec<String>,
    pub filtered_pinned_node_ids: Vec<String>,
    pub filtered_assistant_ids: Vec<String>,
}

/// Projected shell banner, run status, diagnostic, and crash-report state.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Wire DTO projects independent shell status and run-banner flags."
)]
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellBannerState {
    pub boot_state: ShellBootState,
    pub safe_mode: bool,
    pub low_memory_mode: bool,
    pub event_stream_disconnected: bool,
    pub is_active_thread_streaming: bool,
    pub background_streaming_count: u32,
    pub has_any_active_run: bool,
    pub active_run_count: u32,
    pub streaming_thread_ids: Vec<String>,
    pub unread_done_thread_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_diagnostic: Option<ShellDiagnostic>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings_diagnostic: Option<ShellDiagnostic>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_backoff: Option<ShellBackoff>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_crash_report: Option<String>,
}

/// Projected chrome panel and modal visibility state.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Wire DTO projects independent chrome panel and overlay visibility booleans."
)]
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellChromeState {
    pub settings_open: bool,
    pub settings_opened_explicitly: bool,
    pub settings_tab: String,
    pub workbench_open: bool,
    pub workbench_tab: String,
    pub search_panel_open: bool,
    pub global_search_open: bool,
    pub command_palette_open: bool,
    pub pinned_panel_open: bool,
    pub rewind_menu_open: bool,
}

/// Complete atomic snapshot of Rust-owned shell state.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ShellStateSnapshot {
    pub schema_version: u32,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_thread_id: Option<String>,
    pub active_assistant_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_provider_id: Option<String>,
    pub active_model_id: String,
    pub ready_provider_count: u32,
    pub has_configured_provider: bool,
    pub active_thread_mode: String,
    pub active_thread_spend_micros: i64,
    pub mask_window_title: bool,
    pub reduce_motion: bool,
    pub sidebar: ShellSidebarView,
    pub composer: ShellComposerReadiness,
    pub banner: ShellBannerState,
    pub chrome: ShellChromeState,
}

/// Deterministic delta returned by every `ShellReducer::dispatch` call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellStateDelta {
    pub schema_version: u32,
    pub revision: u64,
    pub changed_slices: u32,
    pub snapshot: ShellStateSnapshot,
}

/// Typed shell intents/commands dispatched from Dart thin glass into Rust `ShellReducer`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum ShellCommand {
    SyncCatalog {
        providers: Vec<ShellProviderInput>,
        assistants: Vec<ShellAssistantInput>,
        default_models: ShellDefaultModelsInput,
        #[serde(default)]
        fallback_assistant_id: Option<String>,
    },
    SyncThreads {
        threads: Vec<ShellThreadInput>,
        #[serde(default)]
        active_thread_id: Option<String>,
        #[serde(default)]
        pinned_nodes: Vec<ShellPinnedNodeInput>,
        #[serde(default)]
        partial_thread_spend_micros: Option<i64>,
        #[serde(default)]
        loaded_nodes_spend_micros: i64,
    },
    UpsertThread {
        thread: ShellThreadInput,
        #[serde(default)]
        reorder: bool,
    },
    RemoveThread {
        thread_id: String,
    },
    SetActiveThread {
        #[serde(default)]
        thread_id: Option<String>,
        #[serde(default)]
        switching: bool,
    },
    SetSwitchingThread {
        switching: bool,
    },
    SyncSettings {
        settings: ShellSettingsInput,
        #[serde(default)]
        system_is_dark: bool,
    },
    SyncRuns {
        runs: Vec<ShellRunInput>,
        #[serde(default)]
        pending_start_thread_ids: Vec<String>,
        #[serde(default)]
        unread_done_thread_ids: Vec<String>,
        #[serde(default)]
        pending_steering_count: u32,
        #[serde(default)]
        event_stream_disconnected: bool,
    },
    SetBootState {
        boot_state: ShellBootState,
        #[serde(default)]
        safe_mode: Option<bool>,
        #[serde(default)]
        low_memory_mode: Option<bool>,
    },
    SetCrashReport {
        #[serde(default)]
        report: Option<String>,
    },
    SetDiagnostic {
        scope: ShellDiagnosticScope,
        #[serde(default)]
        thread_id: Option<String>,
        raw_error: String,
        #[serde(default)]
        explicit_detail: Option<String>,
        #[serde(default)]
        explicit_reason: Option<String>,
    },
    ClearDiagnostic {
        scope: ShellDiagnosticScope,
        #[serde(default)]
        thread_id: Option<String>,
    },
    SetBackoff {
        thread_id: String,
        #[serde(default)]
        retry_at_ms: Option<i64>,
        #[serde(default)]
        attempt: Option<u32>,
        #[serde(default)]
        reason_detail: Option<String>,
    },
    ClearBackoff {
        thread_id: String,
    },
    SetSidebarFilter {
        query: String,
    },
    SetSidebarTab {
        tab: ShellSidebarTab,
    },
    SetSidebarOpen {
        open: bool,
    },
    SetChromePanel {
        #[serde(default)]
        settings_open: Option<bool>,
        #[serde(default)]
        settings_opened_explicitly: Option<bool>,
        #[serde(default)]
        settings_tab: Option<String>,
        #[serde(default)]
        workbench_open: Option<bool>,
        #[serde(default)]
        workbench_tab: Option<String>,
        #[serde(default)]
        search_panel_open: Option<bool>,
        #[serde(default)]
        global_search_open: Option<bool>,
        #[serde(default)]
        command_palette_open: Option<bool>,
        #[serde(default)]
        pinned_panel_open: Option<bool>,
        #[serde(default)]
        rewind_menu_open: Option<bool>,
    },
    SetModelCapabilities {
        capabilities: ShellModelCapabilityInput,
    },
    ClearThreadData {
        thread_id: String,
    },
}
