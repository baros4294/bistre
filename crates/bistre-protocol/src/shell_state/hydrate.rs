//! Direct native Rust hydration of [`ShellReducer`] from storage/IPC snapshots
//! and domain records, eliminating Dart-to-Rust JSON bulk sync allocations.

use crate::binary_ipc::{ProjectedBootSnapshot, ProjectedProviderProfile, ProjectedThreadSnapshot};
use crate::{
    AgentRunRecord, AppSettings, AssistantRecord, BootSnapshot, DefaultModelsPrefs, NodeRecord,
    ProviderProfile, RenderProjection, RenderRowKind, RunStatus, ThreadSnapshot, ThreadSummary,
};

use super::projection::sort_threads_canonical;
use super::reducer::ShellReducer;
use super::types::{
    ShellAssistantInput, ShellDefaultModelsInput, ShellPinnedNodeInput, ShellProviderInput,
    ShellRunInput, ShellSettingsInput, ShellSidebarTab, ShellStateDelta, ShellThreadInput,
};

fn provider_input(p: &ProviderProfile) -> ShellProviderInput {
    let is_ready = p.is_enabled && (p.has_api_key || !p.requires_api_key());
    ShellProviderInput {
        id: p.id.clone(),
        default_model: p.default_model.clone(),
        is_enabled: p.is_enabled,
        is_ready,
    }
}

fn projected_provider_input(p: &ProjectedProviderProfile) -> ShellProviderInput {
    let is_ready = p.is_enabled && (p.has_api_key || !p.requires_api_key);
    ShellProviderInput {
        id: p.id.clone(),
        default_model: p.default_model.clone(),
        is_enabled: p.is_enabled,
        is_ready,
    }
}

fn assistant_input(a: &AssistantRecord) -> ShellAssistantInput {
    ShellAssistantInput {
        id: a.id.clone(),
        name: a.name.clone(),
        role_subtitle: a.role_subtitle.clone(),
        badge_code: a.badge_code.clone(),
        default_provider_id: a.default_provider_id.clone(),
        default_model_id: a.default_model_id.clone(),
    }
}

fn thread_input(t: &ThreadSummary) -> ShellThreadInput {
    ShellThreadInput {
        id: t.id.clone(),
        title: t.title.clone(),
        topic: t.topic.clone(),
        mode: t.mode.as_str().to_owned(),
        is_pinned: t.is_pinned,
        updated_at_ms: t.updated_at_ms,
        assistant_id: t.assistant_id.clone(),
        provider_id_override: t.provider_id_override.clone().unwrap_or_default(),
        model_id_override: t.model_id_override.clone().unwrap_or_default(),
    }
}

fn settings_input(s: &AppSettings) -> ShellSettingsInput {
    ShellSettingsInput {
        active_provider_id: s.active_provider_id.clone(),
        active_model_id: s.active_model_id.clone(),
        theme: s.theme.clone(),
        accent_preset: s.accent_preset.clone(),
        custom_accent_hex: s.custom_accent_hex.clone(),
        reduce_motion_override: s.reduce_motion_override,
        send_on_enter: s.send_on_enter,
        show_token_metrics: s.show_token_metrics,
        sidebar_open: s.sidebar_open,
        mask_window_title: s.mask_window_title_and_notifications,
    }
}

fn default_models_input(d: &DefaultModelsPrefs) -> ShellDefaultModelsInput {
    ShellDefaultModelsInput {
        global_provider_id: d.global_provider_id.clone(),
        global_model_id: d.global_model_id.clone(),
    }
}

fn run_is_active(status: RunStatus) -> bool {
    matches!(
        status,
        RunStatus::Running
            | RunStatus::WaitingApproval
            | RunStatus::WaitingForTasks
            | RunStatus::BackoffWait
            | RunStatus::SleepPaused
    )
}

fn run_input(r: &AgentRunRecord) -> ShellRunInput {
    ShellRunInput {
        thread_id: r.thread_id.clone(),
        is_active: run_is_active(r.status),
        is_subagent: r.parent_run_id.as_deref().is_some_and(|p| !p.is_empty()),
    }
}

fn projection_spend_micros(proj: Option<&RenderProjection>) -> i64 {
    let Some(proj) = proj else {
        return 0;
    };
    let mut total = 0i64;
    for row in &proj.rows {
        if matches!(
            row.kind,
            RenderRowKind::ToolActivityGroup
                | RenderRowKind::StreamingTurn
                | RenderRowKind::BranchFoldBanner
        ) {
            continue;
        }
        if let Some(usage) = row.turn.as_ref().and_then(|t| t.usage.as_ref()) {
            total = total.saturating_add(usage.cost_micros);
        }
    }
    total
}

fn pinned_from_nodes(nodes: &[NodeRecord]) -> Vec<ShellPinnedNodeInput> {
    nodes
        .iter()
        .map(|n| ShellPinnedNodeInput {
            id: n.id.clone(),
            content: n.content.clone(),
        })
        .collect()
}

fn sidebar_tab_from_extra(
    extra: &std::collections::BTreeMap<String, serde_json::Value>,
) -> ShellSidebarTab {
    match extra.get("sidebarTab").and_then(serde_json::Value::as_str) {
        Some("assistant") => ShellSidebarTab::Assistant,
        _ => ShellSidebarTab::Chat,
    }
}

impl ShellReducer {
    /// Hydrates catalog, threads, settings, active spend, and sidebar tab directly from a
    /// native [`BootSnapshot`].
    pub fn hydrate_boot_snapshot(&mut self, snap: &BootSnapshot) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.providers = snap.providers.iter().map(provider_input).collect();
            this.assistants = snap.assistants.iter().map(assistant_input).collect();
            this.default_models = default_models_input(&snap.default_models);
            if let Some(first) = snap.assistants.first()
                && !first.id.trim().is_empty()
            {
                this.fallback_assistant_id.clone_from(&first.id);
            }
            this.threads = snap.threads.iter().map(thread_input).collect();
            this.active_thread_id.clone_from(&snap.active_thread_id);
            this.pinned_nodes = pinned_from_nodes(&snap.active_pinned_nodes);
            this.partial_thread_spend_micros = snap.active_thread_spend_micros;
            this.loaded_nodes_spend_micros =
                projection_spend_micros(snap.active_render_projection.as_ref());
            this.pending_steering_count =
                u32::try_from(snap.active_pending_steering.len()).unwrap_or(u32::MAX);
            this.settings = settings_input(&snap.settings);
            this.sidebar_open = snap.settings.sidebar_open;
            this.sidebar_tab = sidebar_tab_from_extra(&snap.ui_prefs.extra);
        })
    }

    /// Hydrates catalog, threads, settings, active spend, and sidebar tab directly from a
    /// decoded [`ProjectedBootSnapshot`] on the desktop IPC path.
    pub fn hydrate_projected_boot_snapshot(
        &mut self,
        snap: &ProjectedBootSnapshot,
    ) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.providers = snap
                .providers
                .iter()
                .map(projected_provider_input)
                .collect();
            this.assistants = snap.assistants.iter().map(assistant_input).collect();
            this.default_models = default_models_input(&snap.default_models);
            if let Some(first) = snap.assistants.first()
                && !first.id.trim().is_empty()
            {
                this.fallback_assistant_id.clone_from(&first.id);
            }
            this.threads = snap.threads.iter().map(thread_input).collect();
            this.active_thread_id.clone_from(&snap.active_thread_id);
            this.pinned_nodes = snap
                .active_pinned_nodes
                .iter()
                .map(|n| ShellPinnedNodeInput {
                    id: n.id.clone(),
                    content: n.content.clone(),
                })
                .collect();
            this.partial_thread_spend_micros = snap.active_thread_spend_micros;
            this.loaded_nodes_spend_micros =
                projection_spend_micros(snap.active_render_projection.as_ref());
            this.pending_steering_count =
                u32::try_from(snap.active_pending_steering.len()).unwrap_or(u32::MAX);
            this.settings = settings_input(&snap.settings);
            this.sidebar_open = snap.settings.sidebar_open;
            this.sidebar_tab = sidebar_tab_from_extra(&snap.ui_prefs.extra);
        })
    }

    /// Hydrates active thread, pinned nodes, spend, and steering count directly from a
    /// native [`ThreadSnapshot`].
    pub fn hydrate_thread_snapshot(&mut self, snap: &ThreadSnapshot) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.active_thread_id = Some(snap.thread_id.clone());
            this.is_switching_thread = false;
            this.pinned_nodes = pinned_from_nodes(&snap.pinned_nodes);
            this.partial_thread_spend_micros = snap.thread_spend_micros;
            this.loaded_nodes_spend_micros = projection_spend_micros(Some(&snap.render_projection));
            this.pending_steering_count =
                u32::try_from(snap.pending_steering.len()).unwrap_or(u32::MAX);
        })
    }

    /// Hydrates active thread, pinned nodes, spend, and steering count directly from a
    /// decoded [`ProjectedThreadSnapshot`] on the desktop IPC path.
    pub fn hydrate_projected_thread_snapshot(
        &mut self,
        snap: &ProjectedThreadSnapshot,
    ) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.active_thread_id = Some(snap.thread_id.clone());
            this.is_switching_thread = false;
            this.pinned_nodes = snap
                .pinned_nodes
                .iter()
                .map(|n| ShellPinnedNodeInput {
                    id: n.id.clone(),
                    content: n.content.clone(),
                })
                .collect();
            this.partial_thread_spend_micros = snap.thread_spend_micros;
            this.loaded_nodes_spend_micros = projection_spend_micros(Some(&snap.render_projection));
            this.pending_steering_count =
                u32::try_from(snap.pending_steering.len()).unwrap_or(u32::MAX);
        })
    }

    /// Replaces the provider list from a native engine catalog response.
    pub fn hydrate_providers(&mut self, providers: &[ProviderProfile]) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.providers = providers.iter().map(provider_input).collect();
        })
    }

    /// Upserts a single provider from a create/update RPC response.
    pub fn hydrate_provider_upsert(&mut self, provider: &ProviderProfile) -> ShellStateDelta {
        let next = provider_input(provider);
        self.commit_mutation(|this| {
            if let Some(slot) = this.providers.iter_mut().find(|p| p.id == next.id) {
                *slot = next;
            } else {
                this.providers.push(next);
            }
        })
    }

    /// Replaces the assistant list from a native engine catalog response.
    pub fn hydrate_assistants(&mut self, assistants: &[AssistantRecord]) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.assistants = assistants.iter().map(assistant_input).collect();
        })
    }

    /// Replaces the sidebar thread list from a native `list_threads` response.
    pub fn hydrate_threads(&mut self, threads: &[ThreadSummary]) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.threads = threads.iter().map(thread_input).collect();
        })
    }

    /// Upserts one thread summary from `create_thread` / `update_thread`.
    pub fn hydrate_thread_upsert(
        &mut self,
        thread: &ThreadSummary,
        reorder: bool,
    ) -> ShellStateDelta {
        let next = thread_input(thread);
        self.commit_mutation(|this| {
            if let Some(slot) = this.threads.iter_mut().find(|t| t.id == next.id) {
                *slot = next;
            } else {
                this.threads.push(next);
            }
            if reorder {
                sort_threads_canonical(&mut this.threads);
            }
        })
    }

    /// Removes one thread from the sidebar list after `delete_thread`.
    pub fn hydrate_thread_remove(&mut self, thread_id: &str) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.threads.retain(|t| t.id != thread_id);
            if this.active_thread_id.as_deref() == Some(thread_id) {
                this.active_thread_id = None;
            }
            this.diagnostics_by_thread.remove(thread_id);
            this.backoff_by_thread.remove(thread_id);
        })
    }

    /// Updates settings directly from a native `AppSettings` response.
    pub fn hydrate_settings(&mut self, settings: &AppSettings) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.sidebar_open = settings.sidebar_open;
            this.settings = settings_input(settings);
        })
    }

    /// Updates active runs directly from a native `list_agent_runs` response.
    pub fn hydrate_runs(&mut self, runs: &[AgentRunRecord]) -> ShellStateDelta {
        self.commit_mutation(|this| {
            this.runs = runs.iter().map(run_input).collect();
        })
    }
}
