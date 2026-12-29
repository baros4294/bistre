//! App settings and their stored defaults.

mod defaults;
mod export_locale;

use super::MoneyMicros;
use bistre_protocol_macros::SettingSchema;
use serde::{Deserialize, Serialize};

pub use defaults::{DEFAULT_OTA_MANIFEST_URL, normalize_ota_feed_url};
pub use export_locale::HtmlExportLocale;

pub(crate) use defaults::{
    default_accent_preset, default_auto_compact_at_percent, default_clock_format,
    default_code_wrap_mode, default_font_size_px, default_line_height_bps, default_locale,
    default_ota_channel, default_ota_feed_url, default_reading_width_px, default_reasoning_effort,
    default_theme, default_true, default_trust_preset, default_unattended_policy,
    default_wallet_ceiling,
};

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

    /// Returns the stricter of `self` and `other` (`Off < Strict < GuidedCraft < UnchainedSandbox`).
    #[must_use]
    pub const fn strictest(self, other: Self) -> Self {
        if self.rank() <= other.rank() {
            self
        } else {
            other
        }
    }

    const fn rank(self) -> u8 {
        match self {
            Self::Off => 0,
            Self::Strict => 1,
            Self::GuidedCraft => 2,
            Self::UnchainedSandbox => 3,
        }
    }

    /// Strict parse returning `None` for unrecognized trust presets.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "off" => Some(Self::Off),
            "strict" => Some(Self::Strict),
            "guided_craft" | "guided" => Some(Self::GuidedCraft),
            "unchained_sandbox" | "sandbox" => Some(Self::UnchainedSandbox),
            _ => None,
        }
    }

    pub fn parse(raw: &str) -> Self {
        // Unknown text never loosens trust.
        Self::try_parse(raw).unwrap_or(Self::Strict)
    }
}

impl TryFrom<&str> for TrustPreset {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_trust_preset",
            )
        })
    }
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

    /// Strict parse returning `None` for unrecognized unattended policies.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "pause_and_notify" => Some(Self::PauseAndNotify),
            "deny_tier2_and_continue" => Some(Self::DenyTier2AndContinue),
            "sandbox_worktree_auto" => Some(Self::SandboxWorktreeAuto),
            _ => None,
        }
    }

    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::PauseAndNotify)
    }
}

impl TryFrom<&str> for UnattendedPolicy {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_unattended_policy",
            )
        })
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

    /// Strict parse returning `None` for unrecognized service tiers.
    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::Auto),
            "standard" | "default" | "standard_only" => Some(Self::Standard),
            "flex" => Some(Self::Flex),
            "priority" => Some(Self::Priority),
            "fast" => Some(Self::Fast),
            _ => None,
        }
    }

    /// Lenient parse; unknown text defaults to `Auto`.
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        Self::try_parse(raw).unwrap_or(Self::Auto)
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

impl TryFrom<&str> for ServiceTier {
    type Error = crate::BistreError;

    fn try_from(raw: &str) -> crate::BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            crate::BistreError::with_detail(
                crate::DiagnosticKey::InvalidInput,
                "invalid_service_tier",
            )
        })
    }
}

/// Persisted user preferences, typography, personalization, OTA, sleep guard, and Wallet/Trust Shield config (`kv_meta`).
#[expect(
    clippy::struct_excessive_bools,
    reason = "Flat user preference record with independent boolean toggles serialized to kv_meta."
)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, SettingSchema)]
pub struct AppSettings {
    #[setting(ui_key = "appearance.theme")]
    #[serde(default = "default_theme")]
    pub theme: String,
    #[setting(ui_key = "appearance.language")]
    #[serde(default = "default_locale")]
    pub locale: String,
    #[setting(ui_key = "trust.preset")]
    #[serde(default = "default_trust_preset")]
    pub trust_preset: TrustPreset,
    /// `None` explicitly represents Unlimited spending (no daily cap).
    #[setting(ui_key = "trust.daily_limit")]
    #[serde(default = "default_wallet_ceiling")]
    pub wallet_daily_ceiling_micros: Option<MoneyMicros>,
    #[setting(ui_key = "trust.stateless")]
    #[serde(default = "default_true")]
    pub provider_stateless_default: bool,
    #[setting(ui_key = "appearance.font_size")]
    #[serde(default = "default_font_size_px")]
    pub font_size_px: u32,
    #[setting(ui_key = "appearance.line_spacing")]
    #[serde(default = "default_line_height_bps")]
    pub line_height_bps: u32,
    #[setting(ui_key = "appearance.reading_width")]
    #[serde(default = "default_reading_width_px")]
    pub reading_width_px: u32,
    #[setting(ui_key = "appearance.prose_font")]
    #[serde(default)]
    pub prose_font_family: String,
    #[setting(ui_key = "appearance.prose_font")]
    #[serde(default)]
    pub prose_font_path: String,
    #[setting(ui_key = "appearance.mono_font")]
    #[serde(default)]
    pub mono_font_family: String,
    #[setting(ui_key = "appearance.mono_font")]
    #[serde(default)]
    pub mono_font_path: String,
    #[setting(ui_key = "appearance.accent")]
    #[serde(default = "default_accent_preset")]
    pub accent_preset: String,
    #[setting(ui_key = "appearance.custom_accent_hex")]
    #[serde(default)]
    pub custom_accent_hex: String,
    #[setting(
        internal = "Live desktop shell sidebar collapse state toggled from the chat shell chrome"
    )]
    #[serde(default = "default_true")]
    pub sidebar_open: bool,
    #[setting(ui_key = "appearance.enter_sends")]
    #[serde(default = "default_true")]
    pub send_on_enter: bool,
    #[setting(ui_key = "appearance.motion")]
    #[serde(default)]
    pub reduce_motion_override: bool,
    #[setting(ui_key = "appearance.show_tokens")]
    #[serde(default = "default_true")]
    pub show_token_metrics: bool,
    #[setting(ui_key = "providers.default_provider")]
    #[serde(default)]
    pub active_provider_id: String,
    #[setting(ui_key = "providers.default_model")]
    #[serde(default)]
    pub active_model_id: String,
    #[setting(ui_key = "updates.feed_url")]
    #[serde(default = "default_ota_feed_url")]
    pub ota_feed_url: String,
    #[setting(ui_key = "updates.channel")]
    #[serde(default = "default_ota_channel")]
    pub ota_channel: String,
    #[setting(ui_key = "updates.auto_check")]
    #[serde(default = "default_true")]
    pub ota_auto_check: bool,
    #[setting(
        internal = "Desktop window geometry persisted automatically on window resize and move"
    )]
    #[serde(default)]
    pub window_bounds_json: String,
    #[setting(ui_key = "appearance.shortcuts")]
    #[serde(default)]
    pub custom_shortcuts_json: String,
    /// Prevent system idle sleep while active agent runs are executing (`PowerRequestSystemRequired`/`logind`/Android FGS).
    #[setting(ui_key = "agent.keep_awake")]
    #[serde(default = "default_true")]
    pub keep_awake_while_running: bool,
    /// Explicit opt-in toggle for Windows Modern Standby (S0ix) laptops on battery (acquires `PowerRequestDisplayRequired`).
    #[setting(ui_key = "agent.windows_battery")]
    #[serde(default)]
    pub windows_keep_awake_on_battery: bool,
    /// Desktop `bistre-daemon` stays alive after window close strictly while an agent run or cron job is active.
    #[setting(ui_key = "agent.daemon_keep_alive")]
    #[serde(default = "default_true")]
    pub daemon_keep_alive_when_active: bool,
    /// Policy governing Tier-2 actions during unattended/background runs.
    #[setting(ui_key = "agent.unattended_policy")]
    #[serde(default = "default_unattended_policy")]
    pub unattended_policy: UnattendedPolicy,
    /// Default reasoning effort (`adaptive` | `off` | `minimal` | `low` | `medium` | `high` | `xhigh` | `max`;
    /// see [`ReasoningEffort`]). `adaptive` lets the model decide.
    #[setting(ui_key = "providers.reasoning_effort")]
    #[serde(default = "default_reasoning_effort")]
    pub reasoning_effort: String,
    /// Optional Android Termux `RUN_COMMAND` shell bridge toggle (off by default).
    #[setting(ui_key = "agent.termux")]
    #[serde(default)]
    pub termux_bridge_enabled: bool,
    /// Code-fence wrapping: `auto` (soft-wrap below 640 px), `on`, or `off`.
    #[setting(ui_key = "appearance.code_wrap")]
    #[serde(default = "default_code_wrap_mode")]
    pub code_wrap_mode: String,
    /// Refresh public model prices automatically (at most once per 24 h). Off: prices update
    /// only when the user asks, and unknown prices count as `$0` toward the daily limit.
    #[setting(ui_key = "trust.prices_auto_refresh")]
    #[serde(default = "default_true")]
    pub pricing_auto_refresh: bool,
    /// The user's name: shown on their messages, and told to the model in chats that do not
    /// bring their own persona (Write mode does). Empty: not shared.
    #[setting(ui_key = "appearance.profile_name")]
    #[serde(default)]
    pub user_display_name: String,
    /// How full the context window may get (percent) before a run shortens the chat; core
    /// keeps it within the range `compaction` allows.
    #[setting(ui_key = "providers.auto_compact")]
    #[serde(default = "default_auto_compact_at_percent")]
    pub auto_compact_at_percent: u8,
    /// Persistent mode (default on): automatically continues interrupted or incomplete replies
    /// within bounded attempts and verifies multi-step tool/goal work before finishing.
    #[setting(ui_key = "agent.persistent_mode")]
    #[serde(default = "default_true")]
    pub persistent_mode: bool,
    /// Optional local user avatar file path.
    #[setting(ui_key = "appearance.profile_avatar")]
    #[serde(default)]
    pub user_avatar_path: String,
    /// Android background keep-ready toggle.
    #[setting(ui_key = "agent.android_keep_ready")]
    #[serde(default)]
    pub android_keep_ready: bool,
    /// Thinking-effort level keys hidden from the composer slider.
    #[setting(ui_key = "providers.disabled_thinking_levels")]
    #[serde(default)]
    pub disabled_thinking_levels: Vec<String>,
    /// Masks active chat titles from desktop window titles and notification bodies (off by default).
    #[setting(ui_key = "trust.mask_titles")]
    #[serde(default)]
    pub mask_window_title_and_notifications: bool,
    /// Clock time format: `24h` (default), `12h`, or `system`.
    #[setting(ui_key = "appearance.clock_format")]
    #[serde(default = "default_clock_format")]
    pub clock_format: String,
}
