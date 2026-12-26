//! Pure snapshot projection, resolution, sidebar/banner views, and slice diffing.

use std::collections::BTreeSet;

use super::reducer::{DEFAULT_ASSISTANT_ID, ShellReducer};
use super::types::{
    SHELL_STATE_SCHEMA_VERSION, SLICE_APPEARANCE, SLICE_COMPOSER, SLICE_CONTEXT_USAGE, SLICE_FEED,
    SLICE_HEADER, SLICE_MODAL, SLICE_MODEL_PICKER, SLICE_PANES, SLICE_SETTINGS, SLICE_SIDEBAR,
    SLICE_SIDEBAR_LIST, SLICE_WINDOW_TITLE, SLICE_WORKSPACE, ShellAssistantInput, ShellBannerState,
    ShellBootState, ShellComposerReadiness, ShellProviderInput, ShellSidebarView,
    ShellStateSnapshot, ShellThreadInput,
};

impl ShellReducer {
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

    fn resolve_active_assistant<'a>(
        &'a self,
        active_thread: Option<&'a ShellThreadInput>,
    ) -> &'a str {
        if let Some(t) = active_thread
            && !t.assistant_id.trim().is_empty()
        {
            return t.assistant_id.as_str();
        }
        if !self.fallback_assistant_id.trim().is_empty() {
            return self.fallback_assistant_id.as_str();
        }
        self.assistants
            .first()
            .map_or(DEFAULT_ASSISTANT_ID, |a| a.id.as_str())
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

    fn resolve_active_model<'a>(
        &'a self,
        active_thread: Option<&'a ShellThreadInput>,
        active_assistant: Option<&'a ShellAssistantInput>,
        active_provider: Option<&'a ShellProviderInput>,
    ) -> &'a str {
        let matching = |raw_model: &'a str, raw_pid: &str| -> Option<&'a str> {
            let m = raw_model.trim();
            let pid = raw_pid.trim();
            let provider_ok =
                pid.is_empty() || active_provider.is_none_or(|provider| provider.id == pid);
            if !m.is_empty() && provider_ok {
                Some(m)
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
            .or_else(|| active_provider.map(|p| p.default_model.as_str()))
            .unwrap_or_default()
    }

    fn project_sidebar(&self) -> ShellSidebarView {
        let q = self.sidebar_filter_query.trim().to_ascii_lowercase();
        let ordered_thread_ids: Vec<String> = self.threads.iter().map(|t| t.id.clone()).collect();
        let mut filtered_thread_ids = Vec::with_capacity(self.threads.len());
        let mut pinned_thread_ids = Vec::new();
        for thread in &self.threads {
            if q.is_empty()
                || contains_ascii_case_insensitive(&thread.title, &q)
                || contains_ascii_case_insensitive(&thread.topic, &q)
            {
                if thread.is_pinned {
                    pinned_thread_ids.push(thread.id.clone());
                }
                filtered_thread_ids.push(thread.id.clone());
            }
        }
        let filtered_pinned_node_ids = if q.is_empty() {
            self.pinned_nodes.iter().map(|n| n.id.clone()).collect()
        } else {
            self.pinned_nodes
                .iter()
                .filter(|n| contains_ascii_case_insensitive(&n.content, &q))
                .map(|n| n.id.clone())
                .collect()
        };
        let filtered_assistant_ids = if q.is_empty() {
            self.assistants.iter().map(|a| a.id.clone()).collect()
        } else {
            self.assistants
                .iter()
                .filter(|a| {
                    contains_ascii_case_insensitive(&a.name, &q)
                        || contains_ascii_case_insensitive(&a.role_subtitle, &q)
                        || contains_ascii_case_insensitive(&a.badge_code, &q)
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
        let mut streaming_set: BTreeSet<&str> = self
            .runs
            .iter()
            .filter(|r| r.is_active && !r.is_subagent)
            .map(|r| r.thread_id.as_str())
            .collect();
        streaming_set.extend(self.pending_start_thread_ids.iter().map(String::as_str));
        let is_active_thread_streaming = self
            .active_thread_id
            .as_deref()
            .is_some_and(|tid| streaming_set.contains(tid));
        let bg_count = streaming_set
            .iter()
            .filter(|&&tid| self.active_thread_id.as_deref() != Some(tid))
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
            streaming_thread_ids: streaming_set.into_iter().map(str::to_owned).collect(),
            unread_done_thread_ids: self.unread_done_thread_ids.clone(),
            active_diagnostic,
            settings_diagnostic: self.settings_diagnostic.clone(),
            active_backoff,
            pending_crash_report: self.pending_crash_report.clone(),
        }
    }

    pub(super) fn project_snapshot(&self, revision: u64) -> ShellStateSnapshot {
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
            active_assistant_id: active_assistant_id.to_owned(),
            active_provider_id,
            active_model_id: active_model_id.to_owned(),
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

fn contains_ascii_case_insensitive(haystack: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    let needle = needle_lower.as_bytes();
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|window| window.eq_ignore_ascii_case(needle))
}

pub(super) fn sort_threads_canonical(threads: &mut [ShellThreadInput]) {
    threads.sort_by(|a, b| {
        b.is_pinned
            .cmp(&a.is_pinned)
            .then_with(|| b.updated_at_ms.cmp(&a.updated_at_ms))
    });
}

pub(super) fn diff_snapshots(prev: &ShellStateSnapshot, next: &ShellStateSnapshot) -> u32 {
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
