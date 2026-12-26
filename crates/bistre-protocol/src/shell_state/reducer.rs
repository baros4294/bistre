//! Pure, deterministic `ShellReducer` implementation and diagnostic parser.

use std::collections::{BTreeMap, BTreeSet};

use super::types::{
    SHELL_STATE_SCHEMA_VERSION, SLICE_APPEARANCE, SLICE_COMPOSER, SLICE_CONTEXT_USAGE, SLICE_FEED,
    SLICE_HEADER, SLICE_MODAL, SLICE_MODEL_PICKER, SLICE_PANES, SLICE_SETTINGS, SLICE_SIDEBAR,
    SLICE_SIDEBAR_LIST, SLICE_WINDOW_TITLE, SLICE_WORKSPACE, ShellAssistantInput, ShellBackoff,
    ShellBannerState, ShellBootState, ShellChromeState, ShellCommand, ShellComposerReadiness,
    ShellDefaultModelsInput, ShellDiagnostic, ShellDiagnosticScope, ShellModelCapabilityInput,
    ShellPinnedNodeInput, ShellProviderInput, ShellRunInput, ShellSettingsInput, ShellSidebarTab,
    ShellSidebarView, ShellStateDelta, ShellStateSnapshot, ShellThreadInput,
};

const DEFAULT_ASSISTANT_ID: &str = "default_assistant";
const DEFAULT_DIAGNOSTIC_KEY: &str = "diag.internal.error";

/// Extracts `(diagnostic_key, detail, reason)` from a raw error or diagnostic string.
#[must_use]
pub fn extract_diagnostic_fields(raw: &str) -> (String, Option<String>, Option<String>) {
    let Some((start, end)) = find_diag_key_span(raw) else {
        return (DEFAULT_DIAGNOSTIC_KEY.to_owned(), None, None);
    };
    let Some(key_slice) = raw.get(start..end) else {
        return (DEFAULT_DIAGNOSTIC_KEY.to_owned(), None, None);
    };
    let diagnostic_key = key_slice.to_owned();
    let detail = extract_diag_detail(raw, start, end);
    let reason = detail.as_deref().and_then(extract_diag_reason);
    (diagnostic_key, detail, reason)
}

fn is_diag_char(b: u8) -> bool {
    b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'.'
}

fn is_word_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn find_diag_key_span(raw: &str) -> Option<(usize, usize)> {
    let bytes = raw.as_bytes();
    let mut idx = 0;
    while let Some(rel) = raw.get(idx..).and_then(|s| s.find("diag.")) {
        let start = idx + rel;
        let boundary_ok = start == 0 || bytes.get(start - 1).is_none_or(|&b| !is_word_char(b));
        let mut end = start + 5;
        while bytes.get(end).is_some_and(|&b| is_diag_char(b)) {
            end += 1;
        }
        if boundary_ok && end > start + 5 {
            return Some((start, end));
        }
        idx = start + 5;
    }
    None
}

fn extract_diag_detail(raw: &str, key_start: usize, key_end: usize) -> Option<String> {
    let rest = raw.get(key_end..)?;
    let (after_delim, open_paren_delim) = if let Some(s) = rest.strip_prefix(':') {
        (s, false)
    } else if let Some(s) = rest.strip_prefix(" (") {
        (s, true)
    } else {
        let s = rest.strip_prefix("\t(")?;
        (s, true)
    };
    let line = after_delim.split(['\r', '\n']).next().unwrap_or_default();
    let wrapped =
        open_paren_delim || (key_start > 0 && raw.as_bytes().get(key_start - 1) == Some(&b'('));
    let mut trimmed = line.trim();
    if wrapped && let Some(stripped) = trimmed.strip_suffix(')') {
        trimmed = stripped.trim();
    }
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

fn extract_diag_reason(detail: &str) -> Option<String> {
    for part in detail.split(';') {
        if let Some(val) = part.strip_prefix("reason=") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

/// Authoritative in-memory Rust reducer for Bistre's shell state.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Authoritative reducer stores independent shell mode and visibility flags."
)]
#[derive(Debug, Clone)]
pub struct ShellReducer {
    revision: u64,
    providers: Vec<ShellProviderInput>,
    assistants: Vec<ShellAssistantInput>,
    default_models: ShellDefaultModelsInput,
    fallback_assistant_id: String,
    threads: Vec<ShellThreadInput>,
    active_thread_id: Option<String>,
    is_switching_thread: bool,
    pinned_nodes: Vec<ShellPinnedNodeInput>,
    partial_thread_spend_micros: Option<i64>,
    loaded_nodes_spend_micros: i64,
    settings: ShellSettingsInput,
    system_is_dark: bool,
    runs: Vec<ShellRunInput>,
    pending_start_thread_ids: Vec<String>,
    unread_done_thread_ids: Vec<String>,
    pending_steering_count: u32,
    event_stream_disconnected: bool,
    boot_state: ShellBootState,
    safe_mode: bool,
    low_memory_mode: bool,
    pending_crash_report: Option<String>,
    global_diagnostic: Option<ShellDiagnostic>,
    settings_diagnostic: Option<ShellDiagnostic>,
    diagnostics_by_thread: BTreeMap<String, ShellDiagnostic>,
    backoff_by_thread: BTreeMap<String, ShellBackoff>,
    sidebar_open: bool,
    sidebar_tab: ShellSidebarTab,
    sidebar_filter_query: String,
    chrome: ShellChromeState,
    capabilities: ShellModelCapabilityInput,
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
        let appearance_before = self.appearance_fingerprint();
        self.apply_command(cmd);
        let next_rev = self.revision.saturating_add(1);
        let mut next = self.project_snapshot(next_rev);
        let mut changed_slices = diff_snapshots(&self.last_snapshot, &next);
        if self.appearance_fingerprint() != appearance_before {
            changed_slices |= SLICE_APPEARANCE;
        }
        if changed_slices == 0 {
            next.revision = self.revision;
        } else {
            self.revision = next_rev;
            self.last_snapshot = next.clone();
        }
        ShellStateDelta {
            schema_version: SHELL_STATE_SCHEMA_VERSION,
            revision: self.revision,
            changed_slices,
            snapshot: self.last_snapshot.clone(),
        }
    }

    fn appearance_fingerprint(&self) -> (String, String, String, bool, bool, bool) {
        (
            self.settings.theme.clone(),
            self.settings.accent_preset.clone(),
            self.settings.custom_accent_hex.clone(),
            self.system_is_dark,
            self.safe_mode || self.settings.reduce_motion_override,
            self.low_memory_mode || self.safe_mode,
        )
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
            other => self.apply_ui_or_diag_command(other),
        }
    }

    fn apply_ui_or_diag_command(&mut self, cmd: ShellCommand) {
        match cmd {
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
                let (diagnostic_key, parsed_detail, parsed_reason) =
                    extract_diagnostic_fields(&raw_error);
                let detail = explicit_detail.or(parsed_detail);
                let reason = explicit_reason
                    .or(parsed_reason)
                    .or_else(|| detail.as_deref().and_then(extract_diag_reason));
                let diag = ShellDiagnostic {
                    diagnostic_key,
                    detail,
                    reason,
                };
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
                    if let Some(tid) = thread_id.or_else(|| self.active_thread_id.clone()) {
                        self.diagnostics_by_thread.remove(&tid);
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
            ShellCommand::ClearThreadData { thread_id } => {
                self.diagnostics_by_thread.remove(&thread_id);
                self.backoff_by_thread.remove(&thread_id);
            }
            _ => {}
        }
    }

    fn active_thread(&self) -> Option<&ShellThreadInput> {
        let tid = self.active_thread_id.as_deref()?;
        self.threads.iter().find(|t| t.id == tid)
    }

    fn find_provider(&self, raw_id: &str, require_enabled: bool) -> Option<&ShellProviderInput> {
        let id = raw_id.trim();
        if id.is_empty() {
            return None;
        }
        self.providers
            .iter()
            .find(|p| p.id == id && (!require_enabled || p.is_enabled))
    }

    fn resolve_active_assistant(&self, active_thread: Option<&ShellThreadInput>) -> String {
        if let Some(t) = active_thread
            && !t.assistant_id.trim().is_empty()
        {
            return t.assistant_id.clone();
        }
        if !self.fallback_assistant_id.trim().is_empty() {
            return self.fallback_assistant_id.clone();
        }
        self.assistants
            .first()
            .map_or_else(|| DEFAULT_ASSISTANT_ID.to_owned(), |a| a.id.clone())
    }

    fn resolve_active_provider(
        &self,
        active_thread: Option<&ShellThreadInput>,
        active_assistant: Option<&ShellAssistantInput>,
    ) -> Option<&ShellProviderInput> {
        active_thread
            .and_then(|t| self.find_provider(&t.provider_id_override, false))
            .or_else(|| {
                active_assistant.and_then(|a| self.find_provider(&a.default_provider_id, true))
            })
            .or_else(|| self.find_provider(&self.default_models.global_provider_id, true))
            .or_else(|| self.find_provider(&self.settings.active_provider_id, true))
            .or_else(|| self.providers.iter().find(|p| p.is_ready))
    }

    fn resolve_active_model(
        &self,
        active_thread: Option<&ShellThreadInput>,
        active_assistant: Option<&ShellAssistantInput>,
        active_provider: Option<&ShellProviderInput>,
    ) -> String {
        let matching = |raw_model: &str, raw_pid: &str| -> Option<String> {
            let m = raw_model.trim();
            let pid = raw_pid.trim();
            let provider_ok =
                pid.is_empty() || active_provider.is_none_or(|provider| provider.id == pid);
            if !m.is_empty() && provider_ok {
                Some(m.to_owned())
            } else {
                None
            }
        };
        active_thread
            .and_then(|t| matching(&t.model_id_override, ""))
            .or_else(|| active_assistant.and_then(|a| matching(&a.default_model_id, "")))
            .or_else(|| {
                matching(
                    &self.default_models.global_model_id,
                    &self.default_models.global_provider_id,
                )
            })
            .or_else(|| {
                matching(
                    &self.settings.active_model_id,
                    &self.settings.active_provider_id,
                )
            })
            .or_else(|| active_provider.map(|p| p.default_model.clone()))
            .unwrap_or_default()
    }

    fn project_sidebar(&self) -> ShellSidebarView {
        let q = self.sidebar_filter_query.trim().to_ascii_lowercase();
        let ordered_thread_ids: Vec<String> = self.threads.iter().map(|t| t.id.clone()).collect();
        let filtered_threads: Vec<&ShellThreadInput> = if q.is_empty() {
            self.threads.iter().collect()
        } else {
            self.threads
                .iter()
                .filter(|t| {
                    t.title.to_ascii_lowercase().contains(&q)
                        || t.topic.to_ascii_lowercase().contains(&q)
                })
                .collect()
        };
        let filtered_thread_ids = filtered_threads.iter().map(|t| t.id.clone()).collect();
        let pinned_thread_ids = filtered_threads
            .iter()
            .filter(|t| t.is_pinned)
            .map(|t| t.id.clone())
            .collect();
        let filtered_pinned_node_ids = if q.is_empty() {
            self.pinned_nodes.iter().map(|n| n.id.clone()).collect()
        } else {
            self.pinned_nodes
                .iter()
                .filter(|n| n.content.to_ascii_lowercase().contains(&q))
                .map(|n| n.id.clone())
                .collect()
        };
        let filtered_assistant_ids = if q.is_empty() {
            self.assistants.iter().map(|a| a.id.clone()).collect()
        } else {
            self.assistants
                .iter()
                .filter(|a| {
                    a.name.to_ascii_lowercase().contains(&q)
                        || a.role_subtitle.to_ascii_lowercase().contains(&q)
                        || a.badge_code.to_ascii_lowercase().contains(&q)
                })
                .map(|a| a.id.clone())
                .collect()
        };
        ShellSidebarView {
            sidebar_open: self.sidebar_open,
            sidebar_tab: self.sidebar_tab,
            filter_query: self.sidebar_filter_query.clone(),
            ordered_thread_ids,
            filtered_thread_ids,
            pinned_thread_ids,
            filtered_pinned_node_ids,
            filtered_assistant_ids,
        }
    }

    fn project_banner(&self) -> ShellBannerState {
        let mut streaming_set: BTreeSet<String> = self
            .runs
            .iter()
            .filter(|r| r.is_active && !r.is_subagent)
            .map(|r| r.thread_id.clone())
            .collect();
        for tid in &self.pending_start_thread_ids {
            streaming_set.insert(tid.clone());
        }
        let is_active_thread_streaming = self
            .active_thread_id
            .as_ref()
            .is_some_and(|tid| streaming_set.contains(tid));
        let bg_count = streaming_set
            .iter()
            .filter(|tid| self.active_thread_id.as_deref() != Some(tid.as_str()))
            .count();
        let active_runs = self.runs.iter().filter(|r| r.is_active).count();
        let active_diagnostic = self
            .active_thread_id
            .as_ref()
            .and_then(|tid| self.diagnostics_by_thread.get(tid))
            .or(self.global_diagnostic.as_ref())
            .cloned();
        let active_backoff = self
            .active_thread_id
            .as_ref()
            .and_then(|tid| self.backoff_by_thread.get(tid))
            .cloned();
        ShellBannerState {
            boot_state: self.boot_state,
            safe_mode: self.safe_mode,
            low_memory_mode: self.low_memory_mode,
            event_stream_disconnected: self.event_stream_disconnected,
            is_active_thread_streaming,
            background_streaming_count: u32::try_from(bg_count).unwrap_or(u32::MAX),
            has_any_active_run: active_runs > 0 || !self.pending_start_thread_ids.is_empty(),
            active_run_count: u32::try_from(active_runs).unwrap_or(u32::MAX),
            streaming_thread_ids: streaming_set.into_iter().collect(),
            unread_done_thread_ids: self.unread_done_thread_ids.clone(),
            active_diagnostic,
            settings_diagnostic: self.settings_diagnostic.clone(),
            active_backoff,
            pending_crash_report: self.pending_crash_report.clone(),
        }
    }

    fn project_snapshot(&self, revision: u64) -> ShellStateSnapshot {
        let active_thread = self.active_thread();
        let active_assistant_id = self.resolve_active_assistant(active_thread);
        let active_assistant = self
            .assistants
            .iter()
            .find(|a| a.id == active_assistant_id)
            .or_else(|| self.assistants.first());
        let active_provider = self.resolve_active_provider(active_thread, active_assistant);
        let active_provider_id = active_provider.map(|p| p.id.clone());
        let active_model_id =
            self.resolve_active_model(active_thread, active_assistant, active_provider);
        let ready_count = self.providers.iter().filter(|p| p.is_ready).count();
        let ready_provider_count = u32::try_from(ready_count).unwrap_or(u32::MAX);
        let has_configured_provider = ready_provider_count > 0;
        let active_thread_mode = active_thread.map_or_else(|| "act".to_owned(), |t| t.mode.clone());
        let active_thread_spend_micros = self
            .partial_thread_spend_micros
            .unwrap_or(self.loaded_nodes_spend_micros);
        let sidebar = self.project_sidebar();
        let banner = self.project_banner();
        let caps_match = active_provider_id.as_deref()
            == Some(self.capabilities.provider_id.as_str())
            && active_model_id == self.capabilities.model_id;
        let composer = ShellComposerReadiness {
            has_configured_provider,
            can_submit: self.boot_state == ShellBootState::Ready
                && has_configured_provider
                && !active_model_id.is_empty(),
            is_streaming: banner.is_active_thread_streaming,
            is_switching_thread: self.is_switching_thread,
            active_thread_mode: active_thread_mode.clone(),
            pending_steering_count: self.pending_steering_count,
            has_active_diagnostic: banner.active_diagnostic.is_some(),
            has_active_backoff: banner.active_backoff.is_some(),
            supports_vision: caps_match && self.capabilities.supports_vision,
            supports_tools: caps_match && self.capabilities.supports_tools,
            supports_thinking: caps_match && self.capabilities.supports_thinking,
            active_context_limit: if caps_match {
                self.capabilities.context_limit
            } else {
                None
            },
        };
        ShellStateSnapshot {
            schema_version: SHELL_STATE_SCHEMA_VERSION,
            revision,
            active_thread_id: self.active_thread_id.clone(),
            active_assistant_id,
            active_provider_id,
            active_model_id,
            ready_provider_count,
            has_configured_provider,
            active_thread_mode,
            active_thread_spend_micros,
            mask_window_title: self.settings.mask_window_title,
            reduce_motion: self.safe_mode || self.settings.reduce_motion_override,
            sidebar,
            composer,
            banner,
            chrome: self.chrome.clone(),
        }
    }
}

fn sort_threads_canonical(threads: &mut [ShellThreadInput]) {
    threads.sort_by(|a, b| {
        b.is_pinned
            .cmp(&a.is_pinned)
            .then_with(|| b.updated_at_ms.cmp(&a.updated_at_ms))
    });
}

fn diff_snapshots(prev: &ShellStateSnapshot, next: &ShellStateSnapshot) -> u32 {
    let mut mask = 0u32;
    let thread_changed = prev.active_thread_id != next.active_thread_id
        || prev.active_thread_mode != next.active_thread_mode
        || prev.active_thread_spend_micros != next.active_thread_spend_micros;
    let model_changed = prev.active_provider_id != next.active_provider_id
        || prev.active_model_id != next.active_model_id
        || prev.ready_provider_count != next.ready_provider_count
        || prev.active_assistant_id != next.active_assistant_id;
    if thread_changed {
        mask |= SLICE_HEADER
            | SLICE_FEED
            | SLICE_COMPOSER
            | SLICE_WORKSPACE
            | SLICE_WINDOW_TITLE
            | SLICE_CONTEXT_USAGE;
    }
    if model_changed {
        mask |= SLICE_HEADER | SLICE_COMPOSER | SLICE_MODEL_PICKER | SLICE_SETTINGS;
    }
    if prev.sidebar != next.sidebar {
        mask |= SLICE_SIDEBAR | SLICE_SIDEBAR_LIST;
    }
    if prev.composer != next.composer {
        mask |= SLICE_COMPOSER;
    }
    if prev.banner != next.banner {
        mask |= SLICE_HEADER | SLICE_FEED | SLICE_COMPOSER | SLICE_SIDEBAR;
        if prev.banner.settings_diagnostic != next.banner.settings_diagnostic {
            mask |= SLICE_SETTINGS;
        }
    }
    if prev.chrome != next.chrome {
        mask |= SLICE_PANES | SLICE_MODAL | SLICE_HEADER | SLICE_WINDOW_TITLE;
        if prev.chrome.settings_open != next.chrome.settings_open
            || prev.chrome.settings_tab != next.chrome.settings_tab
        {
            mask |= SLICE_SETTINGS;
        }
    }
    if prev.mask_window_title != next.mask_window_title {
        mask |= SLICE_WINDOW_TITLE | SLICE_SETTINGS;
    }
    if prev.reduce_motion != next.reduce_motion {
        mask |= SLICE_APPEARANCE | SLICE_SETTINGS;
    }
    mask
}
