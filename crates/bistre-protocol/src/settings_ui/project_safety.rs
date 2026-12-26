//! Safety, trust, budget, agent sleep, and data/update section builders for [`SettingsProjection`].

use super::project::{RowMeta, choice, make_row, toggle, toggle_ext};
use super::schema::{
    ChoicePresentation, ControlSpec, SettingId, SettingPlatform, SettingRow, SettingSection,
    SettingTabId, UiPrefsRecord,
};
use crate::{AppSettings, MoneyMicros, TrustPreset};

pub(super) fn trust_budget_section(s: &AppSettings) -> SettingSection {
    let t = SettingTabId::Trust;
    let sec = "trust.budget";
    SettingSection {
        id: sec.to_owned(),
        tab: t,
        title_key: "settings.trust.ceiling_heading".to_owned(),
        rows: vec![
            toggle(
                SettingId::WalletUnlimited,
                "trust.unlimited",
                t,
                sec,
                "settings.budget.unlimited_toggle",
                s.wallet_daily_ceiling_micros.is_none(),
            ),
            make_row(
                RowMeta {
                    id: SettingId::WalletDailyCeilingMicros,
                    anchor: "trust.daily_limit",
                    tab: t,
                    sec,
                    label: "settings.budget.custom_amount",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/budget"),
                },
                ControlSpec::Text {
                    value: s
                        .wallet_daily_ceiling_micros
                        .map_or_else(|| "10.00".to_owned(), format_micros_decimal),
                    placeholder_key: Some("placeholder.amount_usd".to_owned()),
                    secret: false,
                    technical_ltr: true,
                },
            ),
        ],
    }
}

pub(super) fn trust_prices_section(s: &AppSettings) -> SettingSection {
    let t = SettingTabId::Trust;
    let sec = "trust.prices";
    SettingSection {
        id: sec.to_owned(),
        tab: t,
        title_key: "settings.prices.heading".to_owned(),
        rows: vec![toggle_ext(
            RowMeta {
                id: SettingId::PricingAutoRefresh,
                anchor: "trust.prices_auto_refresh",
                tab: t,
                sec,
                label: "settings.prices.auto_refresh",
                desc: Some("settings.prices.auto_refresh_hint"),
                platform: SettingPlatform::All,
                verb: None,
            },
            s.pricing_auto_refresh,
        )],
    }
}

pub(super) fn trust_privacy_section(s: &AppSettings) -> SettingSection {
    let t = SettingTabId::Trust;
    let sec = "trust.privacy";
    SettingSection {
        id: sec.to_owned(),
        tab: t,
        title_key: "settings.trust.privacy_heading".to_owned(),
        rows: vec![
            toggle_ext(
                RowMeta {
                    id: SettingId::ProviderStatelessDefault,
                    anchor: "trust.stateless",
                    tab: t,
                    sec,
                    label: "settings.trust.stateless",
                    desc: Some("settings.trust.stateless_hint"),
                    platform: SettingPlatform::All,
                    verb: Some("/private"),
                },
                s.provider_stateless_default,
            ),
            toggle_ext(
                RowMeta {
                    id: SettingId::MaskWindowTitle,
                    anchor: "trust.mask_titles",
                    tab: t,
                    sec,
                    label: "settings.trust.mask_titles",
                    desc: Some("settings.trust.mask_titles_hint"),
                    platform: SettingPlatform::All,
                    verb: None,
                },
                s.mask_window_title_and_notifications,
            ),
        ],
    }
}

pub(super) fn trust_preset_section(s: &AppSettings) -> SettingSection {
    let t = SettingTabId::Trust;
    let sec = "trust.preset";
    let desc = match s.trust_preset {
        TrustPreset::Off => "settings.trust.desc_off",
        TrustPreset::Strict => "settings.trust.desc_strict",
        TrustPreset::GuidedCraft => "settings.trust.desc_guided",
        TrustPreset::UnchainedSandbox => "settings.trust.desc_sandbox",
    };
    SettingSection {
        id: sec.to_owned(),
        tab: t,
        title_key: "settings.trust.preset_heading".to_owned(),
        rows: vec![make_row(
            RowMeta {
                id: SettingId::TrustPreset,
                anchor: "trust.preset",
                tab: t,
                sec,
                label: "settings.trust.preset_row_label",
                desc: Some(desc),
                platform: SettingPlatform::All,
                verb: Some("/trust"),
            },
            ControlSpec::SegmentedChoice {
                value: s.trust_preset.as_str().to_owned(),
                choices: vec![
                    choice("off", "settings.trust.off_label", None),
                    choice("strict", "settings.trust.parchment", None),
                    choice("guided_craft", "settings.trust.guided", None),
                    choice("unchained_sandbox", "settings.trust.unchained", None),
                ],
                presentation: ChoicePresentation::Dropdown,
            },
        )],
    }
}

pub(super) fn agent_workspace_section(s: &AppSettings) -> SettingSection {
    let g = SettingTabId::Agent;
    let sec = "agent.workspace";
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.subtab.agent.workspace_tools".to_owned(),
        rows: vec![toggle_ext(
            RowMeta {
                id: SettingId::PersistentMode,
                anchor: "agent.persistent_mode",
                tab: g,
                sec,
                label: "settings.agent.persistent_mode",
                desc: Some("settings.agent.persistent_mode_hint"),
                platform: SettingPlatform::All,
                verb: Some("/persistent"),
            },
            s.persistent_mode,
        )],
    }
}

pub(super) fn agent_sleep_section(s: &AppSettings) -> SettingSection {
    let g = SettingTabId::Agent;
    let sec = "agent.sleep";
    let mut rows = vec![
        toggle_ext(
            RowMeta {
                id: SettingId::KeepAwakeWhileRunning,
                anchor: "agent.keep_awake",
                tab: g,
                sec,
                label: "settings.sleep.keep_awake",
                desc: Some("settings.sleep.section_subtitle"),
                platform: SettingPlatform::All,
                verb: None,
            },
            s.keep_awake_while_running,
        ),
        toggle_ext(
            RowMeta {
                id: SettingId::WindowsKeepAwakeOnBattery,
                anchor: "agent.windows_battery",
                tab: g,
                sec,
                label: "settings.sleep.windows_battery",
                desc: Some("settings.sleep.windows_battery_desc"),
                platform: SettingPlatform::Windows,
                verb: None,
            },
            s.windows_keep_awake_on_battery,
        ),
        toggle_ext(
            RowMeta {
                id: SettingId::DaemonKeepAliveWhenActive,
                anchor: "agent.daemon_keep_alive",
                tab: g,
                sec,
                label: "settings.sleep.daemon_active",
                desc: Some("settings.sleep.daemon_active_desc"),
                platform: SettingPlatform::Desktop,
                verb: None,
            },
            s.daemon_keep_alive_when_active,
        ),
    ];
    rows.extend(agent_sleep_policy_rows(s, g, sec));
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.sleep.section_title".to_owned(),
        rows,
    }
}

fn agent_sleep_policy_rows(s: &AppSettings, tab: SettingTabId, sec: &str) -> Vec<SettingRow> {
    vec![
        make_row(
            RowMeta {
                id: SettingId::UnattendedPolicy,
                anchor: "agent.unattended_policy",
                tab,
                sec,
                label: "settings.sleep.unattended_policy",
                desc: None,
                platform: SettingPlatform::All,
                verb: None,
            },
            ControlSpec::SegmentedChoice {
                value: s.unattended_policy.as_str().to_owned(),
                choices: vec![
                    choice("pause_and_notify", "settings.sleep.policy_pause", None),
                    choice(
                        "deny_tier2_and_continue",
                        "settings.sleep.policy_deny",
                        None,
                    ),
                    choice(
                        "sandbox_worktree_auto",
                        "settings.sleep.policy_sandbox",
                        None,
                    ),
                ],
                presentation: ChoicePresentation::Dropdown,
            },
        ),
        toggle_ext(
            RowMeta {
                id: SettingId::AndroidKeepReady,
                anchor: "agent.android_keep_ready",
                tab,
                sec,
                label: "settings.sleep.android_keep_ready",
                desc: Some("settings.sleep.android_keep_ready_desc"),
                platform: SettingPlatform::Android,
                verb: None,
            },
            s.android_keep_ready,
        ),
    ]
}

pub(super) fn agent_device_section(s: &AppSettings, u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::Agent;
    let sec = "agent.device";
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.subtab.agent.device".to_owned(),
        rows: vec![
            toggle_ext(
                RowMeta {
                    id: SettingId::ComputerUseEnabled,
                    anchor: "agent.computer_use",
                    tab: g,
                    sec,
                    label: "settings.agent.computer_use",
                    desc: Some("settings.agent.computer_use_hint"),
                    platform: SettingPlatform::DesktopNonWayland,
                    verb: None,
                },
                u.computer_use_enabled,
            ),
            toggle_ext(
                RowMeta {
                    id: SettingId::TermuxBridgeEnabled,
                    anchor: "agent.termux",
                    tab: g,
                    sec,
                    label: "settings.agent.termux_title",
                    desc: None,
                    platform: SettingPlatform::Android,
                    verb: None,
                },
                s.termux_bridge_enabled,
            ),
        ],
    }
}

pub(super) fn data_updates_section(s: &AppSettings) -> SettingSection {
    let d = SettingTabId::Data;
    let sec = "data.updates";
    SettingSection {
        id: sec.to_owned(),
        tab: d,
        title_key: "settings.ota.section_title".to_owned(),
        rows: vec![
            toggle(
                SettingId::OtaAutoCheck,
                "updates.auto_check",
                d,
                sec,
                "settings.ota.auto_check",
                s.ota_auto_check,
            ),
            make_row(
                RowMeta {
                    id: SettingId::OtaChannel,
                    anchor: "updates.channel",
                    tab: d,
                    sec,
                    label: "settings.ota.channel",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::SegmentedChoice {
                    value: s.ota_channel.clone(),
                    choices: vec![
                        choice("stable", "settings.ota.channel_stable", None),
                        choice("beta", "settings.ota.channel_beta", None),
                    ],
                    presentation: ChoicePresentation::Dropdown,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::OtaFeedUrl,
                    anchor: "updates.feed_url",
                    tab: d,
                    sec,
                    label: "settings.ota.feed_url",
                    desc: Some("settings.ota.repo_hint"),
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::Text {
                    value: s.ota_feed_url.clone(),
                    placeholder_key: None,
                    secret: false,
                    technical_ltr: true,
                },
            ),
        ],
    }
}

pub(super) fn data_storage_section() -> SettingSection {
    let d = SettingTabId::Data;
    let sec = "data.storage";
    SettingSection {
        id: sec.to_owned(),
        tab: d,
        title_key: "settings.storage.section_title".to_owned(),
        rows: vec![make_row(
            RowMeta {
                id: SettingId::ResetUserSettings,
                anchor: "updates.reset_settings",
                tab: d,
                sec,
                label: "settings.storage.reset_settings",
                desc: Some("settings.storage.reset_settings_hint"),
                platform: SettingPlatform::All,
                verb: None,
            },
            ControlSpec::Action {
                action_id: "reset_user_settings".to_owned(),
                label_key: "settings.storage.reset_settings_action".to_owned(),
                destructive: true,
            },
        )],
    }
}

fn format_micros_decimal(micros: MoneyMicros) -> String {
    let raw = micros.as_micros().max(0);
    let whole = raw / 1_000_000;
    let cents = (raw % 1_000_000) / 10_000;
    format!("{whole}.{cents:02}")
}
