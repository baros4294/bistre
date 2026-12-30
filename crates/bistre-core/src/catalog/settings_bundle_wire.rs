//! Wire-format types and zero-DOM / zero-`flatten` serde implementations for v2 settings bundles.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap};
use std::fmt;

use bistre_protocol::{AppSettings, AssistantRecord, CronJobRecord, MemoryEntryRecord};
use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde::ser::SerializeStruct;
use serde::{Deserialize, Serialize, Serializer};
use serde_json::value::RawValue;

use crate::assistant_tools::AssistantToolOverrides;
use crate::catalog::settings_import_guard::HIGH_RISK_UI_PREF_FLAGS;
use crate::mcp::McpServerConfig;

/// Validated raw JSON payload stored without `serde_json::Value` DOM allocation.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(transparent)]
pub(crate) struct RawJson(Box<RawValue>);

impl RawJson {
    pub(crate) fn get(&self) -> &str {
        self.0.get()
    }
}

impl PartialEq for RawJson {
    fn eq(&self, other: &Self) -> bool {
        self.0.get() == other.0.get()
    }
}

impl Eq for RawJson {}

pub(crate) fn parse_raw_json(raw: &str) -> Result<RawJson, serde_json::Error> {
    let boxed: Box<RawValue> = serde_json::from_str(raw)?;
    Ok(RawJson(boxed))
}

#[derive(Debug, Clone, Default, Serialize, ThinDeserialize)]
#[serde(default)]
pub(crate) struct SettingsBundleV2 {
    pub(crate) version: u32,
    pub(crate) settings: AppSettings,
    pub(crate) ui_prefs: Option<RawJson>,
    pub(crate) default_models: Option<RawJson>,
    pub(crate) favorite_models: Option<RawJson>,
    pub(crate) history_message_limit: Option<String>,
    pub(crate) media_options: Option<RawJson>,
    pub(crate) assistants: Vec<ExportedAssistant>,
    pub(crate) agent: ExportedAgentSettings,
    pub(crate) memories: Vec<MemoryEntryRecord>,
    pub(crate) schedules: Vec<CronJobRecord>,
}

#[derive(Debug, Clone)]
pub(crate) struct ExportedAssistant {
    pub(crate) record: AssistantRecord,
    pub(crate) opening_message: String,
    pub(crate) tool_overrides: Option<AssistantToolOverrides>,
}

impl Serialize for ExportedAssistant {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut state = serializer.serialize_struct("ExportedAssistant", 16)?;
        state.serialize_field("id", &self.record.id)?;
        state.serialize_field("name", &self.record.name)?;
        state.serialize_field("role_subtitle", &self.record.role_subtitle)?;
        state.serialize_field("system_prompt", &self.record.system_prompt)?;
        state.serialize_field("default_mode", &self.record.default_mode)?;
        state.serialize_field("badge_code", &self.record.badge_code)?;
        state.serialize_field("icon_slug", &self.record.icon_slug)?;
        state.serialize_field("default_provider_id", &self.record.default_provider_id)?;
        state.serialize_field("default_model_id", &self.record.default_model_id)?;
        state.serialize_field("temperature_milli", &self.record.temperature_milli)?;
        state.serialize_field("max_output_tokens", &self.record.max_output_tokens)?;
        state.serialize_field("top_p_milli", &self.record.top_p_milli)?;
        state.serialize_field("is_builtin", &self.record.is_builtin)?;
        state.serialize_field("created_at_ms", &self.record.created_at_ms)?;
        state.serialize_field("opening_message", &self.opening_message)?;
        state.serialize_field("tool_overrides", &self.tool_overrides)?;
        state.end()
    }
}

impl<'de> Deserialize<'de> for ExportedAssistant {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ExportedAssistantVisitor;

        impl<'de> Visitor<'de> for ExportedAssistantVisitor {
            type Value = ExportedAssistant;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an ExportedAssistant JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut id, mut name, mut role_subtitle, mut system_prompt) =
                    (None, None, None, None);
                let (mut default_mode, mut badge_code, mut icon_slug) = (None, None, None);
                let (mut default_provider_id, mut default_model_id) = (None, None);
                let (mut temperature_milli, mut max_output_tokens, mut top_p_milli) =
                    (None, None, None);
                let (mut is_builtin, mut created_at_ms) = (None, None);
                let mut opening_message = String::new();
                let mut tool_overrides = None;

                while let Some(key) = map.next_key::<Cow<'_, str>>()? {
                    match key.as_ref() {
                        "id" => id = Some(map.next_value()?),
                        "name" => name = Some(map.next_value()?),
                        "role_subtitle" => role_subtitle = Some(map.next_value()?),
                        "system_prompt" => system_prompt = Some(map.next_value()?),
                        "default_mode" => default_mode = Some(map.next_value()?),
                        "badge_code" => badge_code = Some(map.next_value()?),
                        "icon_slug" => icon_slug = Some(map.next_value()?),
                        "default_provider_id" => default_provider_id = Some(map.next_value()?),
                        "default_model_id" => default_model_id = Some(map.next_value()?),
                        "temperature_milli" => temperature_milli = map.next_value()?,
                        "max_output_tokens" => max_output_tokens = map.next_value()?,
                        "top_p_milli" => top_p_milli = map.next_value()?,
                        "is_builtin" => is_builtin = Some(map.next_value()?),
                        "created_at_ms" => created_at_ms = Some(map.next_value()?),
                        "opening_message" => opening_message = map.next_value()?,
                        "tool_overrides" => tool_overrides = map.next_value()?,
                        _ => {
                            map.next_value::<de::IgnoredAny>()?;
                        }
                    }
                }

                let req = |opt: Option<String>, field: &'static str| {
                    opt.ok_or_else(|| de::Error::missing_field(field))
                };
                Ok(ExportedAssistant {
                    record: AssistantRecord {
                        id: req(id, "id")?,
                        name: req(name, "name")?,
                        role_subtitle: req(role_subtitle, "role_subtitle")?,
                        system_prompt: req(system_prompt, "system_prompt")?,
                        default_mode: default_mode
                            .ok_or_else(|| de::Error::missing_field("default_mode"))?,
                        badge_code: req(badge_code, "badge_code")?,
                        icon_slug: req(icon_slug, "icon_slug")?,
                        default_provider_id: req(default_provider_id, "default_provider_id")?,
                        default_model_id: req(default_model_id, "default_model_id")?,
                        temperature_milli,
                        max_output_tokens,
                        top_p_milli,
                        is_builtin: is_builtin
                            .ok_or_else(|| de::Error::missing_field("is_builtin"))?,
                        created_at_ms: created_at_ms
                            .ok_or_else(|| de::Error::missing_field("created_at_ms"))?,
                    },
                    opening_message,
                    tool_overrides,
                })
            }
        }

        deserializer.deserialize_map(ExportedAssistantVisitor)
    }
}

#[derive(Debug, Clone, Default, Serialize, ThinDeserialize)]
#[serde(default)]
pub(crate) struct ExportedAgentSettings {
    pub(crate) web_search: Option<String>,
    pub(crate) tool_permissions: Option<RawJson>,
    pub(crate) mcp_servers: Vec<McpServerConfig>,
}

fn parse_raw_object(raw: &str) -> Result<BTreeMap<Cow<'_, str>, &RawValue>, serde_json::Error> {
    serde_json::from_str(raw)
}

/// Extracts a single boolean flag from a JSON object string without allocating a `Value` DOM.
pub(crate) fn extract_ui_pref_bool(raw: &str, flag_key: &str) -> Result<bool, serde_json::Error> {
    let map = parse_raw_object(raw)?;
    Ok(map.get(flag_key).is_some_and(|v| v.get() == "true"))
}

#[derive(Default)]
pub(crate) struct UiPrefsRiskScan {
    pub(crate) has_high_risk_key: bool,
    pub(crate) enabled_flags: Vec<&'static str>,
}

/// Scans a `ui_prefs` JSON payload for high-risk keys and enabled privilege flags without `Value` DOM.
pub(crate) fn scan_ui_prefs_risk(raw: &str, is_risk_key: fn(&str) -> bool) -> UiPrefsRiskScan {
    let Ok(map) = parse_raw_object(raw) else {
        return UiPrefsRiskScan::default();
    };
    let mut scan = UiPrefsRiskScan::default();
    for (key, val) in &map {
        if is_risk_key(key.as_ref()) {
            scan.has_high_risk_key = true;
        }
        if let Some(&flag) = HIGH_RISK_UI_PREF_FLAGS.iter().find(|&&f| f == key.as_ref())
            && val.get() == "true"
        {
            scan.enabled_flags.push(flag);
        }
    }
    scan
}

/// Extracts string-valued entries from a `tool_permissions` JSON object without `Value` DOM.
pub(crate) fn parse_perm_string_map(raw: &str) -> HashMap<String, String> {
    let Ok(map) = parse_raw_object(raw) else {
        return HashMap::new();
    };
    map.into_iter()
        .filter_map(|(k, v)| match serde_json::from_str::<String>(v.get()) {
            Ok(s) => Some((k.into_owned(), s)),
            Err(_) => None,
        })
        .collect()
}

/// Returns `true` if two JSON object payloads differ (or cannot be compared as flat string maps).
pub(crate) fn raw_string_maps_differ(a: &str, b: &str) -> bool {
    let (Ok(ma), Ok(mb)) = (parse_raw_object(a), parse_raw_object(b)) else {
        return true;
    };
    if ma.len() != mb.len() {
        return true;
    }
    for (k, va) in &ma {
        let Some(vb) = mb.get(k) else {
            return true;
        };
        match (
            serde_json::from_str::<String>(va.get()),
            serde_json::from_str::<String>(vb.get()),
        ) {
            (Ok(sa), Ok(sb)) if sa == sb => {}
            _ => return true,
        }
    }
    false
}
