//! App settings and their stored defaults.

use super::MoneyMicros;
use bistre_settings_meta::SettingsMeta;
use serde::{Deserialize, Serialize};

/// Trust preset governing automatic tool execution tiers (Spec 06).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrustPreset {
    #[default]
    Off,
    GuidedCraft,
    UnchainedSandbox,
    #[serde(other)]
    Strict,
}

impl TrustPreset {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Strict => "strict",
            Self::GuidedCraft => "guided_craft",
            Self::UnchainedSandbox => "unchained_sandbox",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "off" => Self::Off,
            "unchained_sandbox" | "sandbox" => Self::UnchainedSandbox,
            "guided_craft" | "guided" => Self::GuidedCraft,
            // "strict", "parchment", "parchment_safe", and any unknown text: unknown text
            // never loosens trust.
            _ => Self::Strict,
        }
    }
}

pub(crate) fn default_theme() -> String {
    "system".to_owned()
}
pub(crate) fn default_locale() -> String {
    "en".to_owned()
}
pub(crate) fn default_accent_preset() -> String {
    "brass".to_owned()
}
pub(crate) fn default_font_size_px() -> u32 {
    15
}
pub(crate) fn default_line_height_bps() -> u32 {
    16_000
}
pub(crate) fn default_reading_width_px() -> u32 {
    760
}
pub(crate) fn default_true() -> bool {
    true
}
pub(crate) fn default_ota_channel() -> String {
    "stable".to_owned()
}
/// Single-source official GitHub Releases OTA manifest URL.
pub const DEFAULT_OTA_MANIFEST_URL: &str =
    "https://github.com/baros4294/bistre/releases/latest/download/manifest.json";

/// Normalizes user-supplied update feed strings into a canonical HTTPS `manifest.json` URL.
#[must_use]
pub fn normalize_ota_feed_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return DEFAULT_OTA_MANIFEST_URL.to_owned();
    }
    if !trimmed.contains("://") {
        let valid_seg = |s: &str| {
            !s.is_empty()
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        };
        if let Some((owner, repo)) = trimmed.trim_matches('/').split_once('/')
            && valid_seg(owner)
            && valid_seg(repo)
        {
            return format!(
                "https://github.com/{owner}/{repo}/releases/latest/download/manifest.json"
            );
        }
        return trimmed.to_owned();
    }
    if let Some(rest) = trimmed.strip_prefix("https://") {
        let (authority, path_and_more) = rest.split_once('/').unwrap_or((rest, ""));
        let host = authority.split(':').next().unwrap_or("");
        if host.eq_ignore_ascii_case("github.com") {
            let path = path_and_more.split(['?', '#']).next().unwrap_or("");
            let segs: Vec<&str> = path
                .trim_matches('/')
                .split('/')
                .filter(|s| !s.is_empty())
                .collect();
            if let [owner, repo, tail @ ..] = segs.as_slice()
                && (tail.is_empty()
                    || matches!(tail, [r] if r.eq_ignore_ascii_case("releases"))
                    || matches!(tail, [r, l] if r.eq_ignore_ascii_case("releases") && l.eq_ignore_ascii_case("latest")))
            {
                return format!(
                    "https://github.com/{owner}/{repo}/releases/latest/download/manifest.json"
                );
            }
        }
    }
    trimmed.to_owned()
}

pub(crate) fn default_ota_feed_url() -> String {
    DEFAULT_OTA_MANIFEST_URL.to_owned()
}
pub(crate) fn default_reasoning_effort() -> String {
    "adaptive".to_owned()
}
pub(crate) const fn default_unattended_policy() -> UnattendedPolicy {
    UnattendedPolicy::PauseAndNotify
}
#[expect(
    clippy::unnecessary_wraps,
    reason = "Serde field default callback for Option<MoneyMicros> must return Option<MoneyMicros>."
)]
pub(crate) const fn default_wallet_ceiling() -> Option<MoneyMicros> {
    Some(MoneyMicros::from_micros(5_000_000))
}

/// Policy governing Tier-2 approvals during unattended, overnight, or scheduled agent runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UnattendedPolicy {
    /// Automatically return a structured policy denial for Tier-2 tools so the agent adapts without hanging.
    DenyTier2AndContinue,
    /// Permit Tier-2 operations strictly inside isolated git worktree / sandbox workspaces.
    SandboxWorktreeAuto,
    /// Pause the run safely in SQLite WAL and notify the user until approved.
    #[default]
    #[serde(other)]
    PauseAndNotify,
}

impl UnattendedPolicy {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::PauseAndNotify => "pause_and_notify",
            Self::DenyTier2AndContinue => "deny_tier2_and_continue",
            Self::SandboxWorktreeAuto => "sandbox_worktree_auto",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw {
            "deny_tier2_and_continue" => Self::DenyTier2AndContinue,
            "sandbox_worktree_auto" => Self::SandboxWorktreeAuto,
            _ => Self::PauseAndNotify,
        }
    }
}

/// Persisted user preferences, typography, personalization, OTA, sleep guard, and Wallet/Trust Shield config (`kv_meta`).
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat user preference record with independent boolean toggles serialized to kv_meta."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, SettingsMeta)]
pub struct AppSettings {
    #[serde(default = "default_theme")]
    #[setting(ui_key = "setting_row_theme")]
    pub theme: String,
    #[serde(default = "default_locale")]
    #[setting(ui_key = "setting_row_locale")]
    pub locale: String,
    #[serde(default = "default_trust_preset")]
    #[setting(ui_key = "setting_row_trust_preset")]
    pub trust_preset: TrustPreset,
    /// `None` explicitly represents Unlimited spending (no daily cap).
    #[serde(default = "default_wallet_ceiling")]
    #[setting(ui_key = "setting_row_wallet_daily_ceiling_micros")]
    pub wallet_daily_ceiling_micros: Option<MoneyMicros>,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_provider_stateless_default")]
    pub provider_stateless_default: bool,
    #[serde(default = "default_font_size_px")]
    #[setting(ui_key = "setting_row_font_size_px")]
    pub font_size_px: u32,
    #[serde(default = "default_line_height_bps")]
    #[setting(ui_key = "setting_row_line_height_bps")]
    pub line_height_bps: u32,
    #[serde(default = "default_reading_width_px")]
    #[setting(ui_key = "setting_row_reading_width_px")]
    pub reading_width_px: u32,
    #[serde(default)]
    #[setting(ui_key = "setting_row_prose_font_family")]
    pub prose_font_family: String,
    #[serde(default)]
    #[setting(internal = "Local font file path paired with prose_font_family picker")]
    pub prose_font_path: String,
    #[serde(default)]
    #[setting(ui_key = "setting_row_mono_font_family")]
    pub mono_font_family: String,
    #[serde(default)]
    #[setting(internal = "Local font file path paired with mono_font_family picker")]
    pub mono_font_path: String,
    #[serde(default = "default_accent_preset")]
    #[setting(ui_key = "setting_row_accent_preset")]
    pub accent_preset: String,
    #[serde(default)]
    #[setting(ui_key = "appearance_accent_picker_toggle")]
    pub custom_accent_hex: String,
    #[serde(default = "default_true")]
    #[setting(internal = "Persisted shell sidebar drawer state toggled from main chrome")]
    pub sidebar_open: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_send_on_enter")]
    pub send_on_enter: bool,
    #[serde(default)]
    #[setting(ui_key = "setting_row_reduce_motion_override")]
    pub reduce_motion_override: bool,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_show_token_metrics")]
    pub show_token_metrics: bool,
    #[serde(default)]
    #[setting(ui_key = "default_models_global_provider_dropdown")]
    pub active_provider_id: String,
    #[serde(default)]
    #[setting(ui_key = "setting_row_active_model_id")]
    pub active_model_id: String,
    #[serde(default = "default_ota_feed_url")]
    #[setting(ui_key = "setting_row_ota_feed_url")]
    pub ota_feed_url: String,
    #[serde(default = "default_ota_channel")]
    #[setting(ui_key = "setting_row_ota_channel")]
    pub ota_channel: String,
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_ota_auto_check")]
    pub ota_auto_check: bool,
    #[serde(default)]
    #[setting(internal = "OS desktop window geometry persisted automatically on resize/move")]
    pub window_bounds_json: String,
    #[serde(default)]
    #[setting(ui_key = "general_shortcuts_row")]
    pub custom_shortcuts_json: String,
    /// Prevent system idle sleep while active agent runs are executing (`PowerRequestSystemRequired`/`logind`/Android FGS).
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_keep_awake_while_running")]
    pub keep_awake_while_running: bool,
    /// Explicit opt-in toggle for Windows Modern Standby (S0ix) laptops on battery (acquires `PowerRequestDisplayRequired`).
    #[serde(default)]
    #[setting(ui_key = "setting_row_windows_keep_awake_on_battery")]
    pub windows_keep_awake_on_battery: bool,
    /// Desktop `bistre-daemon` stays alive after window close strictly while an agent run or cron job is active.
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_daemon_keep_alive_when_active")]
    pub daemon_keep_alive_when_active: bool,
    /// Policy governing Tier-2 actions during unattended/background runs.
    #[serde(default = "default_unattended_policy")]
    #[setting(ui_key = "setting_row_unattended_policy")]
    pub unattended_policy: UnattendedPolicy,
    /// Default reasoning effort (`adaptive` | `off` | `minimal` | `low` | `medium` | `high` | `xhigh` | `max`;
    /// see [`ReasoningEffort`]). `adaptive` lets the model decide.
    #[serde(default = "default_reasoning_effort")]
    #[setting(ui_key = "setting_row_reasoning_effort")]
    pub reasoning_effort: String,
    /// Optional Android Termux `RUN_COMMAND` shell bridge toggle (off by default).
    #[serde(default)]
    #[setting(ui_key = "setting_row_termux_bridge_enabled")]
    pub termux_bridge_enabled: bool,
    /// Code-fence wrapping: `auto` (soft-wrap below 640 px), `on`, or `off`.
    #[serde(default = "default_code_wrap_mode")]
    #[setting(ui_key = "setting_row_code_wrap_mode")]
    pub code_wrap_mode: String,
    /// Refresh public model prices automatically (at most once per 24 h). Off: prices update
    /// only when the user asks, and unknown prices count as `$0` toward the daily limit.
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_pricing_auto_refresh")]
    pub pricing_auto_refresh: bool,
    /// The user's name: shown on their messages, and told to the model in chats that do not
    /// bring their own persona (Write mode does). Empty: not shared.
    #[serde(default)]
    #[setting(ui_key = "setting_row_user_display_name")]
    pub user_display_name: String,
    /// How full the context window may get (percent) before a run shortens the chat; core
    /// keeps it within the range `compaction` allows.
    #[serde(default = "default_auto_compact_at_percent")]
    #[setting(ui_key = "setting_row_auto_compact_at_percent")]
    pub auto_compact_at_percent: u8,
    /// Persistent mode (default on): automatically continues interrupted or incomplete replies
    /// within bounded attempts and verifies multi-step tool/goal work before finishing.
    #[serde(default = "default_true")]
    #[setting(ui_key = "setting_row_persistent_mode")]
    pub persistent_mode: bool,
    /// Optional local user avatar file path.
    #[serde(default)]
    #[setting(ui_key = "setting_row_user_avatar_path")]
    pub user_avatar_path: String,
    /// Android background keep-ready toggle.
    #[serde(default)]
    #[setting(ui_key = "setting_row_android_keep_ready")]
    pub android_keep_ready: bool,
    /// Thinking-effort level keys hidden from the composer slider.
    #[serde(default)]
    #[setting(ui_key = "setting_row_disabled_thinking_levels")]
    pub disabled_thinking_levels: Vec<String>,
    /// Saved prompt presets JSON array.
    #[serde(default)]
    #[setting(internal = "Saved prompt presets edited from the chat composer preset library")]
    pub prompt_presets_json: String,
    /// Masks active chat titles from desktop window titles and notification bodies (off by default).
    #[serde(default)]
    #[setting(ui_key = "setting_row_mask_window_title")]
    pub mask_window_title_and_notifications: bool,
}

pub(crate) const fn default_auto_compact_at_percent() -> u8 {
    85
}

pub(crate) fn default_code_wrap_mode() -> String {
    "auto".to_owned()
}

pub(crate) const fn default_trust_preset() -> TrustPreset {
    TrustPreset::GuidedCraft
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            theme: default_theme(),
            locale: default_locale(),
            trust_preset: default_trust_preset(),
            wallet_daily_ceiling_micros: default_wallet_ceiling(),
            provider_stateless_default: true,
            font_size_px: default_font_size_px(),
            line_height_bps: default_line_height_bps(),
            reading_width_px: default_reading_width_px(),
            prose_font_family: String::new(),
            prose_font_path: String::new(),
            mono_font_family: String::new(),
            mono_font_path: String::new(),
            accent_preset: default_accent_preset(),
            custom_accent_hex: String::new(),
            sidebar_open: true,
            send_on_enter: true,
            reduce_motion_override: false,
            show_token_metrics: true,
            active_provider_id: String::new(),
            active_model_id: String::new(),
            ota_feed_url: default_ota_feed_url(),
            ota_channel: default_ota_channel(),
            ota_auto_check: true,
            window_bounds_json: String::new(),
            custom_shortcuts_json: String::new(),
            keep_awake_while_running: true,
            windows_keep_awake_on_battery: false,
            daemon_keep_alive_when_active: true,
            unattended_policy: default_unattended_policy(),
            reasoning_effort: default_reasoning_effort(),
            termux_bridge_enabled: false,
            code_wrap_mode: default_code_wrap_mode(),
            pricing_auto_refresh: true,
            user_display_name: String::new(),
            auto_compact_at_percent: default_auto_compact_at_percent(),
            persistent_mode: true,
            user_avatar_path: String::new(),
            android_keep_ready: false,
            disabled_thinking_levels: Vec::new(),
            prompt_presets_json: String::new(),
            mask_window_title_and_notifications: false,
        }
    }
}

/// Interactive provider service tier (`Auto` omits the field and leaves the provider default).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceTier {
    Standard,
    Flex,
    Priority,
    Fast,
    #[default]
    #[serde(other)]
    Auto,
}

impl ServiceTier {
    /// Stable persisted key.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Standard => "standard",
            Self::Flex => "flex",
            Self::Priority => "priority",
            Self::Fast => "fast",
        }
    }

    /// Lenient parse; unknown text defaults to `Auto`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "standard" | "default" | "standard_only" => Self::Standard,
            "flex" => Self::Flex,
            "priority" => Self::Priority,
            "fast" => Self::Fast,
            _ => Self::Auto,
        }
    }

    /// Conservative cost multiplier in permille (`1000` = 1.0x) for Wallet Shield pre-flight
    /// reservation headroom when an accelerated or discounted tier is explicitly requested.
    #[must_use]
    pub const fn cost_multiplier_permille(self) -> i64 {
        match self {
            Self::Flex => 500,
            Self::Priority | Self::Fast => 2_000,
            Self::Auto | Self::Standard => 1_000,
        }
    }
}

/// Resolved locale metadata and localized labels for self-contained HTML5 thread exports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlExportLocale {
    pub lang: String,
    pub dir: &'static str,
    pub untitled_title: std::borrow::Cow<'static, str>,
    pub roles: [std::borrow::Cow<'static, str>; 5],
}

impl HtmlExportLocale {
    /// Resolves normalized language tag, text direction (`ltr`/`rtl`), and localized labels.
    #[must_use]
    pub fn from_locale(raw: &str) -> Self {
        let base = raw
            .trim()
            .split(['-', '_'])
            .next()
            .unwrap_or_default()
            .trim();
        let lang = if (2..=8).contains(&base.len()) && base.bytes().all(|b| b.is_ascii_alphabetic())
        {
            base.to_ascii_lowercase()
        } else {
            "en".to_owned()
        };
        let dir = if matches!(
            lang.as_str(),
            "ar" | "he" | "fa" | "ur" | "ps" | "sd" | "yi"
        ) {
            "rtl"
        } else {
            "ltr"
        };
        let (untitled, roles) = match lang.as_str() {
            "vi" => (
                "Cuộc trò chuyện chưa đặt tên",
                ["Bạn", "Trợ lý", "Hệ thống", "Công cụ", "Tóm tắt"],
            ),
            "ar" => (
                "محادثة بلا عنوان",
                ["أنت", "المساعد", "النظام", "الأداة", "ملخص"],
            ),
            _ => (
                "Untitled conversation",
                ["You", "Assistant", "System", "Tool", "Summary"],
            ),
        };
        Self {
            lang,
            dir,
            untitled_title: std::borrow::Cow::Borrowed(untitled),
            roles: roles.map(std::borrow::Cow::Borrowed),
        }
    }

    /// Returns the localized speaker label for a conversation node role.
    #[must_use]
    pub fn role_label(&self, role: crate::NodeRole) -> &str {
        let [user, assistant, system, tool, _summary] = &self.roles;
        match role {
            crate::NodeRole::User => user,
            crate::NodeRole::Assistant => assistant,
            crate::NodeRole::System | crate::NodeRole::Unknown => system,
            crate::NodeRole::Tool => tool,
        }
    }

    /// Returns the CSS class slug for a conversation node role.
    #[must_use]
    pub const fn role_slug(role: crate::NodeRole) -> &'static str {
        match role {
            crate::NodeRole::User => "user",
            crate::NodeRole::Assistant => "assistant",
            crate::NodeRole::System => "system",
            crate::NodeRole::Tool => "tool",
            crate::NodeRole::Unknown => "unknown",
        }
    }
}
