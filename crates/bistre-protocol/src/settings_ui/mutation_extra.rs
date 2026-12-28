//! Validation and mutation handlers for non-projected/custom-UI settings fields.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;

use serde::de::{self, Deserialize, Deserializer, MapAccess, Visitor};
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

enum CustomThemeEntry<'a> {
    Bool(bool),
    Str(Cow<'a, str>),
}

impl<'de> Deserialize<'de> for CustomThemeEntry<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EntryVisitor;

        impl<'de> Visitor<'de> for EntryVisitor {
            type Value = CustomThemeEntry<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a boolean or hex color string")
            }

            fn visit_bool<E: de::Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(CustomThemeEntry::Bool(v))
            }

            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(CustomThemeEntry::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(CustomThemeEntry::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(CustomThemeEntry::Str(Cow::Owned(v)))
            }
        }

        deserializer.deserialize_any(EntryVisitor)
    }
}

struct ParsedCustomTheme {
    auto_contrast: bool,
    tokens: BTreeMap<String, String>,
}

impl<'de> Deserialize<'de> for ParsedCustomTheme {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ThemeVisitor;

        impl<'de> Visitor<'de> for ThemeVisitor {
            type Value = ParsedCustomTheme;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a customTheme JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut auto_contrast = true;
                let mut tokens = BTreeMap::new();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    let entry = map.next_value::<Option<CustomThemeEntry<'de>>>()?;
                    if key.as_ref() == "autoContrast" {
                        let Some(CustomThemeEntry::Bool(b)) = entry else {
                            return Err(de::Error::custom("autoContrast must be bool"));
                        };
                        auto_contrast = b;
                        continue;
                    }
                    if !CUSTOM_THEME_TOKEN_KEYS.contains(&key.as_ref()) {
                        return Err(de::Error::custom("unknown customTheme key"));
                    }
                    let Some(val) = entry else {
                        tokens.remove(key.as_ref());
                        continue;
                    };
                    let CustomThemeEntry::Str(hex_str) = val else {
                        return Err(de::Error::custom("customTheme token must be string"));
                    };
                    let clean = hex_str.trim();
                    if clean.is_empty() {
                        tokens.remove(key.as_ref());
                    } else {
                        tokens.insert(key.into_owned(), clean.to_owned());
                    }
                }
                Ok(ParsedCustomTheme {
                    auto_contrast,
                    tokens,
                })
            }
        }

        deserializer.deserialize_map(ThemeVisitor)
    }
}

fn apply_custom_theme_json(u: &mut UiPrefsRecord, raw: &str) -> BistreResult<()> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        u.extra.remove("customTheme");
        return Ok(());
    }
    let parsed: ParsedCustomTheme =
        serde_json::from_str(trimmed).map_err(|_| invalid("setting_invalid_custom_theme"))?;
    let mut normalized = Map::new();
    for (k, clean) in parsed.tokens {
        normalized.insert(k, Value::String(normalize_hex_color(&clean)?));
    }
    if normalized.is_empty() && parsed.auto_contrast {
        u.extra.remove("customTheme");
    } else {
        normalized.insert("autoContrast".to_owned(), Value::Bool(parsed.auto_contrast));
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

struct JsonObjectOnly;

impl<'de> Deserialize<'de> for JsonObjectOnly {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectOnlyVisitor;
        impl<'de> Visitor<'de> for ObjectOnlyVisitor {
            type Value = JsonObjectOnly;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<de::IgnoredAny, de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(JsonObjectOnly)
            }
        }
        deserializer.deserialize_map(ObjectOnlyVisitor)
    }
}

fn validate_json_object_or_empty(raw: &str, detail: &'static str) -> BistreResult<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    serde_json::from_str::<JsonObjectOnly>(trimmed).map_err(|_| invalid(detail))?;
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
        _ => return Ok(false),
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::{apply_custom_theme_json, validate_json_object_or_empty};
    use crate::settings_ui::schema::UiPrefsRecord;
    use crate::{BistreResult, DiagnosticKey};

    #[test]
    fn validate_json_object_or_empty_accepts_objects_and_rejects_non_objects() -> BistreResult<()> {
        assert_eq!(validate_json_object_or_empty("   ", "bad_obj")?, "");
        assert_eq!(
            validate_json_object_or_empty(r#" {"x":1,"nested":[true,null]} "#, "bad_obj")?,
            r#"{"x":1,"nested":[true,null]}"#
        );
        for bad in ["[]", r#""str""#, "42", "true", "null", "{broken"] {
            let err = validate_json_object_or_empty(bad, "bad_obj").err();
            assert_eq!(
                err.map(|e| (e.key, e.detail_code)),
                Some((DiagnosticKey::InvalidInput, Some("bad_obj".to_owned())))
            );
        }
        Ok(())
    }

    #[test]
    fn apply_custom_theme_json_validates_tokens_and_rejects_bad_shapes() {
        let mut prefs = UiPrefsRecord::default();
        assert!(
            apply_custom_theme_json(
                &mut prefs,
                r#"{"bgCanvas":"aabbcc","inkPrimary":null,"autoContrast":false}"#
            )
            .is_ok()
        );
        let theme = prefs.extra.get("customTheme");
        assert_eq!(
            theme
                .and_then(|v| v.get("bgCanvas"))
                .and_then(serde_json::Value::as_str),
            Some("#AABBCC")
        );
        assert_eq!(
            theme
                .and_then(|v| v.get("autoContrast"))
                .and_then(serde_json::Value::as_bool),
            Some(false)
        );
        for bad in [
            "[]",
            r##"{"unknown":"#112233"}"##,
            r#"{"autoContrast":"yes"}"#,
            r#"{"bgCanvas":123}"#,
        ] {
            let err = apply_custom_theme_json(&mut prefs, bad).err();
            assert_eq!(
                err.and_then(|e| e.detail_code).as_deref(),
                Some("setting_invalid_custom_theme")
            );
        }
        let bad_hex = apply_custom_theme_json(&mut prefs, r#"{"bgCanvas":"xyz"}"#).err();
        assert_eq!(
            bad_hex.and_then(|e| e.detail_code).as_deref(),
            Some("setting_invalid_hex_color")
        );
    }
}
