//! Additional settings projection section builders (appearance, models, trust, agent, data).

use super::project::{RowMeta, choice, make_row, toggle};
use super::schema::{
    ChoicePresentation, ControlSpec, SettingId, SettingPlatform, SettingRow, SettingSection,
    SettingTabId, UiPrefsRecord,
};
use crate::AppSettings;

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
                    default_value: 15,
                    unit_key: Some("settings.appearance.pixels".to_owned()),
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
                    unit_key: Some("settings.appearance.pixels".to_owned()),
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
                    id: SettingId::LayoutMode,
                    anchor: "appearance.layout",
                    tab: a,
                    sec,
                    label: "settings.appearance.layout",
                    desc: None,
                    platform: SettingPlatform::All,
                    verb: Some("/layout"),
                },
                ControlSpec::SegmentedChoice {
                    value: s.layout_mode.clone(),
                    choices: vec![
                        choice("open_folio", "shell.layout.folio", Some("document")),
                        choice("bubbles", "shell.layout.bubbles", Some("bubbles")),
                    ],
                    presentation: ChoicePresentation::Dropdown,
                },
            ),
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
                    label: "settings.default_models.thinking_levels_heading",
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
                    presentation: ChoicePresentation::Dropdown,
                },
            ),
        ],
    }
}
