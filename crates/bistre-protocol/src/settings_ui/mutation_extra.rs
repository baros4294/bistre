//! Validation and mutation handlers for non-projected/custom-UI settings fields.

use serde_json::{Map, Value};

use super::schema::{SettingId, SettingMutation, SettingValue, UiPrefsRecord};
use crate::{AppSettings, BistreError, BistreResult, DiagnosticKey};

const CUSTOM_THEME_TOKEN_KEYS: &[&str] = &[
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

fn invalid(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn expect_bool(v: &SettingValue) -> BistreResult<bool> {
    match v {
        SettingValue::Bool(b) => Ok(*b),
        _ => Err(invalid("setting_expected_bool")),
    }
}

fn expect_text(v: &SettingValue) -> BistreResult<&str> {
    match v {
        SettingValue::Text(s) => Ok(s.as_str()),
        _ => Err(invalid("setting_expected_text")),
    }
}

fn is_valid_syntax_theme(v: &str) -> bool {
    matches!(
        v,
        "" | "sepia_warm" | "github_light" | "espresso_amber" | "slate_dark"
    )
}

fn normalize_hex_color(raw: &str) -> BistreResult<String> {
    let trimmed = raw.trim();
    let stripped = trimmed.strip_prefix('#').unwrap_or(trimmed);
    if stripped.len() != 6 || !stripped.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(invalid("setting_invalid_hex_color"));
    }
    Ok(format!("#{}", stripped.to_ascii_uppercase()))
}

fn apply_custom_theme_json(u: &mut UiPrefsRecord, raw: &str) -> BistreResult<()> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        u.extra.remove("customTheme");
        return Ok(());
    }
    let parsed: Value =
        serde_json::from_str(trimmed).map_err(|_| invalid("setting_invalid_custom_theme"))?;
    let Some(obj) = parsed.as_object() else {
        return Err(invalid("setting_invalid_custom_theme"));
    };
    let mut normalized = Map::new();
    let mut auto_contrast = true;
    let mut token_count = 0usize;
    for (k, v) in obj {
        if k == "autoContrast" {
            let Some(b) = v.as_bool() else {
                return Err(invalid("setting_invalid_custom_theme"));
            };
            auto_contrast = b;
            continue;
        }
        if !CUSTOM_THEME_TOKEN_KEYS.contains(&k.as_str()) {
            return Err(invalid("setting_invalid_custom_theme"));
        }
        if v.is_null() {
            continue;
        }
        let Some(hex_str) = v.as_str() else {
            return Err(invalid("setting_invalid_custom_theme"));
        };
        let clean = hex_str.trim();
        if clean.is_empty() {
            continue;
        }
        normalized.insert(k.clone(), Value::String(normalize_hex_color(clean)?));
        token_count += 1;
    }
    if token_count == 0 && auto_contrast {
        u.extra.remove("customTheme");
    } else {
        normalized.insert("autoContrast".to_owned(), Value::Bool(auto_contrast));
        u.extra
            .insert("customTheme".to_owned(), Value::Object(normalized));
    }
    Ok(())
}

/// Applies non-projected `UiPrefsRecord` mutations (syntax themes, avatar toggle, custom theme JSON).
pub(super) fn apply_extra_ui_pref_mutation(
    u: &mut UiPrefsRecord,
    m: &SettingMutation,
) -> BistreResult<bool> {
    match m.id {
        SettingId::ShowUserAvatar => u.show_user_avatar = expect_bool(&m.value)?,
        SettingId::CodeSyntaxThemeLight => {
            let v = expect_text(&m.value)?.trim();
            if !is_valid_syntax_theme(v) {
                return Err(invalid("setting_invalid_syntax_theme"));
            }
            v.clone_into(&mut u.code_syntax_theme_light);
        }
        SettingId::CodeSyntaxThemeDark => {
            let v = expect_text(&m.value)?.trim();
            if !is_valid_syntax_theme(v) {
                return Err(invalid("setting_invalid_syntax_theme"));
            }
            v.clone_into(&mut u.code_syntax_theme_dark);
        }
        SettingId::CustomThemeJson => apply_custom_theme_json(u, expect_text(&m.value)?)?,
        _ => return Ok(false),
    }
    Ok(true)
}

fn parse_disabled_thinking_levels(raw: &str) -> BistreResult<Vec<String>> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let items: Vec<String> = serde_json::from_str(trimmed)
        .map_err(|_| invalid("setting_invalid_disabled_thinking_levels"))?;
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let key = item.trim().to_ascii_lowercase();
        if !matches!(
            key.as_str(),
            "off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        ) {
            return Err(invalid("setting_invalid_disabled_thinking_levels"));
        }
        out.push(key);
    }
    out.sort();
    out.dedup();
    Ok(out)
}

fn validate_json_object_or_empty(raw: &str, detail: &'static str) -> BistreResult<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    let parsed: Value = serde_json::from_str(trimmed).map_err(|_| invalid(detail))?;
    if !parsed.is_object() {
        return Err(invalid(detail));
    }
    Ok(trimmed.to_owned())
}

fn validate_json_array_or_empty(raw: &str, detail: &'static str) -> BistreResult<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    let parsed: Value = serde_json::from_str(trimmed).map_err(|_| invalid(detail))?;
    if !parsed.is_array() {
        return Err(invalid(detail));
    }
    Ok(trimmed.to_owned())
}

/// Applies non-projected `AppSettings` mutations (fonts, sidebar, active model, JSON fields).
pub(super) fn apply_extra_app_mutation(
    s: &mut AppSettings,
    m: &SettingMutation,
) -> BistreResult<bool> {
    match m.id {
        SettingId::ProseFontFamily => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.prose_font_family),
        SettingId::ProseFontPath => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.prose_font_path),
        SettingId::MonoFontFamily => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.mono_font_family),
        SettingId::MonoFontPath => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.mono_font_path),
        SettingId::SidebarOpen => s.sidebar_open = expect_bool(&m.value)?,
        SettingId::ActiveProviderId => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.active_provider_id),
        SettingId::ActiveModelId => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.active_model_id),
        SettingId::WindowBoundsJson => {
            s.window_bounds_json = validate_json_object_or_empty(
                expect_text(&m.value)?,
                "setting_invalid_window_bounds",
            )?;
        }
        SettingId::CustomShortcutsJson => {
            s.custom_shortcuts_json = validate_json_object_or_empty(
                expect_text(&m.value)?,
                "setting_invalid_custom_shortcuts",
            )?;
        }
        SettingId::UserAvatarPath => expect_text(&m.value)?
            .trim()
            .clone_into(&mut s.user_avatar_path),
        SettingId::DisabledThinkingLevels => {
            s.disabled_thinking_levels = parse_disabled_thinking_levels(expect_text(&m.value)?)?;
        }
        SettingId::PromptPresetsJson => {
            s.prompt_presets_json = validate_json_array_or_empty(
                expect_text(&m.value)?,
                "setting_invalid_prompt_presets",
            )?;
        }
        _ => return Ok(false),
    }
    Ok(true)
}
