//! Storage-independent settings schema and flat projection DTOs.
//!
//! Rust owns the single canonical descriptor for every user-facing setting, its current value,
//! control specification, platform visibility, and slash-verb binding. Flutter renders one
//! generic clickable sheet directly from [`SettingsProjection`].

use std::collections::BTreeMap;

use serde::Serialize;
use serde_json::Value;

use crate::AppSettings;

pub use super::custom_theme::CustomThemeOverrides;

/// Current schema version for [`SettingsProjection`].
pub const SETTINGS_PROJECTION_SCHEMA_VERSION: u32 = 1;

/// Canonical `kv_meta` key storing persisted UI display preferences.
pub const KV_UI_PREFS_KEY: &str = "settings.ui_prefs";

/// Canonical accent preset choices `(id, label_key)` shared by projection and mutation validation.
pub const ACCENT_PRESET_CHOICES: &[(&str, &str)] = &[
    ("brass", "settings.appearance.accent_brass"),
    ("wax", "settings.appearance.accent_wax"),
    ("umber", "settings.appearance.accent_umber"),
    ("ochre", "settings.appearance.accent_ochre"),
    ("pine", "settings.appearance.accent_pine"),
    ("cobalt", "settings.appearance.accent_cobalt"),
    ("slate", "settings.appearance.accent_slate"),
    ("plum", "settings.appearance.accent_plum"),
    ("custom", "settings.appearance.custom_accent_hex"),
];

/// Stable identifier for every schema-projected user setting.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, bistre_protocol_macros::MapDeserialize,
)]
#[serde(rename_all = "snake_case")]
pub enum SettingId {
    UserDisplayName,
    Locale,
    ClockFormat,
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
    // Non-projected / custom-UI / internal settings mutated atomically via apply_setting_mutation.
    ProseFontFamily,
    ProseFontPath,
    MonoFontFamily,
    MonoFontPath,
    SidebarOpen,
    ActiveProviderId,
    ActiveModelId,
    WindowBoundsJson,
    CustomShortcutsJson,
    UserAvatarPath,
    DisabledThinkingLevels,
    ShowUserAvatar,
    CodeSyntaxThemeLight,
    CodeSyntaxThemeDark,
    CustomThemeJson,
    #[serde(other)]
    Unknown,
}

impl SettingId {
    /// Complete ordered list of every schema-owned setting identifier.
    pub const ALL: &'static [Self] = &[
        Self::UserDisplayName,
        Self::ShowUserAvatar,
        Self::Locale,
        Self::ClockFormat,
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
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SettingTabId {
    General,
    Appearance,
    DefaultModels,
    Trust,
    Agent,
    Data,
    Unknown,
}

/// Platform visibility filter for a projected setting row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum SettingPlatform {
    Desktop,
    DesktopNonWayland,
    Windows,
    Android,
    DesktopOrAndroid,
    #[default]
    All,
}

/// Visual layout hint for [`ControlSpec::SegmentedChoice`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum ChoicePresentation {
    Segmented,
    OptionList,
    SearchableDropdown,
    #[default]
    Dropdown,
}

/// One selectable option inside a [`ControlSpec::SegmentedChoice`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlChoice {
    pub value: String,
    pub label_key: String,
    pub literal_label: Option<String>,
    pub icon: Option<String>,
    pub search_terms: Vec<String>,
}

/// Typed UI control specification projected from Rust for generic rendering in Flutter.
#[derive(Debug, Clone, PartialEq, Eq)]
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
        unit_key: Option<String>,
        scale_divisor: Option<i64>,
    },
    Text {
        value: String,
        placeholder_key: Option<String>,
        secret: bool,
        technical_ltr: bool,
    },
    Action {
        action_id: String,
        label_key: String,
        destructive: bool,
    },
}

/// Flat setting row projected from Rust into the generic Flutter Settings sheet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SettingRow {
    pub id: SettingId,
    pub anchor_key: String,
    pub tab: SettingTabId,
    pub section_id: String,
    pub label_key: String,
    pub description_key: Option<String>,
    pub platform: SettingPlatform,
    pub control: ControlSpec,
    pub slash_verb: Option<String>,
}

/// Grouped settings section inside [`SettingsProjection`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SettingSection {
    pub id: String,
    pub tab: SettingTabId,
    pub title_key: String,
    pub rows: Vec<SettingRow>,
}

/// Full schema-driven projection of all user settings for the generic Flutter Settings sheet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SettingsProjection {
    pub schema_version: u32,
    pub sections: Vec<SettingSection>,
}

/// Typed mutation payload shared identically by UI clicks and `/` settings verbs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", content = "value", rename_all = "snake_case")]
pub enum SettingValue {
    Bool(bool),
    Int(i64),
    Text(String),
    OptInt(Option<i64>),
    Action,
}

/// Single setting mutation request sent from Flutter or produced by `/` verb parsing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct SettingMutation {
    pub id: SettingId,
    pub value: SettingValue,
}

/// Result of applying a [`SettingMutation`], returning refreshed state and projection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SettingMutationResult {
    pub settings: AppSettings,
    pub ui_prefs_json: String,
    pub projection: SettingsProjection,
}

/// Canonical Rust representation of `kv_meta['settings.ui_prefs']`.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat persisted UI preference record mirroring settings.ui_prefs JSON."
)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UiPrefsRecord {
    pub chat_density: String,
    pub message_nav_visibility: String,
    pub show_user_avatar: bool,
    pub render_user_markdown: bool,
    pub render_math_formulas: bool,
    pub auto_collapse_code_blocks: bool,
    pub auto_collapse_thinking: bool,
    pub collapse_long_messages: bool,
    pub confirm_before_deleting_chat: bool,
    pub confirm_before_regenerating: bool,
    pub code_syntax_theme_light: String,
    pub code_syntax_theme_dark: String,
    pub desktop_notify_on_complete: bool,
    pub desktop_notify_on_approval: bool,
    pub desktop_notify_on_failure: bool,
    pub desktop_notify_sound: bool,
    pub run_on_startup: bool,
    pub system_tray_enabled: bool,
    pub computer_use_enabled: bool,
    pub new_chat_on_launch: bool,
    pub new_chat_on_assistant_switch: bool,
    pub new_chat_after_delete: bool,
    pub follow_while_streaming: bool,
    /// Selected sidebar tab (`sidebarTab`), omitted on the wire when absent or empty.
    pub sidebar_tab: Option<String>,
    /// Typed custom theme color overrides (`customTheme`), omitted on the wire when default.
    pub custom_theme: Option<CustomThemeOverrides>,
    /// Preserves unknown/auxiliary UI keys (`quickEntryShortcut`, etc.) losslessly.
    pub extra: BTreeMap<String, Value>,
}

fn default_chat_density() -> String {
    "balanced".to_owned()
}
fn default_message_nav() -> String {
    "while_scrolling".to_owned()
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
            sidebar_tab: None,
            custom_theme: None,
            extra: BTreeMap::new(),
        }
    }
}

impl UiPrefsRecord {
    /// Parses persisted `settings.ui_prefs` JSON using canonical defaults for missing fields.
    #[must_use]
    pub fn from_json(raw: Option<&str>) -> Self {
        let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Self::default();
        };
        let Ok(record) = serde_json::from_str::<Self>(text) else {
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

/// Normalizes persisted theme IDs to one of the canonical presets.
#[must_use]
pub fn normalize_theme_id(raw: &str) -> &'static str {
    match raw.trim() {
        "system" => "system",
        "deep_sepia" => "deep_sepia",
        "night" => "night",
        "pure_black" => "pure_black",
        _ => "day",
    }
}
