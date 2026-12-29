//! Additional settings projection section builders (appearance, models, trust, agent, data).

use super::project::{RowMeta, choice, make_row, toggle};
use super::schema::{
    ACCENT_PRESET_CHOICES, ChoicePresentation, ControlSpec, SettingId, SettingPlatform, SettingRow,
    SettingSection, SettingTabId, UiPrefsRecord, normalize_theme_id,
};
use crate::AppSettings;

pub(super) fn appearance_theme_section(s: &AppSettings) -> SettingSection {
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
                        choice("sepia", "settings.appearance.preset_sepia", Some("sun")),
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

pub(super) fn appearance_typography_section(s: &AppSettings) -> SettingSection {
    let a = SettingTabId::Appearance;
    let sec = "appearance.typography";
    SettingSection {
        id: sec.to_owned(),
        tab: a,
        title_key: "settings.appearance.typography_section".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::FontSizePx,
                    anchor: "appearance.font_size",
                    tab: a,
                    sec,
                    label: "settings.appearance.font_size",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/font-size"),
                },
                ControlSpec::Slider {
                    value: i64::from(s.font_size_px.clamp(12, 28)),
                    min: 12,
                    max: 28,
                    step: 1,
                    default_value: i64::from(crate::settings::default_font_size_px()),
                    unit_key: Some("settings.appearance.px_unit".to_owned()),
                    scale_divisor: None,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::LineHeightBps,
                    anchor: "appearance.line_spacing",
                    tab: a,
                    sec,
                    label: "settings.appearance.line_spacing",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::Slider {
                    value: i64::from(s.line_height_bps.clamp(13_000, 20_000)),
                    min: 13_000,
                    max: 20_000,
                    step: 500,
                    default_value: 16_000,
                    unit_key: None,
                    scale_divisor: Some(10_000),
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::ReadingWidthPx,
                    anchor: "appearance.reading_width",
                    tab: a,
                    sec,
                    label: "settings.appearance.reading_width_label",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: None,
                },
                ControlSpec::Slider {
                    value: i64::from(s.reading_width_px.clamp(600, 1120)),
                    min: 600,
                    max: 1120,
                    step: 20,
                    default_value: 760,
                    unit_key: Some("settings.appearance.px_unit".to_owned()),
                    scale_divisor: None,
                },
            ),
        ],
    }
}

pub(super) fn appearance_layout_section(s: &AppSettings, u: &UiPrefsRecord) -> SettingSection {
    let a = SettingTabId::Appearance;
    let sec = "appearance.layout";
    SettingSection {
        id: sec.to_owned(),
        tab: a,
        title_key: "settings.appearance.layout_section".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::ChatDensity,
                    anchor: "appearance.chat_density",
                    tab: a,
                    sec,
                    label: "settings.appearance.chat_density",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/density"),
                },
                ControlSpec::SegmentedChoice {
                    value: u.chat_density.clone(),
                    choices: vec![
                        choice("compact", "settings.appearance.density_compact", None),
                        choice("balanced", "settings.appearance.density_balanced", None),
                        choice("detailed", "settings.appearance.density_detailed", None),
                    ],
                    presentation: ChoicePresentation::Dropdown,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::CodeWrapMode,
                    anchor: "appearance.code_wrap",
                    tab: a,
                    sec,
                    label: "settings.appearance.code_wrap",
                    desc: Some("settings.appearance.code_wrap_hint"),
                    platform: SettingPlatform::All,
                    verb: Some("/code-wrap"),
                },
                ControlSpec::SegmentedChoice {
                    value: s.code_wrap_mode.clone(),
                    choices: vec![
                        choice("auto", "settings.appearance.code_wrap_auto", None),
                        choice("on", "settings.appearance.code_wrap_on", None),
                        choice("off", "settings.appearance.code_wrap_off", None),
                    ],
                    presentation: ChoicePresentation::Dropdown,
                },
            ),
            toggle(
                SettingId::ShowTokenMetrics,
                "appearance.show_tokens",
                a,
                sec,
                "settings.appearance.show_tokens",
                s.show_token_metrics,
            ),
            appearance_motion_row(s, a, sec),
        ],
    }
}

fn appearance_motion_row(s: &AppSettings, tab: SettingTabId, sec: &str) -> SettingRow {
    make_row(
        RowMeta {
            id: SettingId::ReduceMotionOverride,
            anchor: "appearance.motion",
            tab,
            sec,
            label: "settings.appearance.motion",
            desc: None,
            platform: SettingPlatform::All,
            verb: Some("/motion"),
        },
        ControlSpec::SegmentedChoice {
            value: if s.reduce_motion_override {
                "reduced"
            } else {
                "smooth"
            }
            .to_owned(),
            choices: vec![
                choice("smooth", "settings.appearance.motion_smooth", None),
                choice("reduced", "settings.appearance.motion_reduced", None),
            ],
            presentation: ChoicePresentation::Dropdown,
        },
    )
}

pub(super) fn default_models_section(s: &AppSettings) -> SettingSection {
    let dm = SettingTabId::DefaultModels;
    let sec = "default_models.behavior";
    SettingSection {
        id: sec.to_owned(),
        tab: dm,
        title_key: "settings.default_models.auto_compact".to_owned(),
        rows: vec![
            make_row(
                RowMeta {
                    id: SettingId::AutoCompactAtPercent,
                    anchor: "providers.auto_compact",
                    tab: dm,
                    sec,
                    label: "settings.default_models.auto_compact",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/compact-at"),
                },
                ControlSpec::Slider {
                    value: i64::from(s.auto_compact_at_percent.clamp(50, 95)),
                    min: 50,
                    max: 95,
                    step: 5,
                    default_value: 85,
                    unit_key: Some("settings.default_models.auto_compact_unit".to_owned()),
                    scale_divisor: None,
                },
            ),
            make_row(
                RowMeta {
                    id: SettingId::ReasoningEffort,
                    anchor: "providers.reasoning_effort",
                    tab: dm,
                    sec,
                    label: "chat.reasoning_effort",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/thinking"),
                },
                ControlSpec::SegmentedChoice {
                    value: s.reasoning_effort.clone(),
                    choices: vec![
                        choice("adaptive", "chat.effort.adaptive", None),
                        choice("off", "chat.effort_off", None),
                        choice("minimal", "chat.effort_minimal", None),
                        choice("low", "chat.effort_low", None),
                        choice("medium", "chat.effort_medium", None),
                        choice("high", "chat.effort_high", None),
                        choice("xhigh", "chat.effort_extra", None),
                        choice("max", "chat.effort_max", None),
                    ],
                    presentation: ChoicePresentation::SearchableDropdown,
                },
            ),
        ],
    }
}
