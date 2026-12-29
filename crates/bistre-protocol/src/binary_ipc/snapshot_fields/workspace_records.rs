//! Workspace-level binary snapshot record codecs: health, settings, projected providers,
//! and assistant records.

use serde::Serialize;

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, DefaultModelsPrefs, MoneyMicros,
    ProviderDialect, ProviderProfile, TrustPreset, UnattendedPolicy, is_loopback_url,
    requires_api_key_for_endpoint,
};

use super::super::history::{decode_thread_mode, encode_thread_mode};
use super::super::{BinReader, BinWriter, WireErr, WireResult, parse_diagnostic_key};
use super::{
    canonical_dialect, decode_dialect, decode_trust_preset, decode_unattended_policy,
    decode_vault_state, encode_dialect, encode_trust_preset, encode_unattended_policy,
    encode_vault_state,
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

pub(crate) fn write_health(w: &mut BinWriter<'_>, h: &AppHealthSnapshot) -> WireResult<()> {
    w.str(&h.core_version)?;
    w.write_u32(h.schema_version);
    w.write_bool(h.wal_mode_active);
    w.write_u64(h.thread_count);
    w.write_u64(h.node_count);
    w.write_u32(h.active_runs);
    w.str(h.status_key.as_key())?;
    w.write_u8(encode_vault_state(h.vault_state));
    w.opt_str(h.vault_detail.as_deref())
}

pub(crate) fn read_health(r: &mut BinReader<'_>) -> WireResult<AppHealthSnapshot> {
    Ok(AppHealthSnapshot {
        core_version: r.string()?,
        schema_version: r.u32()?,
        wal_mode_active: r.bool()?,
        thread_count: r.u64()?,
        node_count: r.u64()?,
        active_runs: r.u32()?,
        status_key: parse_diagnostic_key(r.str()?),
        vault_state: decode_vault_state(r.u8()?)?,
        vault_detail: r.opt_string()?,
    })
}

pub(crate) fn write_settings_wire(
    w: &mut BinWriter<'_>,
    s: &AppSettings,
    enums_as_str: bool,
) -> WireResult<()> {
    w.str(&s.theme)?;
    w.str(&s.locale)?;
    if enums_as_str {
        w.str(s.trust_preset.as_str())?;
    } else {
        w.write_u8(encode_trust_preset(s.trust_preset));
    }
    w.write_opt_i64(s.wallet_daily_ceiling_micros.map(MoneyMicros::as_micros));
    w.write_bool(s.provider_stateless_default);
    w.write_u32(s.font_size_px);
    w.write_u32(s.line_height_bps);
    w.write_u32(s.reading_width_px);
    w.str(&s.prose_font_family)?;
    w.str(&s.prose_font_path)?;
    w.str(&s.mono_font_family)?;
    w.str(&s.mono_font_path)?;
    w.str(&s.accent_preset)?;
    w.str(&s.custom_accent_hex)?;
    w.write_bool(s.sidebar_open);
    w.write_bool(s.send_on_enter);
    w.write_bool(s.reduce_motion_override);
    w.write_bool(s.show_token_metrics);
    w.str(&s.active_provider_id)?;
    w.str(&s.active_model_id)?;
    w.str(&s.ota_feed_url)?;
    w.str(&s.ota_channel)?;
    w.write_bool(s.ota_auto_check);
    w.str(&s.window_bounds_json)?;
    w.str(&s.custom_shortcuts_json)?;
    w.write_bool(s.keep_awake_while_running);
    w.write_bool(s.windows_keep_awake_on_battery);
    w.write_bool(s.daemon_keep_alive_when_active);
    if enums_as_str {
        w.str(s.unattended_policy.as_str())?;
    } else {
        w.write_u8(encode_unattended_policy(s.unattended_policy));
    }
    w.str(&s.reasoning_effort)?;
    w.write_bool(s.termux_bridge_enabled);
    w.str(&s.code_wrap_mode)?;
    w.write_bool(s.pricing_auto_refresh);
    w.str(&s.user_display_name)?;
    w.write_u8(s.auto_compact_at_percent);
    w.write_bool(s.persistent_mode);
    w.str(&s.user_avatar_path)?;
    w.write_bool(s.android_keep_ready);
    w.strings(&s.disabled_thinking_levels)?;
    w.write_bool(s.mask_window_title_and_notifications);
    w.str(&s.clock_format)
}

pub(crate) fn read_settings_wire(
    r: &mut BinReader<'_>,
    enums_as_str: bool,
) -> WireResult<AppSettings> {
    let theme = r.string()?;
    let locale = r.string()?;
    let trust_preset = if enums_as_str {
        TrustPreset::try_from(r.str()?).map_err(|_| WireErr)?
    } else {
        decode_trust_preset(r.u8()?)?
    };
    let wallet_daily_ceiling_micros = r.opt_i64()?.map(MoneyMicros::from_micros);
    let provider_stateless_default = r.bool()?;
    let font_size_px = r.u32()?;
    let line_height_bps = r.u32()?;
    let reading_width_px = r.u32()?;
    let prose_font_family = r.string()?;
    let prose_font_path = r.string()?;
    let mono_font_family = r.string()?;
    let mono_font_path = r.string()?;
    let accent_preset = r.string()?;
    let custom_accent_hex = r.string()?;
    let sidebar_open = r.bool()?;
    let send_on_enter = r.bool()?;
    let reduce_motion_override = r.bool()?;
    let show_token_metrics = r.bool()?;
    let active_provider_id = r.string()?;
    let active_model_id = r.string()?;
    let ota_feed_url = r.string()?;
    let ota_channel = r.string()?;
    let ota_auto_check = r.bool()?;
    let window_bounds_json = r.string()?;
    let custom_shortcuts_json = r.string()?;
    let keep_awake_while_running = r.bool()?;
    let windows_keep_awake_on_battery = r.bool()?;
    let daemon_keep_alive_when_active = r.bool()?;
    let unattended_policy = if enums_as_str {
        UnattendedPolicy::try_from(r.str()?).map_err(|_| WireErr)?
    } else {
        decode_unattended_policy(r.u8()?)?
    };
    Ok(AppSettings {
        theme,
        locale,
        trust_preset,
        wallet_daily_ceiling_micros,
        provider_stateless_default,
        font_size_px,
        line_height_bps,
        reading_width_px,
        prose_font_family,
        prose_font_path,
        mono_font_family,
        mono_font_path,
        accent_preset,
        custom_accent_hex,
        sidebar_open,
        send_on_enter,
        reduce_motion_override,
        show_token_metrics,
        active_provider_id,
        active_model_id,
        ota_feed_url,
        ota_channel,
        ota_auto_check,
        window_bounds_json,
        custom_shortcuts_json,
        keep_awake_while_running,
        windows_keep_awake_on_battery,
        daemon_keep_alive_when_active,
        unattended_policy,
        reasoning_effort: r.string()?,
        termux_bridge_enabled: r.bool()?,
        code_wrap_mode: r.string()?,
        pricing_auto_refresh: r.bool()?,
        user_display_name: r.string()?,
        auto_compact_at_percent: r.u8()?,
        persistent_mode: r.bool()?,
        user_avatar_path: r.string()?,
        android_keep_ready: r.bool()?,
        disabled_thinking_levels: r.strings()?,
        mask_window_title_and_notifications: r.bool()?,
        clock_format: r.string()?,
    })
}

pub(crate) fn write_settings(w: &mut BinWriter<'_>, s: &AppSettings) -> WireResult<()> {
    write_settings_wire(w, s, false)
}

pub(crate) fn read_settings(r: &mut BinReader<'_>) -> WireResult<AppSettings> {
    read_settings_wire(r, false)
}

pub(crate) fn write_projected_provider(
    w: &mut BinWriter<'_>,
    p: &ProviderProfile,
) -> WireResult<()> {
    let dialect = canonical_dialect(p.dialect);
    w.str(&p.id)?;
    w.str(&p.name)?;
    w.write_u8(encode_dialect(dialect));
    w.str(&p.base_url)?;
    w.str(&p.default_model)?;
    w.str(&p.key_hint)?;
    w.write_bool(p.has_api_key);
    w.write_bool(p.is_enabled);
    w.write_bool(p.is_builtin);
    w.write_bool(p.use_server_state_cache);
    w.str(&p.icon_slug)?;
    w.str(&p.custom_icon_path)?;
    w.write_i64(p.created_at_ms);
    w.write_i64(p.updated_at_ms);
    w.write_bool(is_loopback_url(&p.base_url));
    w.write_bool(requires_api_key_for_endpoint(dialect, &p.base_url));
    Ok(())
}

pub(crate) fn read_projected_provider(
    r: &mut BinReader<'_>,
) -> WireResult<ProjectedProviderProfile> {
    Ok(ProjectedProviderProfile {
        id: r.string()?,
        name: r.string()?,
        dialect: decode_dialect(r.u8()?)?,
        base_url: r.string()?,
        default_model: r.string()?,
        key_hint: r.string()?,
        has_api_key: r.bool()?,
        is_enabled: r.bool()?,
        is_builtin: r.bool()?,
        use_server_state_cache: r.bool()?,
        icon_slug: r.string()?,
        custom_icon_path: r.string()?,
        created_at_ms: r.i64()?,
        updated_at_ms: r.i64()?,
        is_local: r.bool()?,
        requires_api_key: r.bool()?,
    })
}

pub(crate) fn write_projected_providers(
    w: &mut BinWriter<'_>,
    providers: &[ProviderProfile],
) -> WireResult<()> {
    w.slice(providers, write_projected_provider)
}

pub(crate) fn read_projected_providers(
    r: &mut BinReader<'_>,
) -> WireResult<Vec<ProjectedProviderProfile>> {
    r.vec_capped(256, read_projected_provider)
}

pub(crate) fn write_assistant(w: &mut BinWriter<'_>, a: &AssistantRecord) -> WireResult<()> {
    w.str(&a.id)?;
    w.str(&a.name)?;
    w.str(&a.role_subtitle)?;
    w.str(&a.system_prompt)?;
    w.write_u8(encode_thread_mode(a.default_mode));
    w.str(&a.badge_code)?;
    w.str(&a.icon_slug)?;
    w.str(&a.default_provider_id)?;
    w.str(&a.default_model_id)?;
    w.write_opt_u32(a.temperature_milli);
    w.write_opt_u32(a.max_output_tokens);
    w.write_opt_u32(a.top_p_milli);
    w.write_bool(a.is_builtin);
    w.write_i64(a.created_at_ms);
    Ok(())
}

pub(crate) fn read_assistant(r: &mut BinReader<'_>) -> WireResult<AssistantRecord> {
    Ok(AssistantRecord {
        id: r.string()?,
        name: r.string()?,
        role_subtitle: r.string()?,
        system_prompt: r.string()?,
        default_mode: decode_thread_mode(r.u8()?),
        badge_code: r.string()?,
        icon_slug: r.string()?,
        default_provider_id: r.string()?,
        default_model_id: r.string()?,
        temperature_milli: r.opt_u32()?,
        max_output_tokens: r.opt_u32()?,
        top_p_milli: r.opt_u32()?,
        is_builtin: r.bool()?,
        created_at_ms: r.i64()?,
    })
}

pub(crate) fn write_assistants(w: &mut BinWriter<'_>, items: &[AssistantRecord]) -> WireResult<()> {
    w.slice(items, write_assistant)
}

pub(crate) fn read_assistants(r: &mut BinReader<'_>) -> WireResult<Vec<AssistantRecord>> {
    r.vec_capped(256, read_assistant)
}

pub(crate) fn write_default_models(
    w: &mut BinWriter<'_>,
    m: &DefaultModelsPrefs,
) -> WireResult<()> {
    w.str(&m.global_provider_id)?;
    w.str(&m.global_model_id)?;
    w.write_bool(m.title_follow_global);
    w.str(&m.title_provider_id)?;
    w.str(&m.title_model_id)?;
    w.str(&m.title_prompt_template)?;
    w.write_bool(m.summary_follow_global);
    w.str(&m.summary_provider_id)?;
    w.str(&m.summary_model_id)?;
    w.write_bool(m.translation_follow_global);
    w.str(&m.translation_provider_id)?;
    w.str(&m.translation_model_id)?;
    w.str(&m.translation_target_language)?;
    w.str(&m.speech_provider_id)?;
    w.str(&m.speech_model_id)?;
    w.str(&m.stt_provider_id)?;
    w.str(&m.stt_model_id)
}

pub(crate) fn read_default_models(r: &mut BinReader<'_>) -> WireResult<DefaultModelsPrefs> {
    Ok(DefaultModelsPrefs {
        global_provider_id: r.string()?,
        global_model_id: r.string()?,
        title_follow_global: r.bool()?,
        title_provider_id: r.string()?,
        title_model_id: r.string()?,
        title_prompt_template: r.string()?,
        summary_follow_global: r.bool()?,
        summary_provider_id: r.string()?,
        summary_model_id: r.string()?,
        translation_follow_global: r.bool()?,
        translation_provider_id: r.string()?,
        translation_model_id: r.string()?,
        translation_target_language: r.string()?,
        speech_provider_id: r.string()?,
        speech_model_id: r.string()?,
        stt_provider_id: r.string()?,
        stt_model_id: r.string()?,
    })
}
