//! Field-level compact little-endian binary encoders and decoders shared by
//! `boot_snapshot` and `load_thread_snapshot`.

use serde::Serialize;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, BackgroundTaskStatus,
    BistreResult, ChatFile, CheckpointMetadata, GoalStatus, GroundingSource, MoneyMicros,
    NodeGrounding, ProviderDialect, ProviderProfile, SearchHit, SteeringLane, SteeringMessage,
    ThreadGoal, ThreadNodeSummary, TodoItemRecord, TodoProofKind, TodoProofLink, TodoStatus,
    TrustPreset, UnattendedPolicy, VaultState, is_loopback_url, requires_api_key_for_endpoint,
};

use super::history::{decode_node_role, decode_thread_mode, encode_node_role, encode_thread_mode};
use super::{BinReader, BinWriter, decode_err, parse_diagnostic_key};

fn serialize_canonical_dialect<D: std::borrow::Borrow<ProviderDialect>, S: serde::Serializer>(
    dialect: &D,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(canonical_dialect(*dialect.borrow()).as_str())
}

const fn canonical_dialect(dialect: ProviderDialect) -> ProviderDialect {
    match dialect {
        ProviderDialect::OpenAi => ProviderDialect::OpenAi,
        ProviderDialect::GoogleGemini => ProviderDialect::GoogleGemini,
        ProviderDialect::Anthropic => ProviderDialect::Anthropic,
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => ProviderDialect::CustomOpenAi,
    }
}

/// UI-projected provider profile encoded directly in binary `boot_snapshot` frames.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat UI-projected provider DTO mirroring ProviderProfile plus is_local and requires_api_key."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ProjectedProviderProfile {
    pub id: String,
    pub name: String,
    #[serde(serialize_with = "serialize_canonical_dialect")]
    pub dialect: ProviderDialect,
    pub base_url: String,
    pub default_model: String,
    pub key_hint: String,
    pub has_api_key: bool,
    pub is_enabled: bool,
    pub is_builtin: bool,
    pub use_server_state_cache: bool,
    pub icon_slug: String,
    pub custom_icon_path: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub is_local: bool,
    pub requires_api_key: bool,
}

impl ProjectedProviderProfile {
    /// Converts a UI-projected provider back into a canonical [`ProviderProfile`].
    #[must_use]
    pub fn into_provider_profile(self) -> ProviderProfile {
        ProviderProfile {
            id: self.id,
            name: self.name,
            dialect: self.dialect,
            base_url: self.base_url,
            default_model: self.default_model,
            key_hint: self.key_hint,
            has_api_key: self.has_api_key,
            is_enabled: self.is_enabled,
            is_builtin: self.is_builtin,
            use_server_state_cache: self.use_server_state_cache,
            icon_slug: self.icon_slug,
            custom_icon_path: self.custom_icon_path,
            created_at_ms: self.created_at_ms,
            updated_at_ms: self.updated_at_ms,
        }
    }
}

pub(crate) fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

pub(crate) fn write_opt_i32(w: &mut BinWriter<'_>, opt: Option<i32>) {
    match opt {
        Some(v) => {
            w.write_u8(1);
            w.write_i32(v);
        }
        None => w.write_u8(0),
    }
}

pub(crate) fn read_opt_i32(r: &mut BinReader<'_>) -> BistreResult<Option<i32>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => r.read_i32().map(Some),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_i64(w: &mut BinWriter<'_>, opt: Option<i64>) {
    match opt {
        Some(v) => {
            w.write_u8(1);
            w.write_i64(v);
        }
        None => w.write_u8(0),
    }
}

pub(crate) fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => r.read_i64().map(Some),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_bool(w: &mut BinWriter<'_>, opt: Option<bool>) {
    match opt {
        None => w.write_u8(0),
        Some(false) => w.write_u8(1),
        Some(true) => w.write_u8(2),
    }
}

pub(crate) fn read_opt_bool(r: &mut BinReader<'_>) -> BistreResult<Option<bool>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(false)),
        2 => Ok(Some(true)),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        w.write_str(s)?;
    }
    Ok(())
}

pub(crate) fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        out.push(r.read_string()?);
    }
    Ok(out)
}

const fn encode_vault_state(state: VaultState) -> u8 {
    match state {
        VaultState::Unlocked => 0,
        VaultState::KeyMismatch => 1,
        VaultState::Corrupt => 2,
        VaultState::Locked => 3,
    }
}

fn decode_vault_state(raw: u8) -> BistreResult<VaultState> {
    match raw {
        0 => Ok(VaultState::Unlocked),
        1 => Ok(VaultState::KeyMismatch),
        2 => Ok(VaultState::Corrupt),
        3 => Ok(VaultState::Locked),
        _ => Err(decode_err()),
    }
}

const fn encode_trust_preset(preset: TrustPreset) -> u8 {
    match preset {
        TrustPreset::Off => 0,
        TrustPreset::Strict => 1,
        TrustPreset::GuidedCraft => 2,
        TrustPreset::UnchainedSandbox => 3,
    }
}

fn decode_trust_preset(raw: u8) -> BistreResult<TrustPreset> {
    match raw {
        0 => Ok(TrustPreset::Off),
        1 => Ok(TrustPreset::Strict),
        2 => Ok(TrustPreset::GuidedCraft),
        3 => Ok(TrustPreset::UnchainedSandbox),
        _ => Err(decode_err()),
    }
}

const fn encode_unattended_policy(policy: UnattendedPolicy) -> u8 {
    match policy {
        UnattendedPolicy::PauseAndNotify => 0,
        UnattendedPolicy::DenyTier2AndContinue => 1,
        UnattendedPolicy::SandboxWorktreeAuto => 2,
    }
}

fn decode_unattended_policy(raw: u8) -> BistreResult<UnattendedPolicy> {
    match raw {
        0 => Ok(UnattendedPolicy::PauseAndNotify),
        1 => Ok(UnattendedPolicy::DenyTier2AndContinue),
        2 => Ok(UnattendedPolicy::SandboxWorktreeAuto),
        _ => Err(decode_err()),
    }
}

const fn encode_dialect(dialect: ProviderDialect) -> u8 {
    match canonical_dialect(dialect) {
        ProviderDialect::OpenAi => 0,
        ProviderDialect::GoogleGemini => 1,
        ProviderDialect::Anthropic => 2,
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => 3,
    }
}

fn decode_dialect(raw: u8) -> BistreResult<ProviderDialect> {
    match raw {
        0 => Ok(ProviderDialect::OpenAi),
        1 => Ok(ProviderDialect::GoogleGemini),
        2 => Ok(ProviderDialect::Anthropic),
        3 => Ok(ProviderDialect::CustomOpenAi),
        _ => Err(decode_err()),
    }
}

const fn encode_steering_lane(lane: SteeringLane) -> u8 {
    match lane {
        SteeringLane::FollowUp => 0,
        SteeringLane::Steer => 1,
    }
}

fn decode_steering_lane(raw: u8) -> BistreResult<SteeringLane> {
    match raw {
        0 => Ok(SteeringLane::FollowUp),
        1 => Ok(SteeringLane::Steer),
        _ => Err(decode_err()),
    }
}

const fn encode_todo_status(status: TodoStatus) -> u8 {
    match status {
        TodoStatus::Pending => 0,
        TodoStatus::InProgress => 1,
        TodoStatus::Completed => 2,
        TodoStatus::Cancelled => 3,
        TodoStatus::Unknown => 4,
    }
}

fn decode_todo_status(raw: u8) -> BistreResult<TodoStatus> {
    match raw {
        0 => Ok(TodoStatus::Pending),
        1 => Ok(TodoStatus::InProgress),
        2 => Ok(TodoStatus::Completed),
        3 => Ok(TodoStatus::Cancelled),
        4 => Ok(TodoStatus::Unknown),
        _ => Err(decode_err()),
    }
}

const fn encode_todo_proof_kind(kind: TodoProofKind) -> u8 {
    match kind {
        TodoProofKind::Node => 0,
        TodoProofKind::File => 1,
        TodoProofKind::Command => 2,
        TodoProofKind::Url => 3,
        TodoProofKind::Note => 4,
        TodoProofKind::Unknown => 5,
    }
}

fn decode_todo_proof_kind(raw: u8) -> BistreResult<TodoProofKind> {
    match raw {
        0 => Ok(TodoProofKind::Node),
        1 => Ok(TodoProofKind::File),
        2 => Ok(TodoProofKind::Command),
        3 => Ok(TodoProofKind::Url),
        4 => Ok(TodoProofKind::Note),
        5 => Ok(TodoProofKind::Unknown),
        _ => Err(decode_err()),
    }
}

const fn encode_background_task_status(status: BackgroundTaskStatus) -> u8 {
    match status {
        BackgroundTaskStatus::Running => 0,
        BackgroundTaskStatus::Completed => 1,
        BackgroundTaskStatus::Failed => 2,
        BackgroundTaskStatus::Killed => 3,
        BackgroundTaskStatus::Interrupted => 4,
    }
}

fn decode_background_task_status(raw: u8) -> BistreResult<BackgroundTaskStatus> {
    match raw {
        0 => Ok(BackgroundTaskStatus::Running),
        1 => Ok(BackgroundTaskStatus::Completed),
        2 => Ok(BackgroundTaskStatus::Failed),
        3 => Ok(BackgroundTaskStatus::Killed),
        4 => Ok(BackgroundTaskStatus::Interrupted),
        _ => Err(decode_err()),
    }
}

const fn encode_goal_status(status: GoalStatus) -> u8 {
    match status {
        GoalStatus::Active => 0,
        GoalStatus::WaitingTasks => 1,
        GoalStatus::Checking => 2,
        GoalStatus::Completed => 3,
        GoalStatus::Stopped => 4,
    }
}

fn decode_goal_status(raw: u8) -> BistreResult<GoalStatus> {
    match raw {
        0 => Ok(GoalStatus::Active),
        1 => Ok(GoalStatus::WaitingTasks),
        2 => Ok(GoalStatus::Checking),
        3 => Ok(GoalStatus::Completed),
        4 => Ok(GoalStatus::Stopped),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_health(w: &mut BinWriter<'_>, h: &AppHealthSnapshot) -> BistreResult<()> {
    w.write_str(&h.core_version)?;
    w.write_u32(h.schema_version);
    w.write_bool(h.wal_mode_active);
    w.write_u64(h.thread_count);
    w.write_u64(h.node_count);
    w.write_u32(h.active_runs);
    w.write_str(h.status_key.as_key())?;
    w.write_u8(encode_vault_state(h.vault_state));
    w.write_opt_str(h.vault_detail.as_deref())
}

pub(crate) fn read_health(r: &mut BinReader<'_>) -> BistreResult<AppHealthSnapshot> {
    Ok(AppHealthSnapshot {
        core_version: r.read_string()?,
        schema_version: r.read_u32()?,
        wal_mode_active: r.read_bool()?,
        thread_count: r.read_u64()?,
        node_count: r.read_u64()?,
        active_runs: r.read_u32()?,
        status_key: parse_diagnostic_key(r.read_str()?),
        vault_state: decode_vault_state(r.read_u8()?)?,
        vault_detail: r.read_opt_string()?,
    })
}

pub(crate) fn write_settings(w: &mut BinWriter<'_>, s: &AppSettings) -> BistreResult<()> {
    w.write_str(&s.theme)?;
    w.write_str(&s.locale)?;
    w.write_u8(encode_trust_preset(s.trust_preset));
    write_opt_i64(w, s.wallet_daily_ceiling_micros.map(MoneyMicros::as_micros));
    w.write_bool(s.provider_stateless_default);
    w.write_u32(s.font_size_px);
    w.write_u32(s.line_height_bps);
    w.write_u32(s.reading_width_px);
    w.write_str(&s.prose_font_family)?;
    w.write_str(&s.prose_font_path)?;
    w.write_str(&s.mono_font_family)?;
    w.write_str(&s.mono_font_path)?;
    w.write_str(&s.accent_preset)?;
    w.write_str(&s.custom_accent_hex)?;
    w.write_bool(s.sidebar_open);
    w.write_bool(s.send_on_enter);
    w.write_bool(s.reduce_motion_override);
    w.write_bool(s.show_token_metrics);
    w.write_str(&s.active_provider_id)?;
    w.write_str(&s.active_model_id)?;
    w.write_str(&s.ota_feed_url)?;
    w.write_str(&s.ota_channel)?;
    w.write_bool(s.ota_auto_check);
    w.write_str(&s.window_bounds_json)?;
    w.write_str(&s.custom_shortcuts_json)?;
    w.write_bool(s.keep_awake_while_running);
    w.write_bool(s.windows_keep_awake_on_battery);
    w.write_bool(s.daemon_keep_alive_when_active);
    w.write_u8(encode_unattended_policy(s.unattended_policy));
    w.write_str(&s.reasoning_effort)?;
    w.write_bool(s.termux_bridge_enabled);
    w.write_str(&s.code_wrap_mode)?;
    w.write_bool(s.pricing_auto_refresh);
    w.write_str(&s.user_display_name)?;
    w.write_u8(s.auto_compact_at_percent);
    w.write_bool(s.persistent_mode);
    w.write_str(&s.user_avatar_path)?;
    w.write_bool(s.android_keep_ready);
    write_strings(w, &s.disabled_thinking_levels)?;
    w.write_str(&s.prompt_presets_json)?;
    w.write_bool(s.mask_window_title_and_notifications);
    Ok(())
}

pub(crate) fn read_settings(r: &mut BinReader<'_>) -> BistreResult<AppSettings> {
    Ok(AppSettings {
        theme: r.read_string()?,
        locale: r.read_string()?,
        trust_preset: decode_trust_preset(r.read_u8()?)?,
        wallet_daily_ceiling_micros: read_opt_i64(r)?.map(MoneyMicros::from_micros),
        provider_stateless_default: r.read_bool()?,
        font_size_px: r.read_u32()?,
        line_height_bps: r.read_u32()?,
        reading_width_px: r.read_u32()?,
        prose_font_family: r.read_string()?,
        prose_font_path: r.read_string()?,
        mono_font_family: r.read_string()?,
        mono_font_path: r.read_string()?,
        accent_preset: r.read_string()?,
        custom_accent_hex: r.read_string()?,
        sidebar_open: r.read_bool()?,
        send_on_enter: r.read_bool()?,
        reduce_motion_override: r.read_bool()?,
        show_token_metrics: r.read_bool()?,
        active_provider_id: r.read_string()?,
        active_model_id: r.read_string()?,
        ota_feed_url: r.read_string()?,
        ota_channel: r.read_string()?,
        ota_auto_check: r.read_bool()?,
        window_bounds_json: r.read_string()?,
        custom_shortcuts_json: r.read_string()?,
        keep_awake_while_running: r.read_bool()?,
        windows_keep_awake_on_battery: r.read_bool()?,
        daemon_keep_alive_when_active: r.read_bool()?,
        unattended_policy: decode_unattended_policy(r.read_u8()?)?,
        reasoning_effort: r.read_string()?,
        termux_bridge_enabled: r.read_bool()?,
        code_wrap_mode: r.read_string()?,
        pricing_auto_refresh: r.read_bool()?,
        user_display_name: r.read_string()?,
        auto_compact_at_percent: r.read_u8()?,
        persistent_mode: r.read_bool()?,
        user_avatar_path: r.read_string()?,
        android_keep_ready: r.read_bool()?,
        disabled_thinking_levels: read_strings(r)?,
        prompt_presets_json: r.read_string()?,
        mask_window_title_and_notifications: r.read_bool()?,
    })
}

pub(crate) fn write_projected_providers(
    w: &mut BinWriter<'_>,
    providers: &[ProviderProfile],
) -> BistreResult<()> {
    write_len(w, providers.len())?;
    for p in providers {
        let dialect = canonical_dialect(p.dialect);
        w.write_str(&p.id)?;
        w.write_str(&p.name)?;
        w.write_u8(encode_dialect(dialect));
        w.write_str(&p.base_url)?;
        w.write_str(&p.default_model)?;
        w.write_str(&p.key_hint)?;
        w.write_bool(p.has_api_key);
        w.write_bool(p.is_enabled);
        w.write_bool(p.is_builtin);
        w.write_bool(p.use_server_state_cache);
        w.write_str(&p.icon_slug)?;
        w.write_str(&p.custom_icon_path)?;
        w.write_i64(p.created_at_ms);
        w.write_i64(p.updated_at_ms);
        w.write_bool(is_loopback_url(&p.base_url));
        w.write_bool(requires_api_key_for_endpoint(dialect, &p.base_url));
    }
    Ok(())
}

pub(crate) fn read_projected_providers(
    r: &mut BinReader<'_>,
) -> BistreResult<Vec<ProjectedProviderProfile>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(ProjectedProviderProfile {
            id: r.read_string()?,
            name: r.read_string()?,
            dialect: decode_dialect(r.read_u8()?)?,
            base_url: r.read_string()?,
            default_model: r.read_string()?,
            key_hint: r.read_string()?,
            has_api_key: r.read_bool()?,
            is_enabled: r.read_bool()?,
            is_builtin: r.read_bool()?,
            use_server_state_cache: r.read_bool()?,
            icon_slug: r.read_string()?,
            custom_icon_path: r.read_string()?,
            created_at_ms: r.read_i64()?,
            updated_at_ms: r.read_i64()?,
            is_local: r.read_bool()?,
            requires_api_key: r.read_bool()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_assistants(
    w: &mut BinWriter<'_>,
    items: &[AssistantRecord],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for a in items {
        w.write_str(&a.id)?;
        w.write_str(&a.name)?;
        w.write_str(&a.role_subtitle)?;
        w.write_str(&a.system_prompt)?;
        w.write_u8(encode_thread_mode(a.default_mode));
        w.write_str(&a.badge_code)?;
        w.write_str(&a.icon_slug)?;
        w.write_str(&a.default_provider_id)?;
        w.write_str(&a.default_model_id)?;
        w.write_opt_u32(a.temperature_milli);
        w.write_opt_u32(a.max_output_tokens);
        w.write_opt_u32(a.top_p_milli);
        w.write_bool(a.is_builtin);
        w.write_i64(a.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_assistants(r: &mut BinReader<'_>) -> BistreResult<Vec<AssistantRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(AssistantRecord {
            id: r.read_string()?,
            name: r.read_string()?,
            role_subtitle: r.read_string()?,
            system_prompt: r.read_string()?,
            default_mode: decode_thread_mode(r.read_u8()?),
            badge_code: r.read_string()?,
            icon_slug: r.read_string()?,
            default_provider_id: r.read_string()?,
            default_model_id: r.read_string()?,
            temperature_milli: r.read_opt_u32()?,
            max_output_tokens: r.read_opt_u32()?,
            top_p_milli: r.read_opt_u32()?,
            is_builtin: r.read_bool()?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_steering_messages(
    w: &mut BinWriter<'_>,
    items: &[SteeringMessage],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        w.write_str(&s.id)?;
        w.write_str(&s.thread_id)?;
        w.write_opt_str(s.run_id.as_deref())?;
        w.write_str(&s.content)?;
        w.write_str(&s.attachments_json)?;
        w.write_str(&s.status)?;
        w.write_u8(encode_steering_lane(s.lane));
        w.write_i64(s.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_steering_messages(r: &mut BinReader<'_>) -> BistreResult<Vec<SteeringMessage>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(SteeringMessage {
            id: r.read_string()?,
            thread_id: r.read_string()?,
            run_id: r.read_opt_string()?,
            content: r.read_string()?,
            attachments_json: r.read_string()?,
            status: r.read_string()?,
            lane: decode_steering_lane(r.read_u8()?)?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_checkpoints(
    w: &mut BinWriter<'_>,
    items: &[CheckpointMetadata],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for c in items {
        w.write_str(&c.id)?;
        w.write_str(&c.thread_id)?;
        w.write_opt_str(c.run_id.as_deref())?;
        w.write_opt_str(c.node_id.as_deref())?;
        w.write_str(&c.file_path)?;
        w.write_str(&c.before_blake3)?;
        w.write_str(&c.after_blake3)?;
        w.write_u64(c.pre_image_bytes);
        w.write_i64(c.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_checkpoints(r: &mut BinReader<'_>) -> BistreResult<Vec<CheckpointMetadata>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        out.push(CheckpointMetadata {
            id: r.read_string()?,
            thread_id: r.read_string()?,
            run_id: r.read_opt_string()?,
            node_id: r.read_opt_string()?,
            file_path: r.read_string()?,
            before_blake3: r.read_string()?,
            after_blake3: r.read_string()?,
            pre_image_bytes: r.read_u64()?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_todos(w: &mut BinWriter<'_>, items: &[TodoItemRecord]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for t in items {
        w.write_str(&t.id)?;
        w.write_str(&t.thread_id)?;
        w.write_str(&t.title)?;
        w.write_str(&t.details)?;
        w.write_u8(encode_todo_status(t.status));
        w.write_u8(t.priority);
        w.write_i64(t.position);
        w.write_opt_str(t.created_at_node_id.as_deref())?;
        w.write_opt_str(t.completed_at_node_id.as_deref())?;
        write_len(w, t.proof_links.len())?;
        for p in &t.proof_links {
            w.write_u8(encode_todo_proof_kind(p.kind));
            w.write_str(&p.target)?;
            w.write_opt_str(p.label.as_deref())?;
        }
        w.write_i64(t.created_at_ms);
        w.write_i64(t.updated_at_ms);
    }
    Ok(())
}

pub(crate) fn read_todos(r: &mut BinReader<'_>) -> BistreResult<Vec<TodoItemRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        let id = r.read_string()?;
        let thread_id = r.read_string()?;
        let title = r.read_string()?;
        let details = r.read_string()?;
        let status = decode_todo_status(r.read_u8()?)?;
        let priority = r.read_u8()?;
        let position = r.read_i64()?;
        let created_at_node_id = r.read_opt_string()?;
        let completed_at_node_id = r.read_opt_string()?;
        let proof_count = r.read_count()?;
        let mut proof_links = Vec::with_capacity(proof_count.min(32));
        for _ in 0..proof_count {
            proof_links.push(TodoProofLink {
                kind: decode_todo_proof_kind(r.read_u8()?)?,
                target: r.read_string()?,
                label: r.read_opt_string()?,
            });
        }
        out.push(TodoItemRecord {
            id,
            thread_id,
            title,
            details,
            status,
            priority,
            position,
            created_at_node_id,
            completed_at_node_id,
            proof_links,
            created_at_ms: r.read_i64()?,
            updated_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_background_tasks(
    w: &mut BinWriter<'_>,
    items: &[BackgroundTaskRecord],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for b in items {
        w.write_str(&b.id)?;
        w.write_str(&b.thread_id)?;
        w.write_opt_str(b.run_id.as_deref())?;
        w.write_str(&b.label)?;
        w.write_str(&b.command)?;
        w.write_u8(encode_background_task_status(b.status));
        w.write_bool(b.is_daemon);
        write_opt_i32(w, b.exit_code);
        w.write_str(&b.output_tail)?;
        w.write_opt_str(b.output_overflow_path.as_deref())?;
        w.write_i64(b.started_at_ms);
        write_opt_i64(w, b.finished_at_ms);
    }
    Ok(())
}

pub(crate) fn read_background_tasks(
    r: &mut BinReader<'_>,
) -> BistreResult<Vec<BackgroundTaskRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(BackgroundTaskRecord {
            id: r.read_string()?,
            thread_id: r.read_string()?,
            run_id: r.read_opt_string()?,
            label: r.read_string()?,
            command: r.read_string()?,
            status: decode_background_task_status(r.read_u8()?)?,
            is_daemon: r.read_bool()?,
            exit_code: read_opt_i32(r)?,
            output_tail: r.read_string()?,
            output_overflow_path: r.read_opt_string()?,
            started_at_ms: r.read_i64()?,
            finished_at_ms: read_opt_i64(r)?,
        });
    }
    Ok(out)
}

pub(crate) fn write_opt_goal(w: &mut BinWriter<'_>, opt: Option<&ThreadGoal>) -> BistreResult<()> {
    let Some(g) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    w.write_str(&g.objective)?;
    w.write_bool(g.completed);
    w.write_str(&g.summary)?;
    w.write_str(&g.verification)?;
    w.write_u8(encode_goal_status(g.status));
    w.write_u32(g.check_count);
    w.write_u32(g.max_checks);
    w.write_i64(g.updated_at_ms);
    Ok(())
}

pub(crate) fn read_opt_goal(r: &mut BinReader<'_>) -> BistreResult<Option<ThreadGoal>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(ThreadGoal {
            objective: r.read_string()?,
            completed: r.read_bool()?,
            summary: r.read_string()?,
            verification: r.read_string()?,
            status: decode_goal_status(r.read_u8()?)?,
            check_count: r.read_u32()?,
            max_checks: r.read_u32()?,
            updated_at_ms: r.read_i64()?,
        })),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_grounding(w: &mut BinWriter<'_>, items: &[NodeGrounding]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for g in items {
        w.write_str(&g.node_id)?;
        write_len(w, g.sources.len())?;
        for s in &g.sources {
            w.write_str(&s.url)?;
            w.write_str(&s.title)?;
            w.write_opt_str(s.cited_text.as_deref())?;
        }
    }
    Ok(())
}

pub(crate) fn read_grounding(r: &mut BinReader<'_>) -> BistreResult<Vec<NodeGrounding>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        let node_id = r.read_string()?;
        let src_count = r.read_count()?;
        let mut sources = Vec::with_capacity(src_count.min(64));
        for _ in 0..src_count {
            sources.push(GroundingSource {
                url: r.read_string()?,
                title: r.read_string()?,
                cited_text: r.read_opt_string()?,
            });
        }
        out.push(NodeGrounding { node_id, sources });
    }
    Ok(out)
}

pub(crate) fn write_chat_files(w: &mut BinWriter<'_>, items: &[ChatFile]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for f in items {
        w.write_str(&f.node_id)?;
        w.write_bool(f.from_user);
        w.write_str(&f.name)?;
        w.write_str(&f.mime_type)?;
        w.write_u64(f.size_bytes);
        w.write_str(&f.blob_rel_path)?;
        w.write_i64(f.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_chat_files(r: &mut BinReader<'_>) -> BistreResult<Vec<ChatFile>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(512));
    for _ in 0..count {
        out.push(ChatFile {
            node_id: r.read_string()?,
            from_user: r.read_bool()?,
            name: r.read_string()?,
            mime_type: r.read_string()?,
            size_bytes: r.read_u64()?,
            blob_rel_path: r.read_string()?,
            created_at_ms: r.read_i64()?,
        });
    }
    Ok(out)
}

pub(crate) fn write_opt_thread_summary(
    w: &mut BinWriter<'_>,
    opt: Option<&ThreadNodeSummary>,
) -> BistreResult<()> {
    let Some(s) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    w.write_str(&s.thread_id)?;
    w.write_u64(s.total_nodes);
    w.write_u64(s.user_turns);
    w.write_u64(s.assistant_turns);
    w.write_u64(s.pinned_count);
    w.write_u64(s.total_input_tokens);
    w.write_u64(s.total_output_tokens);
    w.write_i64(s.settled_cost_micros.as_micros());
    w.write_i64(s.history_rev);
    Ok(())
}

pub(crate) fn read_opt_thread_summary(
    r: &mut BinReader<'_>,
) -> BistreResult<Option<ThreadNodeSummary>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(ThreadNodeSummary {
            thread_id: r.read_string()?,
            total_nodes: r.read_u64()?,
            user_turns: r.read_u64()?,
            assistant_turns: r.read_u64()?,
            pinned_count: r.read_u64()?,
            total_input_tokens: r.read_u64()?,
            total_output_tokens: r.read_u64()?,
            settled_cost_micros: MoneyMicros::from_micros(r.read_i64()?),
            history_rev: r.read_i64()?,
        })),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_search_hits(
    w: &mut BinWriter<'_>,
    opt: Option<&[SearchHit]>,
) -> BistreResult<()> {
    let Some(hits) = opt else {
        w.write_u8(0);
        return Ok(());
    };
    w.write_u8(1);
    write_len(w, hits.len())?;
    for h in hits {
        w.write_str(&h.node_id)?;
        w.write_str(&h.thread_id)?;
        w.write_str(&h.thread_title)?;
        w.write_str(&h.workspace_id)?;
        w.write_u8(encode_node_role(h.role));
        w.write_str(&h.snippet)?;
        w.write_i64(h.created_at_ms);
    }
    Ok(())
}

pub(crate) fn read_opt_search_hits(r: &mut BinReader<'_>) -> BistreResult<Option<Vec<SearchHit>>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => {
            let count = r.read_count()?;
            let mut out = Vec::with_capacity(count.min(256));
            for _ in 0..count {
                out.push(SearchHit {
                    node_id: r.read_string()?,
                    thread_id: r.read_string()?,
                    thread_title: r.read_string()?,
                    workspace_id: r.read_string()?,
                    role: decode_node_role(r.read_u8()?),
                    snippet: r.read_string()?,
                    created_at_ms: r.read_i64()?,
                });
            }
            Ok(Some(out))
        }
        _ => Err(decode_err()),
    }
}
