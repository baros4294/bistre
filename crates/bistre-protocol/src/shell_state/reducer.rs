//! Pure, deterministic `ShellReducer` state container and command dispatcher.

use std::collections::BTreeMap;

use super::diag::build_diagnostic;
use super::projection::{diff_snapshots, sort_threads_canonical};
use super::types::{
    SHELL_STATE_SCHEMA_VERSION, SLICE_APPEARANCE, ShellAssistantInput, ShellBackoff,
    ShellBootState, ShellChromeState, ShellCommand, ShellDefaultModelsInput, ShellDiagnostic,
    ShellDiagnosticScope, ShellModelCapabilityInput, ShellPinnedNodeInput, ShellProviderInput,
    ShellRunInput, ShellSettingsInput, ShellSidebarTab, ShellStateDelta, ShellStateSnapshot,
    ShellThreadInput,
};

pub(super) const DEFAULT_ASSISTANT_ID: &str = "default_assistant";

#[derive(Debug, PartialEq, Eq)]
struct AppearanceFingerprint {
    theme: String,
    accent_preset: String,
    custom_accent_hex: String,
    system_is_dark: bool,
    reduce_motion: bool,
    low_memory: bool,
}

/// Authoritative in-memory Rust reducer for Bistre's shell state.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Authoritative reducer stores independent shell mode and visibility flags."
)]
#[derive(Debug, Clone)]
pub struct ShellReducer {
    pub(super) revision: u64,
    pub(super) providers: Vec<ShellProviderInput>,
    pub(super) assistants: Vec<ShellAssistantInput>,
    pub(super) default_models: ShellDefaultModelsInput,
    pub(super) fallback_assistant_id: String,
    pub(super) threads: Vec<ShellThreadInput>,
    pub(super) active_thread_id: Option<String>,
    pub(super) is_switching_thread: bool,
    pub(super) pinned_nodes: Vec<ShellPinnedNodeInput>,
    pub(super) partial_thread_spend_micros: Option<i64>,
    pub(super) loaded_nodes_spend_micros: i64,
    pub(super) settings: ShellSettingsInput,
    pub(super) system_is_dark: bool,
    pub(super) runs: Vec<ShellRunInput>,
    pub(super) pending_start_thread_ids: Vec<String>,
    pub(super) unread_done_thread_ids: Vec<String>,
    pub(super) pending_steering_count: u32,
    pub(super) event_stream_disconnected: bool,
    pub(super) boot_state: ShellBootState,
    pub(super) safe_mode: bool,
    pub(super) low_memory_mode: bool,
    pub(super) pending_crash_report: Option<String>,
    pub(super) global_diagnostic: Option<ShellDiagnostic>,
    pub(super) settings_diagnostic: Option<ShellDiagnostic>,
    pub(super) diagnostics_by_thread: BTreeMap<String, ShellDiagnostic>,
    pub(super) backoff_by_thread: BTreeMap<String, ShellBackoff>,
    pub(super) sidebar_open: bool,
    pub(super) sidebar_tab: ShellSidebarTab,
    pub(super) sidebar_filter_query: String,
    pub(super) chrome: ShellChromeState,
    pub(super) capabilities: ShellModelCapabilityInput,
    last_snapshot: ShellStateSnapshot,
}

impl Default for ShellReducer {
    fn default() -> Self {
        Self::new()
    }
}

impl ShellReducer {
    /// Creates a fresh reducer with canonical defaults and initial snapshot at revision 0.
    #[must_use]
    pub fn new() -> Self {
        let mut reducer = Self {
            revision: 0,
            providers: Vec::new(),
            assistants: Vec::new(),
            default_models: ShellDefaultModelsInput::default(),
            fallback_assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
            threads: Vec::new(),
            active_thread_id: None,
            is_switching_thread: false,
            pinned_nodes: Vec::new(),
            partial_thread_spend_micros: None,
            loaded_nodes_spend_micros: 0,
            settings: ShellSettingsInput {
                theme: "day".to_owned(),
                sidebar_open: true,
                ..ShellSettingsInput::default()
            },
            system_is_dark: false,
            runs: Vec::new(),
            pending_start_thread_ids: Vec::new(),
            unread_done_thread_ids: Vec::new(),
            pending_steering_count: 0,
            event_stream_disconnected: false,
            boot_state: ShellBootState::Loading,
            safe_mode: false,
            low_memory_mode: false,
            pending_crash_report: None,
            global_diagnostic: None,
            settings_diagnostic: None,
            diagnostics_by_thread: BTreeMap::new(),
            backoff_by_thread: BTreeMap::new(),
            sidebar_open: true,
            sidebar_tab: ShellSidebarTab::Chat,
            sidebar_filter_query: String::new(),
            chrome: ShellChromeState {
                settings_tab: "providers".to_owned(),
                workbench_tab: "work".to_owned(),
                ..ShellChromeState::default()
            },
            capabilities: ShellModelCapabilityInput::default(),
            last_snapshot: ShellStateSnapshot::default(),
        };
        reducer.last_snapshot = reducer.project_snapshot(0);
        reducer
    }

    /// Returns the latest materialized shell snapshot without mutating state.
    #[must_use]
    pub fn snapshot(&self) -> ShellStateSnapshot {
        self.last_snapshot.clone()
    }

    /// Dispatches one typed `ShellCommand`, recomputes the snapshot, and returns
    /// an atomic `ShellStateDelta` carrying the exact `changed_slices` bitmask.
    pub fn dispatch(&mut self, cmd: ShellCommand) -> ShellStateDelta {
        self.commit_mutation(|this| this.apply_command(cmd))
    }

    pub(super) fn commit_mutation(&mut self, mutate: impl FnOnce(&mut Self)) -> ShellStateDelta {
        let appearance_before = self.appearance_fingerprint();
        mutate(self);
        let next_rev = self.revision.saturating_add(1);
        let next = self.project_snapshot(next_rev);
        let mut changed_slices = diff_snapshots(&self.last_snapshot, &next);
        if !self.matches_appearance(&appearance_before) {
            changed_slices |= SLICE_APPEARANCE;
        }
        let snapshot = if changed_slices == 0 {
            self.last_snapshot.clone()
        } else {
            self.revision = next_rev;
            self.last_snapshot = next.clone();
            next
        };
        ShellStateDelta {
            schema_version: SHELL_STATE_SCHEMA_VERSION,
            revision: self.revision,
            changed_slices,
            snapshot,
        }
    }

    fn appearance_fingerprint(&self) -> AppearanceFingerprint {
        AppearanceFingerprint {
            theme: self.settings.theme.clone(),
            accent_preset: self.settings.accent_preset.clone(),
            custom_accent_hex: self.settings.custom_accent_hex.clone(),
            system_is_dark: self.system_is_dark,
            reduce_motion: self.safe_mode || self.settings.reduce_motion_override,
            low_memory: self.low_memory_mode || self.safe_mode,
        }
    }

    fn matches_appearance(&self, prev: &AppearanceFingerprint) -> bool {
        self.settings.theme == prev.theme
            && self.settings.accent_preset == prev.accent_preset
            && self.settings.custom_accent_hex == prev.custom_accent_hex
            && self.system_is_dark == prev.system_is_dark
            && (self.safe_mode || self.settings.reduce_motion_override) == prev.reduce_motion
            && (self.low_memory_mode || self.safe_mode) == prev.low_memory
    }

    fn apply_command(&mut self, cmd: ShellCommand) {
        match cmd {
            ShellCommand::SyncCatalog {
                providers,
                assistants,
                default_models,
                fallback_assistant_id,
            } => {
                self.providers = providers;
                self.assistants = assistants;
                self.default_models = default_models;
                if let Some(aid) = fallback_assistant_id
                    && !aid.trim().is_empty()
                {
                    self.fallback_assistant_id = aid;
                }
            }
            ShellCommand::SyncThreads {
                threads,
                active_thread_id,
                pinned_nodes,
                partial_thread_spend_micros,
                loaded_nodes_spend_micros,
            } => {
                self.threads = threads;
                self.active_thread_id = active_thread_id;
                self.pinned_nodes = pinned_nodes;
                self.partial_thread_spend_micros = partial_thread_spend_micros;
                self.loaded_nodes_spend_micros = loaded_nodes_spend_micros;
            }
            ShellCommand::UpsertThread { thread, reorder } => {
                if let Some(slot) = self.threads.iter_mut().find(|t| t.id == thread.id) {
                    *slot = thread;
                } else {
                    self.threads.push(thread);
                }
                if reorder {
                    sort_threads_canonical(&mut self.threads);
                }
            }
            ShellCommand::RemoveThread { thread_id } => {
                self.threads.retain(|t| t.id != thread_id);
                if self.active_thread_id.as_deref() == Some(thread_id.as_str()) {
                    self.active_thread_id = None;
                }
                self.diagnostics_by_thread.remove(&thread_id);
                self.backoff_by_thread.remove(&thread_id);
            }
            ShellCommand::SetActiveThread {
                thread_id,
                switching,
            } => {
                self.active_thread_id = thread_id;
                self.is_switching_thread = switching;
            }
            ShellCommand::SetSwitchingThread { switching } => {
                self.is_switching_thread = switching;
            }
            ShellCommand::SyncSettings {
                settings,
                system_is_dark,
            } => {
                self.sidebar_open = settings.sidebar_open;
                self.settings = settings;
                self.system_is_dark = system_is_dark;
            }
            other => self.apply_runtime_or_diag_command(other),
        }
    }

    fn apply_runtime_or_diag_command(&mut self, cmd: ShellCommand) {
        match cmd {
            ShellCommand::SyncRuns {
                runs,
                pending_start_thread_ids,
                unread_done_thread_ids,
                pending_steering_count,
                event_stream_disconnected,
            } => {
                self.runs = runs;
                self.pending_start_thread_ids = pending_start_thread_ids;
                self.unread_done_thread_ids = unread_done_thread_ids;
                self.pending_steering_count = pending_steering_count;
                self.event_stream_disconnected = event_stream_disconnected;
            }
            ShellCommand::SetBootState {
                boot_state,
                safe_mode,
                low_memory_mode,
            } => {
                self.boot_state = boot_state;
                if let Some(sm) = safe_mode {
                    self.safe_mode = sm;
                }
                if let Some(lm) = low_memory_mode {
                    self.low_memory_mode = lm;
                }
            }
            ShellCommand::SetCrashReport { report } => {
                self.pending_crash_report = report
                    .map(|r| r.trim().to_owned())
                    .filter(|r| !r.is_empty());
            }
            ShellCommand::SetDiagnostic {
                scope,
                thread_id,
                raw_error,
                explicit_detail,
                explicit_reason,
            } => {
                let diag = build_diagnostic(&raw_error, explicit_detail, explicit_reason);
                match scope {
                    ShellDiagnosticScope::Settings => self.settings_diagnostic = Some(diag),
                    ShellDiagnosticScope::Global => self.global_diagnostic = Some(diag),
                    ShellDiagnosticScope::Thread => {
                        if let Some(tid) = thread_id.or_else(|| self.active_thread_id.clone()) {
                            self.diagnostics_by_thread.insert(tid, diag);
                        } else {
                            self.global_diagnostic = Some(diag);
                        }
                    }
                }
            }
            ShellCommand::ClearDiagnostic { scope, thread_id } => match scope {
                ShellDiagnosticScope::Settings => self.settings_diagnostic = None,
                ShellDiagnosticScope::Global => self.global_diagnostic = None,
                ShellDiagnosticScope::Thread => {
                    if let Some(tid) = thread_id.as_deref().or(self.active_thread_id.as_deref()) {
                        self.diagnostics_by_thread.remove(tid);
                    }
                    self.global_diagnostic = None;
                }
            },
            ShellCommand::SetBackoff {
                thread_id,
                retry_at_ms,
                attempt,
                reason_detail,
            } => {
                self.backoff_by_thread.insert(
                    thread_id,
                    ShellBackoff {
                        retry_at_ms,
                        attempt,
                        reason_detail,
                    },
                );
            }
            ShellCommand::ClearBackoff { thread_id } => {
                self.backoff_by_thread.remove(&thread_id);
            }
            ShellCommand::ClearThreadData { thread_id } => {
                self.diagnostics_by_thread.remove(&thread_id);
                self.backoff_by_thread.remove(&thread_id);
            }
            other => self.apply_ui_command(other),
        }
    }

    fn apply_ui_command(&mut self, cmd: ShellCommand) {
        match cmd {
            ShellCommand::SetSidebarFilter { query } => {
                self.sidebar_filter_query = query;
            }
            ShellCommand::SetSidebarTab { tab } => {
                self.sidebar_tab = tab;
            }
            ShellCommand::SetSidebarOpen { open } => {
                self.sidebar_open = open;
            }
            ShellCommand::SetChromePanel {
                settings_open,
                settings_opened_explicitly,
                settings_tab,
                workbench_open,
                workbench_tab,
                search_panel_open,
                global_search_open,
                command_palette_open,
                pinned_panel_open,
                rewind_menu_open,
            } => {
                if let Some(v) = settings_open {
                    self.chrome.settings_open = v;
                }
                if let Some(v) = settings_opened_explicitly {
                    self.chrome.settings_opened_explicitly = v;
                }
                if let Some(v) = settings_tab {
                    self.chrome.settings_tab = v;
                }
                if let Some(v) = workbench_open {
                    self.chrome.workbench_open = v;
                }
                if let Some(v) = workbench_tab {
                    self.chrome.workbench_tab = v;
                }
                if let Some(v) = search_panel_open {
                    self.chrome.search_panel_open = v;
                }
                if let Some(v) = global_search_open {
                    self.chrome.global_search_open = v;
                }
                if let Some(v) = command_palette_open {
                    self.chrome.command_palette_open = v;
                }
                if let Some(v) = pinned_panel_open {
                    self.chrome.pinned_panel_open = v;
                }
                if let Some(v) = rewind_menu_open {
                    self.chrome.rewind_menu_open = v;
                }
            }
            ShellCommand::SetModelCapabilities { capabilities } => {
                self.capabilities = capabilities;
            }
            _ => {}
        }
    }
}
