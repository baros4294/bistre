//! Workspace-level binary snapshot record codecs: health, settings, projected providers,
//! and assistant records.

use serde::Serialize;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BistreResult, DefaultModelsPrefs, MoneyMicros,
    ProviderDialect, ProviderProfile, is_loopback_url, requires_api_key_for_endpoint,
};

use super::super::history::{decode_thread_mode, encode_thread_mode};
use super::super::{BinReader, BinWriter, parse_diagnostic_key};
use super::{
    canonical_dialect, decode_dialect, decode_trust_preset, decode_unattended_policy,
    decode_vault_state, encode_dialect, encode_trust_preset, encode_unattended_policy,
    encode_vault_state, read_opt_i64, read_strings, write_len, write_opt_i64, write_strings,
};

fn serialize_canonical_dialect<D: std::borrow::Borrow<ProviderDialect>, S: serde::Serializer>(
    dialect: &D,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(canonical_dialect(*dialect.borrow()).as_str())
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

pub(crate) fn write_projected_provider(
    w: &mut BinWriter<'_>,
    p: &ProviderProfile,
) -> BistreResult<()> {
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
    Ok(())
}

pub(crate) fn read_projected_provider(
    r: &mut BinReader<'_>,
) -> BistreResult<ProjectedProviderProfile> {
    Ok(ProjectedProviderProfile {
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
    })
}

pub(crate) fn write_projected_providers(
    w: &mut BinWriter<'_>,
    providers: &[ProviderProfile],
) -> BistreResult<()> {
    write_len(w, providers.len())?;
    for p in providers {
        write_projected_provider(w, p)?;
    }
    Ok(())
}

pub(crate) fn read_projected_providers(
    r: &mut BinReader<'_>,
) -> BistreResult<Vec<ProjectedProviderProfile>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(read_projected_provider(r)?);
    }
    Ok(out)
}

pub(crate) fn write_assistant(w: &mut BinWriter<'_>, a: &AssistantRecord) -> BistreResult<()> {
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
    Ok(())
}

pub(crate) fn read_assistant(r: &mut BinReader<'_>) -> BistreResult<AssistantRecord> {
    Ok(AssistantRecord {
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
    })
}

pub(crate) fn write_assistants(
    w: &mut BinWriter<'_>,
    items: &[AssistantRecord],
) -> BistreResult<()> {
    write_len(w, items.len())?;
    for a in items {
        write_assistant(w, a)?;
    }
    Ok(())
}

pub(crate) fn read_assistants(r: &mut BinReader<'_>) -> BistreResult<Vec<AssistantRecord>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(256));
    for _ in 0..count {
        out.push(read_assistant(r)?);
    }
    Ok(out)
}

pub(crate) fn write_default_models(
    w: &mut BinWriter<'_>,
    m: &DefaultModelsPrefs,
) -> BistreResult<()> {
    w.write_str(&m.global_provider_id)?;
    w.write_str(&m.global_model_id)?;
    w.write_bool(m.title_follow_global);
    w.write_str(&m.title_provider_id)?;
    w.write_str(&m.title_model_id)?;
    w.write_str(&m.title_prompt_template)?;
    w.write_bool(m.summary_follow_global);
    w.write_str(&m.summary_provider_id)?;
    w.write_str(&m.summary_model_id)?;
    w.write_bool(m.translation_follow_global);
    w.write_str(&m.translation_provider_id)?;
    w.write_str(&m.translation_model_id)?;
    w.write_str(&m.translation_target_language)?;
    w.write_str(&m.speech_provider_id)?;
    w.write_str(&m.speech_model_id)?;
    w.write_str(&m.stt_provider_id)?;
    w.write_str(&m.stt_model_id)?;
    Ok(())
}

pub(crate) fn read_default_models(r: &mut BinReader<'_>) -> BistreResult<DefaultModelsPrefs> {
    Ok(DefaultModelsPrefs {
        global_provider_id: r.read_string()?,
        global_model_id: r.read_string()?,
        title_follow_global: r.read_bool()?,
        title_provider_id: r.read_string()?,
        title_model_id: r.read_string()?,
        title_prompt_template: r.read_string()?,
        summary_follow_global: r.read_bool()?,
        summary_provider_id: r.read_string()?,
        summary_model_id: r.read_string()?,
        translation_follow_global: r.read_bool()?,
        translation_provider_id: r.read_string()?,
        translation_model_id: r.read_string()?,
        translation_target_language: r.read_string()?,
        speech_provider_id: r.read_string()?,
        speech_model_id: r.read_string()?,
        stt_provider_id: r.read_string()?,
        stt_model_id: r.read_string()?,
    })
}
