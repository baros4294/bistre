//! Declarative projection builder mapping persisted settings into flat [`SettingsProjection`] rows.

use super::project_extra::{
    appearance_layout_section, appearance_typography_section, default_models_section,
};
use super::project_safety::{
    agent_device_section, agent_sleep_section, agent_workspace_section, data_storage_section,
    data_updates_section, trust_budget_section, trust_preset_section, trust_prices_section,
    trust_privacy_section,
};
use super::schema::{
    ACCENT_PRESET_CHOICES, ChoicePresentation, ControlChoice, ControlSpec,
    SETTINGS_PROJECTION_SCHEMA_VERSION, SettingId, SettingPlatform, SettingRow, SettingSection,
    SettingTabId, SettingsProjection, UiPrefsRecord, normalize_theme_id,
};
use crate::AppSettings;

pub(super) fn choice(value: &str, label_key: &str, icon: Option<&str>) -> ControlChoice {
    ControlChoice {
        value: value.to_owned(),
        label_key: label_key.to_owned(),
        literal_label: None,
        icon: icon.map(str::to_owned),
        search_terms: Vec::new(),
    }
}

pub(super) fn searchable_choice(
    value: &str,
    literal: &str,
    search_terms: &[&str],
) -> ControlChoice {
    ControlChoice {
        value: value.to_owned(),
        label_key: String::new(),
        literal_label: Some(literal.to_owned()),
        icon: None,
        search_terms: search_terms.iter().map(|term| (*term).to_owned()).collect(),
    }
}

#[derive(Clone, Copy)]
pub(super) struct RowMeta<'a> {
    pub(super) id: SettingId,
    pub(super) anchor: &'a str,
    pub(super) tab: SettingTabId,
    pub(super) sec: &'a str,
    pub(super) label: &'a str,
    pub(super) desc: Option<&'a str>,
    pub(super) platform: SettingPlatform,
    pub(super) verb: Option<&'a str>,
}

pub(super) fn make_row(meta: RowMeta<'_>, control: ControlSpec) -> SettingRow {
    SettingRow {
        id: meta.id,
        anchor_key: meta.anchor.to_owned(),
        tab: meta.tab,
        section_id: meta.sec.to_owned(),
        label_key: meta.label.to_owned(),
        description_key: meta.desc.map(str::to_owned),
        platform: meta.platform,
        control,
        slash_verb: meta.verb.map(str::to_owned),
    }
}

pub(super) fn toggle(
    id: SettingId,
    anchor: &str,
    tab: SettingTabId,
    sec: &str,
    label: &str,
    value: bool,
) -> SettingRow {
    make_row(
        RowMeta {
            id,
            anchor,
            tab,
            sec,
            label,
            desc: None,
            platform: SettingPlatform::All,
            verb: None,
        },
        ControlSpec::Toggle { value },
    )
}

pub(super) fn toggle_ext(meta: RowMeta<'_>, value: bool) -> SettingRow {
    make_row(meta, ControlSpec::Toggle { value })
}

/// Builds the canonical flat [`SettingsProjection`] from persisted settings and UI prefs.
#[must_use]
pub fn project_settings(s: &AppSettings, u: &UiPrefsRecord) -> SettingsProjection {
    let mut sections = vec![
        general_profile_section(s, u),
        general_language_section(s),
        general_behavior_section(s, u),
        general_rendering_section(u),
        general_desktop_section(u),
        appearance_theme_section(s),
        appearance_typography_section(s),
        appearance_layout_section(s, u),
        default_models_section(s),
        trust_budget_section(s),
        trust_prices_section(s),
        trust_privacy_section(s),
        trust_preset_section(s),
        agent_workspace_section(s),
        agent_sleep_section(s),
        agent_device_section(s, u),
        data_updates_section(s),
        data_storage_section(),
    ];
    sections.retain(|sec| !sec.rows.is_empty());
    SettingsProjection {
        schema_version: SETTINGS_PROJECTION_SCHEMA_VERSION,
        sections,
    }
}

fn general_profile_section(s: &AppSettings, u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    SettingSection {
        id: "general.profile".to_owned(),
        tab: g,
        title_key: "settings.profile_section".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::UserDisplayName,
                    anchor: "appearance.profile_name",
                    tab: g,
                    sec: "general.profile",
                    label: "settings.profile_name",
                    desc: Some("settings.profile_name_hint"),
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::Text {
                    value: s.user_display_name.clone(),
                    placeholder_key: Some("settings.profile_name".to_owned()),
                    secret: false,
                    technical_ltr: false,
                },
            ),
            toggle(
                SettingId::ShowUserAvatar,
                "appearance.show_user_avatar",
                g,
                "general.profile",
                "settings.profile.show_avatar",
                u.show_user_avatar,
            ),
        ],
    }
}

fn general_language_section(s: &AppSettings) -> SettingSection {
    let g = SettingTabId::General;
    SettingSection {
        id: "general.language".to_owned(),
        tab: g,
        title_key: "settings.language.heading".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::Locale,
                    anchor: "appearance.language",
                    tab: g,
                    sec: "general.language",
                    label: "settings.language.heading",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/locale"),
                },
                ControlSpec::SegmentedChoice {
                    value: s.locale.clone(),
                    choices: vec![
                        searchable_choice("en", "English", &["English", "en"]),
                        searchable_choice("vi", "Tiếng Việt", &["Vietnamese", "Tiếng Việt", "vi"]),
                        searchable_choice("ar", "العربية", &["Arabic", "العربية", "ar"]),
                    ],
                    presentation: ChoicePresentation::SearchableDropdown,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::ClockFormat,
                    anchor: "appearance.clock_format",
                    tab: g,
                    sec: "general.language",
                    label: "settings.clock_format.label",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/clock-format"),
                },
                ControlSpec::SegmentedChoice {
                    value: s.clock_format.clone(),
                    choices: vec![
                        choice("24h", "settings.clock_format.24h", None),
                        choice("12h", "settings.clock_format.12h", None),
                        choice("system", "settings.clock_format.system", None),
                    ],
                    presentation: ChoicePresentation::Segmented,
                },
            ),
        ],
    }
}

fn general_behavior_section(s: &AppSettings, u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    let sec = "general.behavior";
    let mut rows = vec![toggle_ext(
        RowMeta {
            id: SettingId::SendOnEnter,
            anchor: "appearance.enter_sends",
            tab: g,
            sec,
            label: "settings.appearance.enter_sends",
            desc: (!s.send_on_enter).then_some("settings.appearance.enter_sends_off"),
            platform: SettingPlatform::All,
            verb: Some("/enter-sends"),
        },
        s.send_on_enter,
    )];
    rows.extend(general_behavior_toggles(u, g, sec));
    rows.push(make_row(
        RowMeta {
            id: SettingId::MessageNavVisibility,
            anchor: "appearance.prefs.message_nav",
            tab: g,
            sec,
            label: "settings.prefs.message_nav",
            desc: None,
            platform: SettingPlatform::All,
            verb: None,
        },
        ControlSpec::SegmentedChoice {
            value: u.message_nav_visibility.clone(),
            choices: vec![
                choice("always", "settings.prefs.nav_always", None),
                choice("while_scrolling", "settings.prefs.nav_scrolling", None),
                choice("hidden", "settings.prefs.nav_hidden", None),
            ],
            presentation: ChoicePresentation::Dropdown,
        },
    ));
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.prefs.behavior_heading".to_owned(),
        rows,
    }
}

fn general_behavior_toggles(u: &UiPrefsRecord, tab: SettingTabId, sec: &str) -> Vec<SettingRow> {
    [
        (
            SettingId::AutoCollapseThinking,
            "appearance.prefs.collapse_thinking",
            "settings.prefs.collapse_thinking",
            u.auto_collapse_thinking,
        ),
        (
            SettingId::ConfirmBeforeRegenerating,
            "appearance.prefs.confirm_regenerate",
            "settings.prefs.confirm_regenerate",
            u.confirm_before_regenerating,
        ),
        (
            SettingId::CollapseLongMessages,
            "appearance.prefs.collapse_long",
            "settings.prefs.collapse_long",
            u.collapse_long_messages,
        ),
        (
            SettingId::FollowWhileStreaming,
            "appearance.prefs.follow_replies",
            "settings.prefs.follow_replies",
            u.follow_while_streaming,
        ),
        (
            SettingId::NewChatOnLaunch,
            "appearance.prefs.new_chat_launch",
            "settings.prefs.new_chat_on_launch",
            u.new_chat_on_launch,
        ),
        (
            SettingId::NewChatOnAssistantSwitch,
            "appearance.prefs.new_chat_assistant",
            "settings.prefs.new_chat_on_assistant",
            u.new_chat_on_assistant_switch,
        ),
        (
            SettingId::NewChatAfterDelete,
            "appearance.prefs.new_chat_delete",
            "settings.prefs.new_chat_after_delete",
            u.new_chat_after_delete,
        ),
        (
            SettingId::ConfirmBeforeDeletingChat,
            "appearance.prefs.confirm_delete",
            "settings.prefs.confirm_delete",
            u.confirm_before_deleting_chat,
        ),
    ]
    .into_iter()
    .map(|(id, anchor, label, value)| toggle(id, anchor, tab, sec, label, value))
    .collect()
}

fn general_rendering_section(u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    let sec = "general.rendering";
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.prefs.rendering_heading".to_owned(),
        rows: vec![
            toggle(
                SettingId::RenderUserMarkdown,
                "appearance.prefs.render_user_md",
                g,
                sec,
                "settings.prefs.render_user_md",
                u.render_user_markdown,
            ),
            toggle(
                SettingId::RenderMathFormulas,
                "appearance.prefs.render_math",
                g,
                sec,
                "settings.prefs.render_math",
                u.render_math_formulas,
            ),
            toggle(
                SettingId::AutoCollapseCodeBlocks,
                "appearance.prefs.collapse_code",
                g,
                sec,
                "settings.prefs.collapse_code",
                u.auto_collapse_code_blocks,
            ),
        ],
    }
}

fn general_desktop_section(u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    let sec = "general.desktop";
    let doa = SettingPlatform::DesktopOrAndroid;
    let desk = SettingPlatform::Desktop;
    let item = |id, anchor, label, platform, val| {
        toggle_ext(
            RowMeta {
                id,
                anchor,
                tab: g,
                sec,
                label,
                desc: None,
                platform,
                verb: None,
            },
            val,
        )
    };
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.desktop.heading".to_owned(),
        rows: vec![
            item(
                SettingId::DesktopNotifyOnComplete,
                "appearance.desktop.notify",
                "settings.desktop.notify",
                doa,
                u.desktop_notify_on_complete,
            ),
            item(
                SettingId::DesktopNotifyOnApproval,
                "appearance.desktop.notify_approval",
                "settings.desktop.notify_approval",
                doa,
                u.desktop_notify_on_approval,
            ),
            item(
                SettingId::DesktopNotifyOnFailure,
                "appearance.desktop.notify_failure",
                "settings.desktop.notify_failure",
                doa,
                u.desktop_notify_on_failure,
            ),
            item(
                SettingId::DesktopNotifySound,
                "appearance.desktop.notify_sound",
                "settings.desktop.notify_sound",
                doa,
                u.desktop_notify_sound,
            ),
            item(
                SettingId::RunOnStartup,
                "appearance.desktop.run_startup",
                "settings.desktop.run_startup",
                desk,
                u.run_on_startup,
            ),
            item(
                SettingId::SystemTrayEnabled,
                "appearance.desktop.system_tray",
                "settings.desktop.system_tray",
                desk,
                u.system_tray_enabled,
            ),
        ],
    }
}

fn appearance_theme_section(s: &AppSettings) -> SettingSection {
    let a = SettingTabId::Appearance;
    let sec = "appearance.theme";
    SettingSection {
        id: sec.to_owned(),
        tab: a,
        title_key: "settings.appearance.theme_section".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::Theme,
                    anchor: "appearance.theme",
                    tab: a,
                    sec,
                    label: "settings.appearance.theme",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/theme"),
                },
                ControlSpec::SegmentedChoice {
                    value: normalize_theme_id(&s.theme).to_owned(),
                    choices: vec![
                        choice("system", "shell.theme.system", Some("system_theme")),
                        choice("day", "shell.theme.day", Some("sun")),
                        choice(
                            "deep_sepia",
                            "settings.appearance.preset_deep_sepia",
                            Some("moon"),
                        ),
                        choice("night", "shell.theme.night", Some("moon")),
                        choice(
                            "pure_black",
                            "settings.appearance.preset_pure_black",
                            Some("moon"),
                        ),
                    ],
                    presentation: ChoicePresentation::SearchableDropdown,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::AccentPreset,
                    anchor: "appearance.accent",
                    tab: a,
                    sec,
                    label: "settings.appearance.accent",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::SegmentedChoice {
                    value: s.accent_preset.clone(),
                    choices: ACCENT_PRESET_CHOICES
                        .iter()
                        .map(|(value, label_key)| choice(value, label_key, None))
                        .collect(),
                    presentation: ChoicePresentation::SearchableDropdown,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::CustomAccentHex,
                    anchor: "appearance.custom_accent_hex",
                    tab: a,
                    sec,
                    label: "settings.appearance.custom_accent_hex",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::Text {
                    value: s.custom_accent_hex.clone(),
                    placeholder_key: Some("placeholder.hex_color".to_owned()),
                    secret: false,
                    technical_ltr: true,
                },
            ),
        ],
    }
}
