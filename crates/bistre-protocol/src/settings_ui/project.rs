//! Declarative projection builder mapping persisted settings into flat [`SettingsProjection`] rows.

use super::project_extra::{
    appearance_layout_section, appearance_theme_section, appearance_typography_section,
    default_models_section,
};
use super::project_general::{
    general_behavior_section, general_desktop_section, general_notifications_section,
    general_rendering_section,
};
use super::project_safety::{
    agent_device_section, agent_sleep_section, agent_workspace_section, data_storage_section,
    data_updates_section, trust_budget_section, trust_preset_section, trust_prices_section,
    trust_privacy_section,
};
use super::schema::{
    ChoicePresentation, ControlChoice, ControlSpec, SETTINGS_PROJECTION_SCHEMA_VERSION, SettingId,
    SettingPlatform, SettingRow, SettingSection, SettingTabId, SettingsProjection, UiPrefsRecord,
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
        general_notifications_section(u),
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
