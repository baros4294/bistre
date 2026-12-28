//! Direct `Serialize` and `Deserialize` implementations for settings schema types without
//! `serde::private::de::content` or `FlatMapSerializer`.

use std::fmt;

use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde::ser::{Serialize, SerializeMap, Serializer};
use serde_json::Value;

use super::schema::{CustomThemeOverrides, SettingValue, UiPrefsRecord};

impl Serialize for UiPrefsRecord {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let sidebar_tab = self.sidebar_tab.as_deref().filter(|s| !s.is_empty());
        let custom_theme = self.custom_theme.as_ref().filter(|ct| !ct.is_default());
        let extra_len = self.extra.len()
            + usize::from(sidebar_tab.is_some())
            + usize::from(custom_theme.is_some());
        let mut map = serializer.serialize_map(Some(23 + extra_len))?;
        map.serialize_entry("chatDensity", &self.chat_density)?;
        map.serialize_entry("messageNavVisibility", &self.message_nav_visibility)?;
        map.serialize_entry("showUserAvatar", &self.show_user_avatar)?;
        map.serialize_entry("renderUserMarkdown", &self.render_user_markdown)?;
        map.serialize_entry("renderMathFormulas", &self.render_math_formulas)?;
        map.serialize_entry("autoCollapseCodeBlocks", &self.auto_collapse_code_blocks)?;
        map.serialize_entry("autoCollapseThinking", &self.auto_collapse_thinking)?;
        map.serialize_entry("collapseLongMessages", &self.collapse_long_messages)?;
        map.serialize_entry(
            "confirmBeforeDeletingChat",
            &self.confirm_before_deleting_chat,
        )?;
        map.serialize_entry(
            "confirmBeforeRegenerating",
            &self.confirm_before_regenerating,
        )?;
        map.serialize_entry("codeSyntaxThemeLight", &self.code_syntax_theme_light)?;
        map.serialize_entry("codeSyntaxThemeDark", &self.code_syntax_theme_dark)?;
        map.serialize_entry("desktopNotifyOnComplete", &self.desktop_notify_on_complete)?;
        map.serialize_entry("desktopNotifyOnApproval", &self.desktop_notify_on_approval)?;
        map.serialize_entry("desktopNotifyOnFailure", &self.desktop_notify_on_failure)?;
        map.serialize_entry("desktopNotifySound", &self.desktop_notify_sound)?;
        map.serialize_entry("runOnStartup", &self.run_on_startup)?;
        map.serialize_entry("systemTrayEnabled", &self.system_tray_enabled)?;
        map.serialize_entry("computerUseEnabled", &self.computer_use_enabled)?;
        map.serialize_entry("newChatOnLaunch", &self.new_chat_on_launch)?;
        map.serialize_entry(
            "newChatOnAssistantSwitch",
            &self.new_chat_on_assistant_switch,
        )?;
        map.serialize_entry("newChatAfterDelete", &self.new_chat_after_delete)?;
        map.serialize_entry("followWhileStreaming", &self.follow_while_streaming)?;
        if let Some(tab) = sidebar_tab {
            map.serialize_entry("sidebarTab", tab)?;
        }
        if let Some(ct) = custom_theme {
            map.serialize_entry("customTheme", ct)?;
        }
        for (key, value) in &self.extra {
            map.serialize_entry(key, value)?;
        }
        map.end()
    }
}

impl<'de> de::Deserialize<'de> for SettingValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SettingValueVisitor;

        impl<'de> Visitor<'de> for SettingValueVisitor {
            type Value = SettingValue;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tagged SettingValue object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind: Option<String> = None;
                let mut value: Option<Value> = None;

                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "kind" => {
                            if kind.is_some() {
                                return Err(de::Error::duplicate_field("kind"));
                            }
                            kind = Some(map.next_value()?);
                        }
                        "value" => {
                            if value.is_some() {
                                return Err(de::Error::duplicate_field("value"));
                            }
                            value = Some(map.next_value()?);
                        }
                        _ => {
                            map.next_value::<de::IgnoredAny>()?;
                        }
                    }
                }

                let kind = kind.ok_or_else(|| de::Error::missing_field("kind"))?;
                match kind.as_str() {
                    "bool" => match value {
                        Some(Value::Bool(b)) => Ok(SettingValue::Bool(b)),
                        Some(_) => Err(de::Error::custom("expected bool for SettingValue::Bool")),
                        None => Err(de::Error::missing_field("value")),
                    },
                    "int" => match value {
                        Some(v) => v
                            .as_i64()
                            .map(SettingValue::Int)
                            .ok_or_else(|| de::Error::custom("expected i64 for SettingValue::Int")),
                        None => Err(de::Error::missing_field("value")),
                    },
                    "text" => match value {
                        Some(Value::String(s)) => Ok(SettingValue::Text(s)),
                        Some(_) => Err(de::Error::custom("expected string for SettingValue::Text")),
                        None => Err(de::Error::missing_field("value")),
                    },
                    "opt_int" => match value {
                        Some(Value::Null) => Ok(SettingValue::OptInt(None)),
                        Some(v) => v
                            .as_i64()
                            .map(|n| SettingValue::OptInt(Some(n)))
                            .ok_or_else(|| {
                                de::Error::custom("expected i64 or null for SettingValue::OptInt")
                            }),
                        None => Err(de::Error::missing_field("value")),
                    },
                    "action" => match value {
                        None | Some(Value::Null) => Ok(SettingValue::Action),
                        Some(_) => Err(de::Error::custom(
                            "unexpected value for SettingValue::Action",
                        )),
                    },
                    other => Err(de::Error::unknown_variant(
                        other,
                        &["bool", "int", "text", "opt_int", "action"],
                    )),
                }
            }
        }

        deserializer.deserialize_map(SettingValueVisitor)
    }
}

impl<'de> de::Deserialize<'de> for UiPrefsRecord {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct UiPrefsVisitor;

        impl<'de> Visitor<'de> for UiPrefsVisitor {
            type Value = UiPrefsRecord;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a UiPrefsRecord JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = UiPrefsRecord::default();
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "chatDensity" => out.chat_density = map.next_value()?,
                        "messageNavVisibility" => out.message_nav_visibility = map.next_value()?,
                        "showUserAvatar" => out.show_user_avatar = map.next_value()?,
                        "renderUserMarkdown" => out.render_user_markdown = map.next_value()?,
                        "renderMathFormulas" => out.render_math_formulas = map.next_value()?,
                        "autoCollapseCodeBlocks" => {
                            out.auto_collapse_code_blocks = map.next_value()?;
                        }
                        "autoCollapseThinking" => out.auto_collapse_thinking = map.next_value()?,
                        "collapseLongMessages" => out.collapse_long_messages = map.next_value()?,
                        "confirmBeforeDeletingChat" => {
                            out.confirm_before_deleting_chat = map.next_value()?;
                        }
                        "confirmBeforeRegenerating" => {
                            out.confirm_before_regenerating = map.next_value()?;
                        }
                        "codeSyntaxThemeLight" => out.code_syntax_theme_light = map.next_value()?,
                        "codeSyntaxThemeDark" => out.code_syntax_theme_dark = map.next_value()?,
                        "desktopNotifyOnComplete" => {
                            out.desktop_notify_on_complete = map.next_value()?;
                        }
                        "desktopNotifyOnApproval" => {
                            out.desktop_notify_on_approval = map.next_value()?;
                        }
                        "desktopNotifyOnFailure" => {
                            out.desktop_notify_on_failure = map.next_value()?;
                        }
                        "desktopNotifySound" => out.desktop_notify_sound = map.next_value()?,
                        "runOnStartup" => out.run_on_startup = map.next_value()?,
                        "systemTrayEnabled" => out.system_tray_enabled = map.next_value()?,
                        "computerUseEnabled" => out.computer_use_enabled = map.next_value()?,
                        "newChatOnLaunch" => out.new_chat_on_launch = map.next_value()?,
                        "newChatOnAssistantSwitch" => {
                            out.new_chat_on_assistant_switch = map.next_value()?;
                        }
                        "newChatAfterDelete" => out.new_chat_after_delete = map.next_value()?,
                        "followWhileStreaming" => out.follow_while_streaming = map.next_value()?,
                        "sidebarTab" => {
                            let tab: Option<String> = map.next_value()?;
                            out.sidebar_tab = tab.filter(|s| !s.is_empty());
                        }
                        "customTheme" => {
                            let ct: Option<CustomThemeOverrides> = map.next_value()?;
                            out.custom_theme = ct.filter(|c| !c.is_default());
                        }
                        _ => {
                            out.extra.insert(key, map.next_value()?);
                        }
                    }
                }
                Ok(out)
            }
        }

        deserializer.deserialize_map(UiPrefsVisitor)
    }
}
