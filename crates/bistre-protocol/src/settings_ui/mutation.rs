//! Fail-closed setting mutation validator and `/` composer settings verb parser.
//!
//! Both clickable UI mutations and `/` composer settings verbs route through
//! [`apply_setting_mutation_in_memory`] so validation and persistence semantics never diverge.

use super::mutation_extra::{apply_extra_app_mutation, apply_extra_ui_pref_mutation};
use super::schema::{
    ACCENT_PRESET_CHOICES, SettingId, SettingMutation, SettingValue, UiPrefsRecord,
};
use crate::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, MoneyMicros, TrustPreset,
    UnattendedPolicy, normalize_ota_feed_url,
};

fn invalid(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn expect_bool(v: &SettingValue) -> BistreResult<bool> {
    match v {
        SettingValue::Bool(b) => Ok(*b),
        _ => Err(invalid("setting_expected_bool")),
    }
}

fn expect_int(v: &SettingValue) -> BistreResult<i64> {
    match v {
        SettingValue::Int(n) => Ok(*n),
        _ => Err(invalid("setting_expected_int")),
    }
}

fn expect_text(v: &SettingValue) -> BistreResult<&str> {
    match v {
        SettingValue::Text(s) => Ok(s.as_str()),
        _ => Err(invalid("setting_expected_text")),
    }
}

/// Parses a human USD string (e.g. `"5"`, `"$12.50"`, `"0.25"`) into positive `MoneyMicros`.
pub fn parse_usd_micros(raw: &str) -> BistreResult<MoneyMicros> {
    let cleaned = raw.trim().trim_start_matches('$').trim();
    if cleaned.is_empty() {
        return Err(invalid("setting_budget_empty"));
    }
    let (whole_str, frac_str) = match cleaned.split_once('.') {
        Some((w, f)) => (w, f),
        None => (cleaned, ""),
    };
    if frac_str.contains('.')
        || (whole_str.is_empty() && frac_str.is_empty())
        || !whole_str.bytes().all(|b| b.is_ascii_digit())
        || !frac_str.bytes().all(|b| b.is_ascii_digit())
        || frac_str.len() > 6
    {
        return Err(invalid("setting_budget_invalid"));
    }
    let whole: i64 = if whole_str.is_empty() {
        0
    } else {
        whole_str
            .parse()
            .map_err(|_| invalid("setting_budget_overflow"))?
    };
    let mut frac: i64 = 0;
    let mut scale: i64 = 100_000;
    for b in frac_str.bytes() {
        frac += i64::from(b - b'0') * scale;
        scale /= 10;
    }
    let total = whole
        .checked_mul(1_000_000)
        .and_then(|w| w.checked_add(frac))
        .ok_or_else(|| invalid("setting_budget_overflow"))?;
    if total <= 0 {
        return Err(invalid("setting_budget_non_positive"));
    }
    Ok(MoneyMicros::from_micros(total))
}

/// Validates and applies one [`SettingMutation`] fail-closed in memory.
pub fn apply_setting_mutation_in_memory(
    s: &mut AppSettings,
    u: &mut UiPrefsRecord,
    m: &SettingMutation,
) -> BistreResult<()> {
    if apply_ui_pref_mutation(u, m)? || apply_extra_ui_pref_mutation(u, m)? {
        return Ok(());
    }
    if apply_appearance_mutation(s, m)? || apply_extra_app_mutation(s, m)? {
        return Ok(());
    }
    apply_runtime_mutation(s, m)
}

fn apply_ui_pref_mutation(u: &mut UiPrefsRecord, m: &SettingMutation) -> BistreResult<bool> {
    match m.id {
        SettingId::AutoCollapseThinking => u.auto_collapse_thinking = expect_bool(&m.value)?,
        SettingId::ConfirmBeforeRegenerating => {
            u.confirm_before_regenerating = expect_bool(&m.value)?;
        }
        SettingId::CollapseLongMessages => u.collapse_long_messages = expect_bool(&m.value)?,
        SettingId::FollowWhileStreaming => u.follow_while_streaming = expect_bool(&m.value)?,
        SettingId::NewChatOnLaunch => u.new_chat_on_launch = expect_bool(&m.value)?,
        SettingId::NewChatOnAssistantSwitch => {
            u.new_chat_on_assistant_switch = expect_bool(&m.value)?;
        }
        SettingId::NewChatAfterDelete => u.new_chat_after_delete = expect_bool(&m.value)?,
        SettingId::ConfirmBeforeDeletingChat => {
            u.confirm_before_deleting_chat = expect_bool(&m.value)?;
        }
        SettingId::RenderUserMarkdown => u.render_user_markdown = expect_bool(&m.value)?,
        SettingId::RenderMathFormulas => u.render_math_formulas = expect_bool(&m.value)?,
        SettingId::AutoCollapseCodeBlocks => u.auto_collapse_code_blocks = expect_bool(&m.value)?,
        SettingId::DesktopNotifyOnComplete => {
            u.desktop_notify_on_complete = expect_bool(&m.value)?;
        }
        SettingId::DesktopNotifyOnApproval => {
            u.desktop_notify_on_approval = expect_bool(&m.value)?;
        }
        SettingId::DesktopNotifyOnFailure => u.desktop_notify_on_failure = expect_bool(&m.value)?,
        SettingId::DesktopNotifySound => u.desktop_notify_sound = expect_bool(&m.value)?,
        SettingId::RunOnStartup => u.run_on_startup = expect_bool(&m.value)?,
        SettingId::SystemTrayEnabled => u.system_tray_enabled = expect_bool(&m.value)?,
        SettingId::ComputerUseEnabled => u.computer_use_enabled = expect_bool(&m.value)?,
        SettingId::MessageNavVisibility => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "always" | "while_scrolling" | "hidden") {
                return Err(invalid("setting_invalid_message_nav"));
            }
            v.clone_into(&mut u.message_nav_visibility);
        }
        SettingId::ChatDensity => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "compact" | "balanced" | "detailed") {
                return Err(invalid("setting_invalid_chat_density"));
            }
            v.clone_into(&mut u.chat_density);
        }
        _ => return Ok(false),
    }
    Ok(true)
}

fn apply_appearance_mutation(s: &mut AppSettings, m: &SettingMutation) -> BistreResult<bool> {
    match m.id {
        SettingId::UserDisplayName => {
            let v = expect_text(&m.value)?.trim();
            if v.chars().count() > 80 {
                return Err(invalid("setting_display_name_too_long"));
            }
            v.clone_into(&mut s.user_display_name);
        }
        SettingId::Locale => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "en" | "vi" | "ar") {
                return Err(invalid("setting_invalid_locale"));
            }
            v.clone_into(&mut s.locale);
        }
        SettingId::ClockFormat => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "24h" | "12h" | "system") {
                return Err(invalid("setting_invalid_clock_format"));
            }
            v.clone_into(&mut s.clock_format);
        }
        SettingId::SendOnEnter => s.send_on_enter = expect_bool(&m.value)?,
        SettingId::Theme => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "system" | "day" | "deep_sepia" | "night" | "pure_black") {
                return Err(invalid("setting_invalid_theme"));
            }
            v.clone_into(&mut s.theme);
        }
        SettingId::AccentPreset => {
            let v = expect_text(&m.value)?.trim();
            if v != "preset" && !ACCENT_PRESET_CHOICES.iter().any(|(id, _)| *id == v) {
                return Err(invalid("setting_invalid_accent"));
            }
            v.clone_into(&mut s.accent_preset);
        }
        SettingId::CustomAccentHex => {
            let raw = expect_text(&m.value)?.trim();
            let stripped = raw.strip_prefix('#').unwrap_or(raw);
            if stripped.len() != 6 || !stripped.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(invalid("setting_invalid_hex_color"));
            }
            s.custom_accent_hex = format!("#{}", stripped.to_ascii_uppercase());
            "custom".clone_into(&mut s.accent_preset);
        }
        _ => return apply_typography_layout_mutation(s, m),
    }
    Ok(true)
}

fn apply_typography_layout_mutation(
    s: &mut AppSettings,
    m: &SettingMutation,
) -> BistreResult<bool> {
    match m.id {
        SettingId::FontSizePx => {
            let v = expect_int(&m.value)?;
            if !(12..=28).contains(&v) {
                return Err(invalid("setting_font_size_out_of_range"));
            }
            s.font_size_px = u32::try_from(v).map_err(|_| invalid("setting_font_size_range"))?;
        }
        SettingId::LineHeightBps => {
            let v = expect_int(&m.value)?;
            if !(13_000..=20_000).contains(&v) {
                return Err(invalid("setting_line_height_out_of_range"));
            }
            s.line_height_bps =
                u32::try_from(v).map_err(|_| invalid("setting_line_height_range"))?;
        }
        SettingId::ReadingWidthPx => {
            let v = expect_int(&m.value)?;
            if !(600..=1120).contains(&v) {
                return Err(invalid("setting_reading_width_out_of_range"));
            }
            s.reading_width_px =
                u32::try_from(v).map_err(|_| invalid("setting_reading_width_range"))?;
        }
        SettingId::CodeWrapMode => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "auto" | "on" | "off") {
                return Err(invalid("setting_invalid_code_wrap"));
            }
            v.clone_into(&mut s.code_wrap_mode);
        }
        SettingId::ShowTokenMetrics => s.show_token_metrics = expect_bool(&m.value)?,
        SettingId::ReduceMotionOverride => {
            s.reduce_motion_override = match &m.value {
                SettingValue::Bool(b) => *b,
                SettingValue::Text(t) => match t.trim() {
                    "reduced" | "on" | "true" => true,
                    "smooth" | "off" | "false" => false,
                    _ => return Err(invalid("setting_invalid_motion")),
                },
                _ => return Err(invalid("setting_invalid_motion")),
            };
        }
        _ => return Ok(false),
    }
    Ok(true)
}

fn apply_runtime_mutation(s: &mut AppSettings, m: &SettingMutation) -> BistreResult<()> {
    match m.id {
        SettingId::AutoCompactAtPercent => {
            let v = expect_int(&m.value)?;
            if !(50..=95).contains(&v) {
                return Err(invalid("setting_auto_compact_out_of_range"));
            }
            s.auto_compact_at_percent =
                u8::try_from(v).map_err(|_| invalid("setting_auto_compact_range"))?;
        }
        SettingId::ReasoningEffort => {
            let v = expect_text(&m.value)?.trim().to_ascii_lowercase();
            if !matches!(
                v.as_str(),
                "adaptive" | "off" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
            ) {
                return Err(invalid("setting_invalid_reasoning_effort"));
            }
            s.reasoning_effort = v;
        }
        SettingId::WalletUnlimited => {
            let unlimited = expect_bool(&m.value)?;
            s.wallet_daily_ceiling_micros = if unlimited {
                None
            } else {
                Some(
                    s.wallet_daily_ceiling_micros
                        .unwrap_or_else(|| MoneyMicros::from_micros(10_000_000)),
                )
            };
        }
        SettingId::WalletDailyCeilingMicros => apply_budget_value(s, &m.value)?,
        SettingId::PricingAutoRefresh => s.pricing_auto_refresh = expect_bool(&m.value)?,
        SettingId::ProviderStatelessDefault => {
            s.provider_stateless_default = expect_bool(&m.value)?;
        }
        SettingId::MaskWindowTitle => {
            s.mask_window_title_and_notifications = expect_bool(&m.value)?;
        }
        SettingId::TrustPreset => {
            s.trust_preset = match expect_text(&m.value)?.trim().to_ascii_lowercase().as_str() {
                "off" => TrustPreset::Off,
                "strict" => TrustPreset::Strict,
                "guided_craft" | "guided" | "balanced" => TrustPreset::GuidedCraft,
                "unchained_sandbox" | "sandbox" => TrustPreset::UnchainedSandbox,
                _ => return Err(invalid("setting_invalid_trust_preset")),
            };
        }
        _ => return apply_agent_ota_mutation(s, m),
    }
    Ok(())
}

fn apply_agent_ota_mutation(s: &mut AppSettings, m: &SettingMutation) -> BistreResult<()> {
    match m.id {
        SettingId::PersistentMode => s.persistent_mode = expect_bool(&m.value)?,
        SettingId::KeepAwakeWhileRunning => s.keep_awake_while_running = expect_bool(&m.value)?,
        SettingId::WindowsKeepAwakeOnBattery => {
            s.windows_keep_awake_on_battery = expect_bool(&m.value)?;
        }
        SettingId::DaemonKeepAliveWhenActive => {
            s.daemon_keep_alive_when_active = expect_bool(&m.value)?;
        }
        SettingId::UnattendedPolicy => {
            s.unattended_policy = match expect_text(&m.value)?.trim() {
                "pause_and_notify" => UnattendedPolicy::PauseAndNotify,
                "deny_tier2_and_continue" => UnattendedPolicy::DenyTier2AndContinue,
                "sandbox_worktree_auto" => UnattendedPolicy::SandboxWorktreeAuto,
                _ => return Err(invalid("setting_invalid_unattended_policy")),
            };
        }
        SettingId::AndroidKeepReady => s.android_keep_ready = expect_bool(&m.value)?,
        SettingId::TermuxBridgeEnabled => s.termux_bridge_enabled = expect_bool(&m.value)?,
        SettingId::OtaAutoCheck => s.ota_auto_check = expect_bool(&m.value)?,
        SettingId::OtaChannel => {
            let v = expect_text(&m.value)?.trim();
            if !matches!(v, "stable" | "beta") {
                return Err(invalid("setting_invalid_ota_channel"));
            }
            v.clone_into(&mut s.ota_channel);
        }
        SettingId::OtaFeedUrl => {
            let v = expect_text(&m.value)?.trim();
            if !v.is_empty() {
                let normalized = normalize_ota_feed_url(v);
                if !normalized
                    .strip_prefix("https://")
                    .is_some_and(|rest| !rest.is_empty() && !rest.starts_with('/'))
                {
                    return Err(invalid("setting_invalid_ota_feed_url"));
                }
            }
            v.clone_into(&mut s.ota_feed_url);
        }
        SettingId::ResetUserSettings => {
            if !matches!(m.value, SettingValue::Action) {
                return Err(invalid("setting_expected_action"));
            }
        }
        _ => return Err(invalid("setting_unsupported")),
    }
    Ok(())
}

fn apply_budget_value(s: &mut AppSettings, value: &SettingValue) -> BistreResult<()> {
    match value {
        SettingValue::OptInt(None) => s.wallet_daily_ceiling_micros = None,
        SettingValue::OptInt(Some(v)) | SettingValue::Int(v) => {
            if *v <= 0 {
                return Err(invalid("setting_budget_non_positive"));
            }
            s.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(*v));
        }
        SettingValue::Text(t) if t.trim().eq_ignore_ascii_case("unlimited") => {
            s.wallet_daily_ceiling_micros = None;
        }
        SettingValue::Text(t) => {
            s.wallet_daily_ceiling_micros = Some(parse_usd_micros(t)?);
        }
        _ => return Err(invalid("setting_budget_invalid")),
    }
    Ok(())
}

fn parse_bool_arg(raw: &str) -> BistreResult<bool> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "on" | "true" | "1" | "yes" => Ok(true),
        "off" | "false" | "0" | "no" => Ok(false),
        _ => Err(invalid("setting_slash_invalid_bool")),
    }
}

/// Parses a `/` composer settings verb into a canonical [`SettingMutation`].
#[must_use]
pub fn parse_slash_setting(input: &str) -> Option<BistreResult<SettingMutation>> {
    let body = input.trim().strip_prefix('/')?;
    let (verb, arg) = match body.split_once(char::is_whitespace) {
        Some((v, a)) => (v.to_ascii_lowercase(), a.trim()),
        None => (body.to_ascii_lowercase(), ""),
    };
    let text = |id: SettingId, val: &str| {
        Ok(SettingMutation {
            id,
            value: SettingValue::Text(val.to_owned()),
        })
    };
    Some(match verb.as_str() {
        "theme" => match arg.to_ascii_lowercase().as_str() {
            "light" | "day" | "warm_sepia" => text(SettingId::Theme, "day"),
            "dark" | "night" | "warm_dark" => text(SettingId::Theme, "night"),
            "system" | "deep_sepia" | "pure_black" => {
                text(SettingId::Theme, &arg.to_ascii_lowercase())
            }
            _ => Err(invalid("setting_invalid_theme")),
        },
        "font-size" | "fontsize" => arg
            .parse::<i64>()
            .map_err(|_| invalid("setting_font_size_out_of_range"))
            .map(|n| SettingMutation {
                id: SettingId::FontSizePx,
                value: SettingValue::Int(n),
            }),
        "density" => text(SettingId::ChatDensity, &arg.to_ascii_lowercase()),
        "code-wrap" => text(SettingId::CodeWrapMode, &arg.to_ascii_lowercase()),
        "locale" => text(SettingId::Locale, &arg.to_ascii_lowercase()),
        "clock-format" => text(SettingId::ClockFormat, &arg.to_ascii_lowercase()),
        "trust" => text(SettingId::TrustPreset, &arg.to_ascii_lowercase()),
        "budget" if !arg.is_empty() => text(SettingId::WalletDailyCeilingMicros, arg),
        "budget" => Err(invalid("setting_budget_empty")),
        "private" => parse_bool_arg(arg).map(|b| SettingMutation {
            id: SettingId::ProviderStatelessDefault,
            value: SettingValue::Bool(b),
        }),
        "enter-sends" => parse_bool_arg(arg).map(|b| SettingMutation {
            id: SettingId::SendOnEnter,
            value: SettingValue::Bool(b),
        }),
        "motion" => text(SettingId::ReduceMotionOverride, &arg.to_ascii_lowercase()),
        "thinking" => text(SettingId::ReasoningEffort, &arg.to_ascii_lowercase()),
        "compact-at" => arg
            .trim_end_matches('%')
            .parse::<i64>()
            .map_err(|_| invalid("setting_auto_compact_out_of_range"))
            .map(|n| SettingMutation {
                id: SettingId::AutoCompactAtPercent,
                value: SettingValue::Int(n),
            }),
        "persistent" => parse_bool_arg(arg).map(|b| SettingMutation {
            id: SettingId::PersistentMode,
            value: SettingValue::Bool(b),
        }),
        _ => return None,
    })
}
