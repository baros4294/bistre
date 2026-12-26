//! Compact little-endian binary wire codec for [`SettingsProjection`] and
//! [`SettingMutationResult`]. Eliminates UI-isolate JSON decoding for settings.

use crate::binary_ipc::{BinReader, BinWriter, MAX_BINARY_ARRAY_ITEMS};
use crate::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, MoneyMicros, TrustPreset,
    UnattendedPolicy,
};

use super::{
    ChoicePresentation, ControlChoice, ControlSpec, SettingId, SettingMutationResult,
    SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingsProjection, UiPrefsRecord,
};

const BIN_WIRE_VERSION: u8 = 1;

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

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "settings_projection_bin")
}

fn read_len(r: &mut BinReader<'_>) -> BistreResult<usize> {
    let n = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    if n > MAX_BINARY_ARRAY_ITEMS {
        return Err(decode_err());
    }
    Ok(n)
}

fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

fn setting_id_str(id: SettingId) -> BistreResult<String> {
    let raw = serde_json::to_string(&id).map_err(|_| decode_err())?;
    Ok(raw.trim_matches('"').to_owned())
}

fn setting_id_from_str(s: &str) -> SettingId {
    let quoted = format!("\"{s}\"");
    serde_json::from_str(&quoted).unwrap_or(SettingId::Unknown)
}

const fn tab_to_u8(t: SettingTabId) -> u8 {
    match t {
        SettingTabId::General => 0,
        SettingTabId::Appearance => 1,
        SettingTabId::DefaultModels => 2,
        SettingTabId::Trust => 3,
        SettingTabId::Agent => 4,
        SettingTabId::Data => 5,
        SettingTabId::Unknown => 6,
    }
}

const fn tab_from_u8(v: u8) -> SettingTabId {
    match v {
        0 => SettingTabId::General,
        1 => SettingTabId::Appearance,
        2 => SettingTabId::DefaultModels,
        3 => SettingTabId::Trust,
        4 => SettingTabId::Agent,
        5 => SettingTabId::Data,
        _ => SettingTabId::Unknown,
    }
}

const fn platform_to_u8(p: SettingPlatform) -> u8 {
    match p {
        SettingPlatform::Desktop => 0,
        SettingPlatform::DesktopNonWayland => 1,
        SettingPlatform::Windows => 2,
        SettingPlatform::Android => 3,
        SettingPlatform::DesktopOrAndroid => 4,
        SettingPlatform::All => 5,
    }
}

const fn platform_from_u8(v: u8) -> SettingPlatform {
    match v {
        0 => SettingPlatform::Desktop,
        1 => SettingPlatform::DesktopNonWayland,
        2 => SettingPlatform::Windows,
        3 => SettingPlatform::Android,
        4 => SettingPlatform::DesktopOrAndroid,
        _ => SettingPlatform::All,
    }
}

const fn pres_to_u8(p: ChoicePresentation) -> u8 {
    match p {
        ChoicePresentation::Segmented => 0,
        ChoicePresentation::OptionList => 1,
        ChoicePresentation::Dropdown => 2,
        ChoicePresentation::SearchableDropdown => 3,
    }
}

const fn pres_from_u8(v: u8) -> ChoicePresentation {
    match v {
        0 => ChoicePresentation::Segmented,
        1 => ChoicePresentation::OptionList,
        3 => ChoicePresentation::SearchableDropdown,
        _ => ChoicePresentation::Dropdown,
    }
}

fn write_opt_i64(w: &mut BinWriter<'_>, v: Option<i64>) {
    match v {
        Some(n) => {
            w.write_u8(1);
            w.write_i64(n);
        }
        None => w.write_u8(0),
    }
}

fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(r.read_i64()?)),
        _ => Err(decode_err()),
    }
}

fn write_control(w: &mut BinWriter<'_>, ctrl: &ControlSpec) -> BistreResult<()> {
    match ctrl {
        ControlSpec::Toggle { value } => {
            w.write_u8(0);
            w.write_bool(*value);
        }
        ControlSpec::SegmentedChoice {
            value,
            choices,
            presentation,
        } => {
            w.write_u8(1);
            w.write_str(value)?;
            w.write_u8(pres_to_u8(*presentation));
            write_len(w, choices.len())?;
            for c in choices {
                w.write_str(&c.value)?;
                w.write_str(&c.label_key)?;
                w.write_opt_str(c.literal_label.as_deref())?;
                w.write_opt_str(c.icon.as_deref())?;
                write_len(w, c.search_terms.len())?;
                for term in &c.search_terms {
                    w.write_str(term)?;
                }
            }
        }
        ControlSpec::Slider {
            value,
            min,
            max,
            step,
            default_value,
            unit_key,
            scale_divisor,
        } => {
            w.write_u8(2);
            w.write_i64(*value);
            w.write_i64(*min);
            w.write_i64(*max);
            w.write_i64(*step);
            w.write_i64(*default_value);
            w.write_opt_str(unit_key.as_deref())?;
            write_opt_i64(w, *scale_divisor);
        }
        ControlSpec::Text {
            value,
            placeholder_key,
            secret,
            technical_ltr,
        } => {
            w.write_u8(3);
            w.write_str(value)?;
            w.write_opt_str(placeholder_key.as_deref())?;
            w.write_bool(*secret);
            w.write_bool(*technical_ltr);
        }
        ControlSpec::Action {
            action_id,
            label_key,
            destructive,
        } => {
            w.write_u8(4);
            w.write_str(action_id)?;
            w.write_str(label_key)?;
            w.write_bool(*destructive);
        }
    }
    Ok(())
}

fn read_control(r: &mut BinReader<'_>) -> BistreResult<ControlSpec> {
    match r.read_u8()? {
        0 => Ok(ControlSpec::Toggle {
            value: r.read_bool()?,
        }),
        1 => {
            let value = r.read_string()?;
            let presentation = pres_from_u8(r.read_u8()?);
            let n = read_len(r)?;
            let mut choices = Vec::with_capacity(n.min(32));
            for _ in 0..n {
                let value = r.read_string()?;
                let label_key = r.read_string()?;
                let literal_label = r.read_opt_string()?;
                let icon = r.read_opt_string()?;
                let m = read_len(r)?;
                let mut search_terms = Vec::with_capacity(m.min(16));
                for _ in 0..m {
                    search_terms.push(r.read_string()?);
                }
                choices.push(ControlChoice {
                    value,
                    label_key,
                    literal_label,
                    icon,
                    search_terms,
                });
            }
            Ok(ControlSpec::SegmentedChoice {
                value,
                choices,
                presentation,
            })
        }
        2 => Ok(ControlSpec::Slider {
            value: r.read_i64()?,
            min: r.read_i64()?,
            max: r.read_i64()?,
            step: r.read_i64()?,
            default_value: r.read_i64()?,
            unit_key: r.read_opt_string()?,
            scale_divisor: read_opt_i64(r)?,
        }),
        3 => Ok(ControlSpec::Text {
            value: r.read_string()?,
            placeholder_key: r.read_opt_string()?,
            secret: r.read_bool()?,
            technical_ltr: r.read_bool()?,
        }),
        4 => Ok(ControlSpec::Action {
            action_id: r.read_string()?,
            label_key: r.read_string()?,
            destructive: r.read_bool()?,
        }),
        _ => Err(decode_err()),
    }
}

fn write_projection_body(w: &mut BinWriter<'_>, proj: &SettingsProjection) -> BistreResult<()> {
    w.write_u32(proj.schema_version);
    write_len(w, proj.sections.len())?;
    for sec in &proj.sections {
        w.write_str(&sec.id)?;
        w.write_u8(tab_to_u8(sec.tab));
        w.write_str(&sec.title_key)?;
        write_len(w, sec.rows.len())?;
        for row in &sec.rows {
            w.write_str(&setting_id_str(row.id)?)?;
            w.write_str(&row.anchor_key)?;
            w.write_u8(tab_to_u8(row.tab));
            w.write_str(&row.section_id)?;
            w.write_str(&row.label_key)?;
            w.write_opt_str(row.description_key.as_deref())?;
            w.write_u8(platform_to_u8(row.platform));
            write_control(w, &row.control)?;
            w.write_opt_str(row.slash_verb.as_deref())?;
        }
    }
    Ok(())
}

fn read_projection_body(r: &mut BinReader<'_>) -> BistreResult<SettingsProjection> {
    let schema_version = r.read_u32()?;
    let sec_len = read_len(r)?;
    let mut sections = Vec::with_capacity(sec_len.min(32));
    for _ in 0..sec_len {
        let id = r.read_string()?;
        let tab = tab_from_u8(r.read_u8()?);
        let title_key = r.read_string()?;
        let row_len = read_len(r)?;
        let mut rows = Vec::with_capacity(row_len.min(64));
        for _ in 0..row_len {
            rows.push(SettingRow {
                id: setting_id_from_str(r.read_str()?),
                anchor_key: r.read_string()?,
                tab: tab_from_u8(r.read_u8()?),
                section_id: r.read_string()?,
                label_key: r.read_string()?,
                description_key: r.read_opt_string()?,
                platform: platform_from_u8(r.read_u8()?),
                control: read_control(r)?,
                slash_verb: r.read_opt_string()?,
            });
        }
        sections.push(SettingSection {
            id,
            tab,
            title_key,
            rows,
        });
    }
    Ok(SettingsProjection {
        schema_version,
        sections,
    })
}

fn write_app_settings(w: &mut BinWriter<'_>, s: &AppSettings) -> BistreResult<()> {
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

fn read_app_settings(r: &mut BinReader<'_>) -> BistreResult<AppSettings> {
    let theme = r.read_string()?;
    let locale = r.read_string()?;
    let trust_preset = TrustPreset::parse(r.read_str()?);
    let wallet_daily_ceiling_micros = read_opt_i64(r)?.map(MoneyMicros::from_micros);
    let provider_stateless_default = r.read_bool()?;
    let font_size_px = r.read_u32()?;
    let line_height_bps = r.read_u32()?;
    let reading_width_px = r.read_u32()?;
    let prose_font_family = r.read_string()?;
    let prose_font_path = r.read_string()?;
    let mono_font_family = r.read_string()?;
    let mono_font_path = r.read_string()?;
    let accent_preset = r.read_string()?;
    let custom_accent_hex = r.read_string()?;
    let sidebar_open = r.read_bool()?;
    let send_on_enter = r.read_bool()?;
    let reduce_motion_override = r.read_bool()?;
    let show_token_metrics = r.read_bool()?;
    let active_provider_id = r.read_string()?;
    let active_model_id = r.read_string()?;
    let ota_feed_url = r.read_string()?;
    let ota_channel = r.read_string()?;
    let ota_auto_check = r.read_bool()?;
    let window_bounds_json = r.read_string()?;
    let custom_shortcuts_json = r.read_string()?;
    let keep_awake_while_running = r.read_bool()?;
    let windows_keep_awake_on_battery = r.read_bool()?;
    let daemon_keep_alive_when_active = r.read_bool()?;
    let unattended_policy = UnattendedPolicy::parse(r.read_str()?);
    let reasoning_effort = r.read_string()?;
    let termux_bridge_enabled = r.read_bool()?;
    let code_wrap_mode = r.read_string()?;
    let pricing_auto_refresh = r.read_bool()?;
    let user_display_name = r.read_string()?;
    let auto_compact_at_percent = r.read_u8()?;
    let persistent_mode = r.read_bool()?;
    let user_avatar_path = r.read_string()?;
    let android_keep_ready = r.read_bool()?;
    let n = read_len(r)?;
    let mut disabled_thinking_levels = Vec::with_capacity(n.min(16));
    for _ in 0..n {
        disabled_thinking_levels.push(r.read_string()?);
    }
    let prompt_presets_json = r.read_string()?;
    let mask_window_title_and_notifications = r.read_bool()?;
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
        reasoning_effort,
        termux_bridge_enabled,
        code_wrap_mode,
        pricing_auto_refresh,
        user_display_name,
        auto_compact_at_percent,
        persistent_mode,
        user_avatar_path,
        android_keep_ready,
        disabled_thinking_levels,
        prompt_presets_json,
        mask_window_title_and_notifications,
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
        extra: std::collections::BTreeMap::new(),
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

/// Encodes a [`SettingsProjection`] into compact little-endian binary bytes.
pub fn encode_settings_projection(proj: &SettingsProjection) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(512);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_projection_body(&mut w, proj)?;
    Ok(out)
}

/// Decodes a [`SettingsProjection`] from compact little-endian binary bytes.
pub fn decode_settings_projection(bytes: &[u8]) -> BistreResult<SettingsProjection> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let proj = read_projection_body(&mut r)?;
    r.finish()?;
    Ok(proj)
}

/// Encodes a [`SettingMutationResult`] (settings, parsed UI prefs, and projection) into binary bytes.
pub fn encode_setting_mutation_result(res: &SettingMutationResult) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(1024);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_app_settings(&mut w, &res.settings)?;
    let ui_prefs = UiPrefsRecord::from_json(Some(&res.ui_prefs_json));
    write_ui_prefs(&mut w, &ui_prefs)?;
    write_projection_body(&mut w, &res.projection)?;
    Ok(out)
}

/// Decodes a [`SettingMutationResult`] from compact little-endian binary bytes.
pub fn decode_setting_mutation_result(bytes: &[u8]) -> BistreResult<SettingMutationResult> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let settings = read_app_settings(&mut r)?;
    let ui_prefs = read_ui_prefs(&mut r)?;
    let projection = read_projection_body(&mut r)?;
    r.finish()?;
    Ok(SettingMutationResult {
        settings,
        ui_prefs_json: ui_prefs.to_json_string(),
        projection,
    })
}
