//! Compact versioned little-endian binary codecs for `boot_snapshot` and
//! `load_thread_snapshot`, projecting providers and nodes directly from Rust structs
//! with zero `serde_json::Value` DOM allocation.

use serde::Serialize;

use crate::settings_ui::binary::{read_ui_prefs, write_ui_prefs};
use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, BistreResult,
    BootSnapshot, ChatFile, CheckpointMetadata, DefaultModelsPrefs, NodeGrounding,
    RenderProjection, SearchHit, SteeringMessage, ThreadGoal, ThreadNodeSummary, ThreadSnapshot,
    ThreadSummary, TodoItemRecord, TreeOutlineNode, UiPrefsRecord, decode_render_projection,
    encode_render_projection,
};

use super::history::{
    ProjectedNodeRecord, read_projected_nodes, read_thread_summaries, read_tree_outline,
    write_projected_nodes, write_thread_summaries, write_tree_outline,
};
use super::snapshot_fields::{
    ProjectedProviderProfile, read_assistants, read_background_tasks, read_chat_files,
    read_checkpoints, read_default_models, read_grounding, read_health, read_opt_bool,
    read_opt_goal, read_opt_i64, read_opt_search_hits, read_opt_thread_summary,
    read_projected_providers, read_settings, read_steering_messages, read_strings, read_todos,
    write_assistants, write_background_tasks, write_chat_files, write_checkpoints,
    write_default_models, write_grounding, write_health, write_opt_bool, write_opt_goal,
    write_opt_i64, write_opt_search_hits, write_opt_thread_summary, write_projected_providers,
    write_settings, write_steering_messages, write_strings, write_todos,
};
use super::{BinReader, BinWriter, decode_err};

/// Binary wire format version for `encode_boot_snapshot_ui` and `encode_thread_snapshot_ui`.
pub const SNAPSHOT_BIN_VERSION: u8 = 3;

/// UI-projected `BootSnapshot` decoded from [`encode_boot_snapshot_ui`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProjectedBootSnapshot {
    pub health: AppHealthSnapshot,
    pub settings: AppSettings,
    pub providers: Vec<ProjectedProviderProfile>,
    pub assistants: Vec<AssistantRecord>,
    pub threads: Vec<ThreadSummary>,
    pub ui_prefs: UiPrefsRecord,
    pub default_models: DefaultModelsPrefs,
    pub active_thread_id: Option<String>,
    pub active_nodes: Vec<ProjectedNodeRecord>,
    pub active_has_earlier_nodes: bool,
    pub active_thread_spend_micros: Option<i64>,
    pub active_pending_steering: Vec<SteeringMessage>,
    pub active_context_start_pin: Option<String>,
    pub active_checkpoints: Vec<CheckpointMetadata>,
    pub active_draft: Option<String>,
    pub active_render_projection: Option<RenderProjection>,
    pub active_history_rev: i64,
    pub active_pinned_node_ids: Vec<String>,
    pub active_pinned_nodes: Vec<ProjectedNodeRecord>,
    pub active_reply_prefill: Option<String>,
    pub active_spend_limit_micros: Option<i64>,
    pub active_excluded_node_ids: Vec<String>,
    pub active_persistent_override: Option<bool>,
    pub active_todos: Vec<TodoItemRecord>,
    pub active_background_tasks: Vec<BackgroundTaskRecord>,
    pub active_goal: Option<ThreadGoal>,
    pub event_cursor: i64,
}

impl ProjectedBootSnapshot {
    /// Converts this UI-projected boot snapshot into a canonical [`BootSnapshot`].
    #[must_use]
    pub fn into_boot_snapshot(self) -> BootSnapshot {
        BootSnapshot {
            health: self.health,
            settings: self.settings,
            providers: self
                .providers
                .into_iter()
                .map(ProjectedProviderProfile::into_provider_profile)
                .collect(),
            assistants: self.assistants,
            threads: self.threads,
            ui_prefs: self.ui_prefs,
            default_models: self.default_models,
            active_thread_id: self.active_thread_id,
            active_nodes: self
                .active_nodes
                .into_iter()
                .map(ProjectedNodeRecord::into_node_record)
                .collect(),
            active_has_earlier_nodes: self.active_has_earlier_nodes,
            active_thread_spend_micros: self.active_thread_spend_micros,
            active_pending_steering: self.active_pending_steering,
            active_context_start_pin: self.active_context_start_pin,
            active_checkpoints: self.active_checkpoints,
            active_draft: self.active_draft,
            active_render_projection: self.active_render_projection,
            active_history_rev: self.active_history_rev,
            active_pinned_node_ids: self.active_pinned_node_ids,
            active_pinned_nodes: self
                .active_pinned_nodes
                .into_iter()
                .map(ProjectedNodeRecord::into_node_record)
                .collect(),
            active_reply_prefill: self.active_reply_prefill,
            active_spend_limit_micros: self.active_spend_limit_micros,
            active_excluded_node_ids: self.active_excluded_node_ids,
            active_persistent_override: self.active_persistent_override,
            active_todos: self.active_todos,
            active_background_tasks: self.active_background_tasks,
            active_goal: self.active_goal,
            event_cursor: self.event_cursor,
        }
    }
}

/// UI-projected `ThreadSnapshot` decoded from [`encode_thread_snapshot_ui`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProjectedThreadSnapshot {
    pub thread_id: String,
    pub nodes: Vec<ProjectedNodeRecord>,
    pub has_earlier_nodes: bool,
    pub thread_spend_micros: Option<i64>,
    pub history_rev: i64,
    pub pending_steering: Vec<SteeringMessage>,
    pub context_start_pin: Option<String>,
    pub checkpoints: Vec<CheckpointMetadata>,
    pub draft: Option<String>,
    pub pinned_node_ids: Vec<String>,
    pub pinned_nodes: Vec<ProjectedNodeRecord>,
    pub reply_prefill: String,
    pub spend_limit_micros: Option<i64>,
    pub excluded_node_ids: Vec<String>,
    pub goal: Option<ThreadGoal>,
    pub persistent_override: Option<bool>,
    pub grounding: Vec<NodeGrounding>,
    pub todos: Vec<TodoItemRecord>,
    pub chat_files: Vec<ChatFile>,
    pub background_tasks: Vec<BackgroundTaskRecord>,
    pub render_projection: RenderProjection,
    pub thread_summary: Option<ThreadNodeSummary>,
    pub tree_outline: Option<Vec<TreeOutlineNode>>,
    pub search_hits: Option<Vec<SearchHit>>,
}

impl ProjectedThreadSnapshot {
    /// Converts this UI-projected thread snapshot into a canonical [`ThreadSnapshot`].
    #[must_use]
    pub fn into_thread_snapshot(self) -> ThreadSnapshot {
        ThreadSnapshot {
            thread_id: self.thread_id,
            nodes: self
                .nodes
                .into_iter()
                .map(ProjectedNodeRecord::into_node_record)
                .collect(),
            has_earlier_nodes: self.has_earlier_nodes,
            thread_spend_micros: self.thread_spend_micros,
            history_rev: self.history_rev,
            pending_steering: self.pending_steering,
            context_start_pin: self.context_start_pin,
            checkpoints: self.checkpoints,
            draft: self.draft,
            pinned_node_ids: self.pinned_node_ids,
            pinned_nodes: self
                .pinned_nodes
                .into_iter()
                .map(ProjectedNodeRecord::into_node_record)
                .collect(),
            reply_prefill: self.reply_prefill,
            spend_limit_micros: self.spend_limit_micros,
            excluded_node_ids: self.excluded_node_ids,
            goal: self.goal,
            persistent_override: self.persistent_override,
            grounding: self.grounding,
            todos: self.todos,
            chat_files: self.chat_files,
            background_tasks: self.background_tasks,
            render_projection: self.render_projection,
            thread_summary: self.thread_summary,
            tree_outline: self.tree_outline,
            search_hits: self.search_hits,
        }
    }
}

/// Projects and encodes a [`BootSnapshot`] into a versioned little-endian binary payload
/// with zero `serde_json::Value` DOM allocation.
pub fn encode_boot_snapshot_ui(snap: &BootSnapshot) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(4096);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(SNAPSHOT_BIN_VERSION);
    write_health(&mut w, &snap.health)?;
    write_settings(&mut w, &snap.settings)?;
    write_projected_providers(&mut w, &snap.providers)?;
    write_assistants(&mut w, &snap.assistants)?;
    write_thread_summaries(&mut w, &snap.threads)?;
    write_ui_prefs(&mut w, &snap.ui_prefs)?;
    let sidebar_tab = snap
        .ui_prefs
        .extra
        .get("sidebarTab")
        .and_then(serde_json::Value::as_str);
    w.write_opt_str(sidebar_tab)?;
    write_default_models(&mut w, &snap.default_models)?;
    w.write_opt_str(snap.active_thread_id.as_deref())?;
    write_projected_nodes(&mut w, &snap.active_nodes)?;
    w.write_bool(snap.active_has_earlier_nodes);
    write_opt_i64(&mut w, snap.active_thread_spend_micros);
    write_steering_messages(&mut w, &snap.active_pending_steering)?;
    w.write_opt_str(snap.active_context_start_pin.as_deref())?;
    write_checkpoints(&mut w, &snap.active_checkpoints)?;
    w.write_opt_str(snap.active_draft.as_deref())?;
    if let Some(proj) = &snap.active_render_projection {
        w.write_u8(1);
        let proj_bytes = encode_render_projection(proj)?;
        w.write_bytes(&proj_bytes)?;
    } else {
        w.write_u8(0);
    }
    w.write_i64(snap.active_history_rev);
    write_strings(&mut w, &snap.active_pinned_node_ids)?;
    write_projected_nodes(&mut w, &snap.active_pinned_nodes)?;
    w.write_opt_str(snap.active_reply_prefill.as_deref())?;
    write_opt_i64(&mut w, snap.active_spend_limit_micros);
    write_strings(&mut w, &snap.active_excluded_node_ids)?;
    write_opt_bool(&mut w, snap.active_persistent_override);
    write_todos(&mut w, &snap.active_todos)?;
    write_background_tasks(&mut w, &snap.active_background_tasks)?;
    write_opt_goal(&mut w, snap.active_goal.as_ref())?;
    w.write_i64(snap.event_cursor);
    Ok(out)
}

/// Extracts the trailing little-endian `event_cursor` from an [`encode_boot_snapshot_ui`] payload
/// without decoding the full snapshot.
#[must_use]
pub fn boot_snapshot_event_cursor(bytes: &[u8]) -> Option<u64> {
    if bytes.len() < 9 || *bytes.first()? != SNAPSHOT_BIN_VERSION {
        return None;
    }
    let tail = bytes.get(bytes.len() - 8..)?;
    let [b0, b1, b2, b3, b4, b5, b6, b7] = *tail else {
        return None;
    };
    let raw = i64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
    match u64::try_from(raw) {
        Ok(cursor) => Some(cursor),
        Err(_) => None,
    }
}

/// Decodes a UI-projected boot snapshot produced by [`encode_boot_snapshot_ui`], validating
/// version, tags, bounds, and trailing bytes.
pub fn decode_boot_snapshot_ui(bytes: &[u8]) -> BistreResult<ProjectedBootSnapshot> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != SNAPSHOT_BIN_VERSION {
        return Err(decode_err());
    }
    let health = read_health(&mut r)?;
    let settings = read_settings(&mut r)?;
    let providers = read_projected_providers(&mut r)?;
    let assistants = read_assistants(&mut r)?;
    let threads = read_thread_summaries(&mut r)?;
    let mut ui_prefs = read_ui_prefs(&mut r)?;
    if let Some(tab) = r.read_opt_string()? {
        ui_prefs
            .extra
            .insert("sidebarTab".to_owned(), serde_json::Value::String(tab));
    }
    let default_models = read_default_models(&mut r)?;
    let active_thread_id = r.read_opt_string()?;
    let active_nodes = read_projected_nodes(&mut r)?;
    let active_has_earlier_nodes = r.read_bool()?;
    let active_thread_spend_micros = read_opt_i64(&mut r)?;
    let active_pending_steering = read_steering_messages(&mut r)?;
    let active_context_start_pin = r.read_opt_string()?;
    let active_checkpoints = read_checkpoints(&mut r)?;
    let active_draft = r.read_opt_string()?;
    let active_render_projection = match r.read_u8()? {
        0 => None,
        1 => Some(decode_render_projection(r.read_bytes()?)?),
        _ => return Err(decode_err()),
    };
    let active_history_rev = r.read_i64()?;
    let active_pinned_node_ids = read_strings(&mut r)?;
    let active_pinned_nodes = read_projected_nodes(&mut r)?;
    let active_reply_prefill = r.read_opt_string()?;
    let active_spend_limit_micros = read_opt_i64(&mut r)?;
    let active_excluded_node_ids = read_strings(&mut r)?;
    let active_persistent_override = read_opt_bool(&mut r)?;
    let active_todos = read_todos(&mut r)?;
    let active_background_tasks = read_background_tasks(&mut r)?;
    let active_goal = read_opt_goal(&mut r)?;
    let event_cursor = r.read_i64()?;
    r.finish()?;
    Ok(ProjectedBootSnapshot {
        health,
        settings,
        providers,
        assistants,
        threads,
        ui_prefs,
        default_models,
        active_thread_id,
        active_nodes,
        active_has_earlier_nodes,
        active_thread_spend_micros,
        active_pending_steering,
        active_context_start_pin,
        active_checkpoints,
        active_draft,
        active_render_projection,
        active_history_rev,
        active_pinned_node_ids,
        active_pinned_nodes,
        active_reply_prefill,
        active_spend_limit_micros,
        active_excluded_node_ids,
        active_persistent_override,
        active_todos,
        active_background_tasks,
        active_goal,
        event_cursor,
    })
}

/// Projects and encodes a [`ThreadSnapshot`] into a versioned little-endian binary payload
/// with zero `serde_json::Value` DOM allocation.
pub fn encode_thread_snapshot_ui(snap: &ThreadSnapshot) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(4096);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(SNAPSHOT_BIN_VERSION);
    w.write_str(&snap.thread_id)?;
    write_projected_nodes(&mut w, &snap.nodes)?;
    w.write_bool(snap.has_earlier_nodes);
    write_opt_i64(&mut w, snap.thread_spend_micros);
    w.write_i64(snap.history_rev);
    write_steering_messages(&mut w, &snap.pending_steering)?;
    w.write_opt_str(snap.context_start_pin.as_deref())?;
    write_checkpoints(&mut w, &snap.checkpoints)?;
    w.write_opt_str(snap.draft.as_deref())?;
    write_strings(&mut w, &snap.pinned_node_ids)?;
    write_projected_nodes(&mut w, &snap.pinned_nodes)?;
    w.write_str(&snap.reply_prefill)?;
    write_opt_i64(&mut w, snap.spend_limit_micros);
    write_strings(&mut w, &snap.excluded_node_ids)?;
    write_opt_goal(&mut w, snap.goal.as_ref())?;
    write_opt_bool(&mut w, snap.persistent_override);
    write_grounding(&mut w, &snap.grounding)?;
    write_todos(&mut w, &snap.todos)?;
    write_chat_files(&mut w, &snap.chat_files)?;
    write_background_tasks(&mut w, &snap.background_tasks)?;
    let proj_bytes = encode_render_projection(&snap.render_projection)?;
    w.write_bytes(&proj_bytes)?;
    write_opt_thread_summary(&mut w, snap.thread_summary.as_ref())?;
    if let Some(outline) = &snap.tree_outline {
        w.write_u8(1);
        write_tree_outline(&mut w, outline)?;
    } else {
        w.write_u8(0);
    }
    write_opt_search_hits(&mut w, snap.search_hits.as_deref())?;
    Ok(out)
}

/// Decodes a UI-projected thread snapshot produced by [`encode_thread_snapshot_ui`], validating
/// version, tags, bounds, and trailing bytes.
pub fn decode_thread_snapshot_ui(bytes: &[u8]) -> BistreResult<ProjectedThreadSnapshot> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != SNAPSHOT_BIN_VERSION {
        return Err(decode_err());
    }
    let thread_id = r.read_string()?;
    let nodes = read_projected_nodes(&mut r)?;
    let has_earlier_nodes = r.read_bool()?;
    let thread_spend_micros = read_opt_i64(&mut r)?;
    let history_rev = r.read_i64()?;
    let pending_steering = read_steering_messages(&mut r)?;
    let context_start_pin = r.read_opt_string()?;
    let checkpoints = read_checkpoints(&mut r)?;
    let draft = r.read_opt_string()?;
    let pinned_node_ids = read_strings(&mut r)?;
    let pinned_nodes = read_projected_nodes(&mut r)?;
    let reply_prefill = r.read_string()?;
    let spend_limit_micros = read_opt_i64(&mut r)?;
    let excluded_node_ids = read_strings(&mut r)?;
    let goal = read_opt_goal(&mut r)?;
    let persistent_override = read_opt_bool(&mut r)?;
    let grounding = read_grounding(&mut r)?;
    let todos = read_todos(&mut r)?;
    let chat_files = read_chat_files(&mut r)?;
    let background_tasks = read_background_tasks(&mut r)?;
    let render_projection = decode_render_projection(r.read_bytes()?)?;
    let thread_summary = read_opt_thread_summary(&mut r)?;
    let tree_outline = match r.read_u8()? {
        0 => None,
        1 => Some(read_tree_outline(&mut r)?),
        _ => return Err(decode_err()),
    };
    let search_hits = read_opt_search_hits(&mut r)?;
    r.finish()?;
    Ok(ProjectedThreadSnapshot {
        thread_id,
        nodes,
        has_earlier_nodes,
        thread_spend_micros,
        history_rev,
        pending_steering,
        context_start_pin,
        checkpoints,
        draft,
        pinned_node_ids,
        pinned_nodes,
        reply_prefill,
        spend_limit_micros,
        excluded_node_ids,
        goal,
        persistent_override,
        grounding,
        todos,
        chat_files,
        background_tasks,
        render_projection,
        thread_summary,
        tree_outline,
        search_hits,
    })
}
