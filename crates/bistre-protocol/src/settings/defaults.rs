//! Default values, OTA manifest URL normalization, and `Default` impl for [`AppSettings`].

use super::{AppSettings, TrustPreset, UnattendedPolicy};
use crate::MoneyMicros;

pub(crate) fn default_theme() -> String {
    "system".to_owned()
}
pub(crate) fn default_locale() -> String {
    "en".to_owned()
}
pub(crate) fn default_accent_preset() -> String {
    "brass".to_owned()
}
pub(crate) const fn default_font_size_px() -> u32 {
    14
}
pub(crate) const fn default_line_height_bps() -> u32 {
    16_000
}
pub(crate) const fn default_reading_width_px() -> u32 {
    760
}
pub(crate) const fn default_true() -> bool {
    true
}
pub(crate) fn default_ota_channel() -> String {
    "stable".to_owned()
}

/// Single-source official GitHub Releases OTA manifest URL.
pub const DEFAULT_OTA_MANIFEST_URL: &str =
    "https://github.com/baros4294/bistre/releases/latest/download/manifest.json";

fn is_valid_github_segment(seg: &str) -> bool {
    !seg.is_empty()
        && seg != "."
        && seg != ".."
        && seg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// Normalizes user-supplied update feed strings into a canonical HTTPS `manifest.json` URL.
#[must_use]
pub fn normalize_ota_feed_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return DEFAULT_OTA_MANIFEST_URL.to_owned();
    }
    if !trimmed.contains("://") {
        if let Some((owner, repo)) = trimmed.trim_matches('/').split_once('/')
            && is_valid_github_segment(owner)
            && is_valid_github_segment(repo)
        {
            return format!(
                "https://github.com/{owner}/{repo}/releases/latest/download/manifest.json"
            );
        }
        return trimmed.to_owned();
    }
    if let Some((scheme, rest)) = trimmed.split_once("://")
        && scheme.eq_ignore_ascii_case("https")
    {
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
                && is_valid_github_segment(owner)
                && is_valid_github_segment(repo)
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
pub(crate) fn default_clock_format() -> String {
    "24h".to_owned()
}
pub(crate) fn default_local_stt_model_id() -> String {
    "whisper-base".to_owned()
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
            persistent_mode: true,
            user_avatar_path: String::new(),
            android_keep_ready: false,
            disabled_thinking_levels: Vec::new(),
            mask_window_title_and_notifications: false,
            clock_format: default_clock_format(),
            local_stt_model_id: default_local_stt_model_id(),
        }
    }
}
