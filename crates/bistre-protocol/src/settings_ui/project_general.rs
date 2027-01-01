//! General behavior, rendering, and desktop notification section builders for [`SettingsProjection`].

use super::project::{RowMeta, choice, make_row, toggle, toggle_ext};
use super::schema::{
    ChoicePresentation, ControlSpec, SettingId, SettingPlatform, SettingRow, SettingSection,
    SettingTabId, UiPrefsRecord,
};
use crate::AppSettings;

pub(super) fn general_behavior_section(s: &AppSettings, u: &UiPrefsRecord) -> SettingSection {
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

pub(super) fn general_rendering_section(u: &UiPrefsRecord) -> SettingSection {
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

pub(super) fn general_notifications_section(u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    let sec = "general.notifications";
    let item = |id, anchor, label, val| toggle(id, anchor, g, sec, label, val);
    SettingSection {
        id: sec.to_owned(),
        tab: g,
        title_key: "settings.notifications.heading".to_owned(),
        rows: vec![
            item(
                SettingId::DesktopNotifyOnComplete,
                "appearance.desktop.notify",
                "settings.desktop.notify",
                u.desktop_notify_on_complete,
            ),
            item(
                SettingId::DesktopNotifyOnApproval,
                "appearance.desktop.notify_approval",
                "settings.desktop.notify_approval",
                u.desktop_notify_on_approval,
            ),
            item(
                SettingId::DesktopNotifyOnFailure,
                "appearance.desktop.notify_failure",
                "settings.desktop.notify_failure",
                u.desktop_notify_on_failure,
            ),
            item(
                SettingId::DesktopNotifySound,
                "appearance.desktop.notify_sound",
                "settings.desktop.notify_sound",
                u.desktop_notify_sound,
            ),
        ],
    }
}

pub(super) fn general_desktop_section(u: &UiPrefsRecord) -> SettingSection {
    let g = SettingTabId::General;
    let sec = "general.desktop";
    let item = |id, anchor, label, val| {
        toggle_ext(
            RowMeta {
                id,
                anchor,
                tab: g,
                sec,
                label,
                desc: None,
                platform: SettingPlatform::Desktop,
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
                SettingId::RunOnStartup,
                "appearance.desktop.run_startup",
                "settings.desktop.run_startup",
                u.run_on_startup,
            ),
            item(
                SettingId::SystemTrayEnabled,
                "appearance.desktop.system_tray",
                "settings.desktop.system_tray",
                u.system_tray_enabled,
            ),
        ],
    }
}
