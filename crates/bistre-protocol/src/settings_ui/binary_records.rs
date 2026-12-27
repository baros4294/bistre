//! Binary wire encoders and decoders for [`AppSettings`] and [`UiPrefsRecord`].

use std::collections::BTreeMap;

use crate::binary_ipc::{BinReader, BinWriter};
use crate::{AppSettings, BistreResult, MoneyMicros, TrustPreset, UnattendedPolicy};

use super::UiPrefsRecord;
use super::binary::{read_len, read_opt_i64, write_len, write_opt_i64};

const CUSTOM_THEME_KEYS: &[&str] = &[
    "bgCanvas",
    "bgSurface",
    "bgElevated",
    "inkPrimary",
    "inkSecondary",
    "inkMuted",
    "accentWax",
    "accentBrass",
    "borderHairline",
    "statusOk",
    "statusWarn",
    "statusErr",
];

fn read_string_vec(r: &mut BinReader<'_>, cap_hint: usize) -> BistreResult<Vec<String>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(cap_hint));
    for _ in 0..n {
        out.push(r.read_string()?);
    }
    Ok(out)
}

pub(super) fn write_app_settings(w: &mut BinWriter<'_>, s: &AppSettings) -> BistreResult<()> {
    w.write_str(&s.theme)?;
    w.write_str(&s.locale)?;
    w.write_str(s.trust_preset.as_str())?;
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
    w.write_str(s.unattended_policy.as_str())?;
    w.write_str(&s.reasoning_effort)?;
    w.write_bool(s.termux_bridge_enabled);
    w.write_str(&s.code_wrap_mode)?;
    w.write_bool(s.pricing_auto_refresh);
    w.write_str(&s.user_display_name)?;
    w.write_u8(s.auto_compact_at_percent);
    w.write_bool(s.persistent_mode);
    w.write_str(&s.user_avatar_path)?;
    w.write_bool(s.android_keep_ready);
    write_len(w, s.disabled_thinking_levels.len())?;
    for lvl in &s.disabled_thinking_levels {
        w.write_str(lvl)?;
    }
    w.write_str(&s.prompt_presets_json)?;
    w.write_bool(s.mask_window_title_and_notifications);
    Ok(())
}

pub(super) fn read_app_settings(r: &mut BinReader<'_>) -> BistreResult<AppSettings> {
    Ok(AppSettings {
        theme: r.read_string()?,
        locale: r.read_string()?,
        trust_preset: TrustPreset::parse(r.read_str()?),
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
        unattended_policy: UnattendedPolicy::parse(r.read_str()?),
        reasoning_effort: r.read_string()?,
        termux_bridge_enabled: r.read_bool()?,
        code_wrap_mode: r.read_string()?,
        pricing_auto_refresh: r.read_bool()?,
        user_display_name: r.read_string()?,
        auto_compact_at_percent: r.read_u8()?,
        persistent_mode: r.read_bool()?,
        user_avatar_path: r.read_string()?,
        android_keep_ready: r.read_bool()?,
        disabled_thinking_levels: read_string_vec(r, 16)?,
        prompt_presets_json: r.read_string()?,
        mask_window_title_and_notifications: r.read_bool()?,
    })
}

pub(crate) fn write_ui_prefs(w: &mut BinWriter<'_>, u: &UiPrefsRecord) -> BistreResult<()> {
    w.write_str(&u.chat_density)?;
    w.write_str(&u.message_nav_visibility)?;
    w.write_bool(u.show_user_avatar);
    w.write_bool(u.render_user_markdown);
    w.write_bool(u.render_math_formulas);
    w.write_bool(u.auto_collapse_code_blocks);
    w.write_bool(u.auto_collapse_thinking);
    w.write_bool(u.collapse_long_messages);
    w.write_bool(u.confirm_before_deleting_chat);
    w.write_bool(u.confirm_before_regenerating);
    w.write_str(&u.code_syntax_theme_light)?;
    w.write_str(&u.code_syntax_theme_dark)?;
    w.write_bool(u.desktop_notify_on_complete);
    w.write_bool(u.desktop_notify_on_approval);
    w.write_bool(u.desktop_notify_on_failure);
    w.write_bool(u.desktop_notify_sound);
    w.write_bool(u.run_on_startup);
    w.write_bool(u.system_tray_enabled);
    w.write_bool(u.computer_use_enabled);
    w.write_bool(u.new_chat_on_launch);
    w.write_bool(u.new_chat_on_assistant_switch);
    w.write_bool(u.new_chat_after_delete);
    w.write_bool(u.follow_while_streaming);
    let ct = u.extra.get("customTheme").and_then(|v| v.as_object());
    for &key in CUSTOM_THEME_KEYS {
        let val = ct.and_then(|m| m.get(key)).and_then(|v| v.as_str());
        w.write_opt_str(val)?;
    }
    let auto_contrast = ct
        .and_then(|m| m.get("autoContrast"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(true);
    w.write_bool(auto_contrast);
    Ok(())
}

pub(crate) fn read_ui_prefs(r: &mut BinReader<'_>) -> BistreResult<UiPrefsRecord> {
    let mut rec = UiPrefsRecord {
        chat_density: r.read_string()?,
        message_nav_visibility: r.read_string()?,
        show_user_avatar: r.read_bool()?,
        render_user_markdown: r.read_bool()?,
        render_math_formulas: r.read_bool()?,
        auto_collapse_code_blocks: r.read_bool()?,
        auto_collapse_thinking: r.read_bool()?,
        collapse_long_messages: r.read_bool()?,
        confirm_before_deleting_chat: r.read_bool()?,
        confirm_before_regenerating: r.read_bool()?,
        code_syntax_theme_light: r.read_string()?,
        code_syntax_theme_dark: r.read_string()?,
        desktop_notify_on_complete: r.read_bool()?,
        desktop_notify_on_approval: r.read_bool()?,
        desktop_notify_on_failure: r.read_bool()?,
        desktop_notify_sound: r.read_bool()?,
        run_on_startup: r.read_bool()?,
        system_tray_enabled: r.read_bool()?,
        computer_use_enabled: r.read_bool()?,
        new_chat_on_launch: r.read_bool()?,
        new_chat_on_assistant_switch: r.read_bool()?,
        new_chat_after_delete: r.read_bool()?,
        follow_while_streaming: r.read_bool()?,
        extra: BTreeMap::new(),
    };
    let mut ct = serde_json::Map::new();
    for &key in CUSTOM_THEME_KEYS {
        if let Some(val) = r.read_opt_string()? {
            ct.insert(key.to_owned(), serde_json::Value::String(val));
        }
    }
    let auto_contrast = r.read_bool()?;
    if !ct.is_empty() || !auto_contrast {
        ct.insert(
            "autoContrast".to_owned(),
            serde_json::Value::Bool(auto_contrast),
        );
        rec.extra
            .insert("customTheme".to_owned(), serde_json::Value::Object(ct));
    }
    Ok(rec)
}
