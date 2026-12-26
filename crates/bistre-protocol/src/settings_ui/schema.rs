//! Storage-independent settings schema, legacy UI-prefs migration, and flat projection DTOs.
//!
//! Rust owns the single canonical descriptor for every user-facing setting, its current value,
//! control specification, platform visibility, and slash-verb binding. Flutter renders one
//! generic clickable sheet directly from [`SettingsProjection`].

use std::collections::BTreeMap;

use bistre_settings_meta::SettingsMeta;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::AppSettings;

/// Current schema version for [`SettingsProjection`].
pub const SETTINGS_PROJECTION_SCHEMA_VERSION: u32 = 1;

/// Canonical `kv_meta` key storing persisted UI display preferences.
pub const KV_UI_PREFS_KEY: &str = "settings.ui_prefs";

/// Canonical accent preset choices `(id, label_key)` shared by projection and mutation validation.
pub const ACCENT_PRESET_CHOICES: &[(&str, &str)] = &[
    ("brass", "settings.appearance.accent_brass"),
    ("wax", "settings.appearance.accent_wax"),
    ("pine", "settings.appearance.accent_pine"),
    ("cobalt", "settings.appearance.accent_cobalt"),
    ("plum", "settings.appearance.accent_plum"),
    ("custom", "settings.appearance.custom_accent_hex"),
];

/// Stable identifier for every schema-projected user setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SettingId {
    UserDisplayName,
    Locale,
    SendOnEnter,
    AutoCollapseThinking,
    ConfirmBeforeRegenerating,
    CollapseLongMessages,
    FollowWhileStreaming,
    NewChatOnLaunch,
    NewChatOnAssistantSwitch,
    NewChatAfterDelete,
    ConfirmBeforeDeletingChat,
    MessageNavVisibility,
    RenderUserMarkdown,
    RenderMathFormulas,
    AutoCollapseCodeBlocks,
    DesktopNotifyOnComplete,
    DesktopNotifyOnApproval,
    DesktopNotifyOnFailure,
    DesktopNotifySound,
    RunOnStartup,
    SystemTrayEnabled,
    Theme,
    AccentPreset,
    CustomAccentHex,
    FontSizePx,
    LineHeightBps,
    ReadingWidthPx,
    ChatDensity,
    CodeWrapMode,
    ShowTokenMetrics,
    ReduceMotionOverride,
    AutoCompactAtPercent,
    ReasoningEffort,
    WalletUnlimited,
    WalletDailyCeilingMicros,
    PricingAutoRefresh,
    ProviderStatelessDefault,
    MaskWindowTitle,
    TrustPreset,
    PersistentMode,
    KeepAwakeWhileRunning,
    WindowsKeepAwakeOnBattery,
    DaemonKeepAliveWhenActive,
    UnattendedPolicy,
    ComputerUseEnabled,
    AndroidKeepReady,
    TermuxBridgeEnabled,
    OtaAutoCheck,
    OtaChannel,
    OtaFeedUrl,
    ResetUserSettings,
    #[serde(other)]
    Unknown,
}

impl SettingId {
    /// Complete ordered list of every schema-owned setting identifier.
    pub const ALL: &'static [Self] = &[
        Self::UserDisplayName,
        Self::Locale,
        Self::SendOnEnter,
        Self::AutoCollapseThinking,
        Self::ConfirmBeforeRegenerating,
        Self::CollapseLongMessages,
        Self::FollowWhileStreaming,
        Self::NewChatOnLaunch,
        Self::NewChatOnAssistantSwitch,
        Self::NewChatAfterDelete,
        Self::ConfirmBeforeDeletingChat,
        Self::MessageNavVisibility,
        Self::RenderUserMarkdown,
        Self::RenderMathFormulas,
        Self::AutoCollapseCodeBlocks,
        Self::DesktopNotifyOnComplete,
        Self::DesktopNotifyOnApproval,
        Self::DesktopNotifyOnFailure,
        Self::DesktopNotifySound,
        Self::RunOnStartup,
        Self::SystemTrayEnabled,
        Self::Theme,
        Self::AccentPreset,
        Self::CustomAccentHex,
        Self::FontSizePx,
        Self::LineHeightBps,
        Self::ReadingWidthPx,
        Self::ChatDensity,
        Self::CodeWrapMode,
        Self::ShowTokenMetrics,
        Self::ReduceMotionOverride,
        Self::AutoCompactAtPercent,
        Self::ReasoningEffort,
        Self::WalletUnlimited,
        Self::WalletDailyCeilingMicros,
        Self::PricingAutoRefresh,
        Self::ProviderStatelessDefault,
        Self::MaskWindowTitle,
        Self::TrustPreset,
        Self::PersistentMode,
        Self::KeepAwakeWhileRunning,
        Self::WindowsKeepAwakeOnBattery,
        Self::DaemonKeepAliveWhenActive,
        Self::UnattendedPolicy,
        Self::ComputerUseEnabled,
        Self::AndroidKeepReady,
        Self::TermuxBridgeEnabled,
        Self::OtaAutoCheck,
        Self::OtaChannel,
        Self::OtaFeedUrl,
        Self::ResetUserSettings,
    ];
}

/// Top-level Settings category tab identifier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SettingTabId {
    General,
    Appearance,
    DefaultModels,
    Trust,
    Agent,
    Data,
    #[serde(other)]
    Unknown,
}

/// Platform visibility filter for a projected setting row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SettingPlatform {
    Desktop,
    DesktopNonWayland,
    Windows,
    Android,
    DesktopOrAndroid,
    #[default]
    #[serde(other)]
    All,
}

/// Visual layout hint for [`ControlSpec::SegmentedChoice`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChoicePresentation {
    Segmented,
    OptionList,
    #[default]
    #[serde(other)]
    Dropdown,
}

/// One selectable option inside a [`ControlSpec::SegmentedChoice`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ControlChoice {
    pub value: String,
    pub label_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub literal_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
}

/// Typed UI control specification projected from Rust for generic rendering in Flutter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ControlSpec {
    Toggle {
        value: bool,
    },
    SegmentedChoice {
        value: String,
        choices: Vec<ControlChoice>,
        presentation: ChoicePresentation,
    },
    Slider {
        value: i64,
        min: i64,
        max: i64,
        step: i64,
        default_value: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        unit_key: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        scale_divisor: Option<i64>,
    },
    Text {
        value: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        placeholder_key: Option<String>,
        #[serde(default)]
        secret: bool,
        #[serde(default)]
        technical_ltr: bool,
    },
    Action {
        action_id: String,
        label_key: String,
        #[serde(default)]
        destructive: bool,
    },
}

/// Flat setting row projected from Rust into the generic Flutter Settings sheet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SettingRow {
    pub id: SettingId,
    pub anchor_key: String,
    pub tab: SettingTabId,
    pub section_id: String,
    pub label_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description_key: Option<String>,
    #[serde(default)]
    pub platform: SettingPlatform,
    pub control: ControlSpec,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slash_verb: Option<String>,
}

/// Grouped settings section inside [`SettingsProjection`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SettingSection {
    pub id: String,
    pub tab: SettingTabId,
    pub title_key: String,
    pub rows: Vec<SettingRow>,
}

/// Full schema-driven projection of all user settings for the generic Flutter Settings sheet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SettingsProjection {
    pub schema_version: u32,
    pub sections: Vec<SettingSection>,
}

/// Typed mutation payload shared identically by UI clicks and `/` settings verbs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "value", rename_all = "snake_case")]
pub enum SettingValue {
    Bool(bool),
    Int(i64),
    Text(String),
    OptInt(Option<i64>),
    Action,
}

/// Single setting mutation request sent from Flutter or produced by `/` verb parsing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SettingMutation {
    pub id: SettingId,
    pub value: SettingValue,
}

/// Result of applying a [`SettingMutation`], returning refreshed state and projection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SettingMutationResult {
    pub settings: AppSettings,
    pub ui_prefs_json: String,
    pub projection: SettingsProjection,
}

/// Canonical Rust representation of `kv_meta['settings.ui_prefs']` with legacy migration.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat persisted UI preference record mirroring settings.ui_prefs JSON."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, SettingsMeta)]
#[serde(rename_all = "camelCase")]
pub struct UiPrefsRecord {
    #[serde(default = "default_chat_density")]
    #[setting(ui_key = "setting_row_chat_density")]
    pub chat_density: String,
    #[serde(default = "default_message_nav")]
    #[setting(ui_key = "setting_row_message_nav_visibility")]
    pub message_nav_visibility: String,
    #[serde(default = "default_true")]
    #[setting(internal = "Display flag governed by user_avatar_path presence")]
    pub show_user_avatar: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_render_user_markdown")]
    pub render_user_markdown: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_render_math_formulas")]
    pub render_math_formulas: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_auto_collapse_code_blocks")]
    pub auto_collapse_code_blocks: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_auto_collapse_thinking")]
    pub auto_collapse_thinking: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_collapse_long_messages")]
    pub collapse_long_messages: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_confirm_before_deleting_chat")]
    pub confirm_before_deleting_chat: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_confirm_before_regenerating")]
    pub confirm_before_regenerating: bool,
    #[serde(default)]
    #[setting(ui_key = "prefs_syntax_theme_dropdown")]
    pub code_syntax_theme_light: String,
    #[serde(default)]
    #[setting(ui_key = "prefs_syntax_theme_dropdown")]
    pub code_syntax_theme_dark: String,
    #[serde(default = "default_true")]
    #[setting(internal = "One-time legacy syntax theme migration marker")]
    pub syntax_theme_auto_migrated: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_desktop_notify_on_complete")]
    pub desktop_notify_on_complete: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_desktop_notify_on_approval")]
    pub desktop_notify_on_approval: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_desktop_notify_on_failure")]
    pub desktop_notify_on_failure: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_desktop_notify_sound")]
    pub desktop_notify_sound: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_run_on_startup")]
    pub run_on_startup: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_system_tray_enabled")]
    pub system_tray_enabled: bool,
    #[serde(default)]
    #[setting(ui_key = "agent_phone_use_row")]
    pub computer_use_enabled: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_new_chat_on_launch")]
    pub new_chat_on_launch: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_new_chat_on_assistant_switch")]
    pub new_chat_on_assistant_switch: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_new_chat_after_delete")]
    pub new_chat_after_delete: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_follow_while_streaming")]
    pub follow_while_streaming: bool,
    /// Preserves auxiliary UI keys (`customTheme`, `quickEntryShortcut`, etc.) losslessly.
    #[serde(flatten)]
    #[setting(internal = "Lossless serde flatten bag preserving auxiliary UI preference keys")]
    pub extra: BTreeMap<String, Value>,
}

fn default_chat_density() -> String {
    "balanced".to_owned()
}
fn default_message_nav() -> String {
    "while_scrolling".to_owned()
}
const fn default_true() -> bool {
    true
}

impl Default for UiPrefsRecord {
    fn default() -> Self {
        Self {
            chat_density: default_chat_density(),
            message_nav_visibility: default_message_nav(),
            show_user_avatar: true,
            render_user_markdown: true,
            render_math_formulas: true,
            auto_collapse_code_blocks: false,
            auto_collapse_thinking: true,
            collapse_long_messages: false,
            confirm_before_deleting_chat: false,
            confirm_before_regenerating: false,
            code_syntax_theme_light: String::new(),
            code_syntax_theme_dark: String::new(),
            syntax_theme_auto_migrated: true,
            desktop_notify_on_complete: true,
            desktop_notify_on_approval: true,
            desktop_notify_on_failure: true,
            desktop_notify_sound: true,
            run_on_startup: false,
            system_tray_enabled: false,
            computer_use_enabled: false,
            new_chat_on_launch: false,
            new_chat_on_assistant_switch: false,
            new_chat_after_delete: false,
            follow_while_streaming: true,
            extra: BTreeMap::new(),
        }
    }
}

impl UiPrefsRecord {
    /// Parses persisted `settings.ui_prefs` JSON, migrating legacy density and syntax keys.
    #[must_use]
    pub fn from_legacy_json(raw: Option<&str>) -> Self {
        let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::default();
        };
        let Ok(Value::Object(mut obj)) = serde_json::from_str::<Value>(text) else {
            return Self::default();
        };
        migrate_legacy_ui_prefs_map(&mut obj);
        let Ok(record) = serde_json::from_value(Value::Object(obj)) else {
            return Self::default();
        };
        record
    }

    /// Serializes normalized UI preferences back to compact JSON.
    #[must_use]
    pub fn to_json_string(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{}".to_owned())
    }
}

fn migrate_legacy_ui_prefs_map(obj: &mut serde_json::Map<String, Value>) {
    let valid_density = obj
        .get("chatDensity")
        .and_then(Value::as_str)
        .is_some_and(|v| matches!(v, "compact" | "balanced" | "detailed"));
    if !valid_density {
        let density = if obj.get("showUserTimestamp").and_then(Value::as_bool) == Some(true) {
            "detailed"
        } else if [
            "showModelIcon",
            "showProviderAfterModel",
            "showThinkingCards",
            "showToolCards",
            "showChatListDates",
            "showUserName",
        ]
        .iter()
        .any(|k| obj.get(*k).and_then(Value::as_bool) == Some(false))
        {
            "compact"
        } else {
            "balanced"
        };
        obj.insert("chatDensity".to_owned(), Value::String(density.to_owned()));
    }
    let already_migrated = obj
        .get("syntaxThemeAutoMigrated")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let legacy_pair = obj.get("codeSyntaxThemeLight").and_then(Value::as_str) == Some("sepia_warm")
        && obj.get("codeSyntaxThemeDark").and_then(Value::as_str) == Some("espresso_amber");
    if !already_migrated && legacy_pair {
        obj.insert(
            "codeSyntaxThemeLight".to_owned(),
            Value::String(String::new()),
        );
        obj.insert(
            "codeSyntaxThemeDark".to_owned(),
            Value::String(String::new()),
        );
    }
    obj.insert("syntaxThemeAutoMigrated".to_owned(), Value::Bool(true));
}

/// Normalizes persisted theme IDs, migrating retired legacy presets deterministically.
#[must_use]
pub fn normalize_theme_id(raw: &str) -> &'static str {
    match raw.trim() {
        "system" => "system",
        "deep_sepia" => "deep_sepia",
        "night" | "night_blue" | "dark_slate" => "night",
        "pure_black" => "pure_black",
        // Includes "day" and retired light presets ("blue_cream", "warm_ivory", "clean_paper").
        _ => "day",
    }
}
