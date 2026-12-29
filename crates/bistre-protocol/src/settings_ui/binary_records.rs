//! Binary wire encoders and decoders for [`AppSettings`] and [`UiPrefsRecord`].

use std::collections::BTreeMap;

use crate::AppSettings;
use crate::binary_ipc::{
    BinReader, BinWriter, WireResult, read_settings_wire, write_settings_wire,
};

use super::{CustomThemeOverrides, UiPrefsRecord};

pub(super) fn write_app_settings(w: &mut BinWriter<'_>, s: &AppSettings) -> WireResult<()> {
    write_settings_wire(w, s, true)
}

pub(super) fn read_app_settings(r: &mut BinReader<'_>) -> WireResult<AppSettings> {
    read_settings_wire(r, true)
}

pub(crate) fn write_ui_prefs(w: &mut BinWriter<'_>, u: &UiPrefsRecord) -> WireResult<()> {
    w.str(&u.chat_density)?;
    w.str(&u.message_nav_visibility)?;
    w.write_bool(u.show_user_avatar);
    w.write_bool(u.render_user_markdown);
    w.write_bool(u.render_math_formulas);
    w.write_bool(u.auto_collapse_code_blocks);
    w.write_bool(u.auto_collapse_thinking);
    w.write_bool(u.collapse_long_messages);
    w.write_bool(u.confirm_before_deleting_chat);
    w.write_bool(u.confirm_before_regenerating);
    w.str(&u.code_syntax_theme_light)?;
    w.str(&u.code_syntax_theme_dark)?;
    w.write_bool(u.desktop_notify_on_complete);
    w.write_bool(u.desktop_notify_on_approval);
    w.write_bool(u.desktop_notify_on_failure);
    w.write_bool(u.desktop_notify_sound);
    w.write_bool(u.run_on_startup);
    w.write_bool(u.system_tray_enabled);
    w.write_bool(u.computer_use_enabled);
    w.write_bool(u.new_chat_on_launch);
    w.write_bool(u.new_chat_on_assistant_switch);
    w.write_bool(u.new_chat_after_delete);
    w.write_bool(u.follow_while_streaming);
    if let Some(ct) = u.custom_theme.as_ref() {
        for slot in ct.token_slots() {
            w.opt_str(slot.as_deref())?;
        }
        w.write_bool(ct.auto_contrast);
    } else {
        for _ in 0..12 {
            w.write_u8(0);
        }
        w.write_bool(true);
    }
    Ok(())
}

pub(crate) fn read_ui_prefs(r: &mut BinReader<'_>) -> WireResult<UiPrefsRecord> {
    let mut rec = UiPrefsRecord {
        chat_density: r.string()?,
        message_nav_visibility: r.string()?,
        show_user_avatar: r.bool()?,
        render_user_markdown: r.bool()?,
        render_math_formulas: r.bool()?,
        auto_collapse_code_blocks: r.bool()?,
        auto_collapse_thinking: r.bool()?,
        collapse_long_messages: r.bool()?,
        confirm_before_deleting_chat: r.bool()?,
        confirm_before_regenerating: r.bool()?,
        code_syntax_theme_light: r.string()?,
        code_syntax_theme_dark: r.string()?,
        desktop_notify_on_complete: r.bool()?,
        desktop_notify_on_approval: r.bool()?,
        desktop_notify_on_failure: r.bool()?,
        desktop_notify_sound: r.bool()?,
        run_on_startup: r.bool()?,
        system_tray_enabled: r.bool()?,
        computer_use_enabled: r.bool()?,
        new_chat_on_launch: r.bool()?,
        new_chat_on_assistant_switch: r.bool()?,
        new_chat_after_delete: r.bool()?,
        follow_while_streaming: r.bool()?,
        sidebar_tab: None,
        custom_theme: None,
        extra: BTreeMap::new(),
    };
    let ct = CustomThemeOverrides {
        bg_canvas: r.opt_string()?,
        bg_surface: r.opt_string()?,
        bg_elevated: r.opt_string()?,
        ink_primary: r.opt_string()?,
        ink_secondary: r.opt_string()?,
        ink_muted: r.opt_string()?,
        accent_wax: r.opt_string()?,
        accent_brass: r.opt_string()?,
        border_hairline: r.opt_string()?,
        status_ok: r.opt_string()?,
        status_warn: r.opt_string()?,
        status_err: r.opt_string()?,
        auto_contrast: r.bool()?,
    };
    rec.custom_theme = (!ct.is_default()).then_some(ct);
    Ok(rec)
}
