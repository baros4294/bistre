//! Cross-platform tray preference parsing and fallback icon rasterization for `bistre-daemon`.

#![cfg(any(target_os = "linux", test))]

use bistre_core::InProcessEngine;

/// `kv_meta` key storing Flutter UI display preferences (`systemTrayEnabled`, `quickEntryShortcut`).
pub(crate) const UI_PREFS_KV_KEY: &str = "settings.ui_prefs";
/// `kv_meta` key storing localized tray menu labels (`{"quickAsk":"...","open":"...","quit":"..."}`).
pub(crate) const TRAY_LABELS_KV_KEY: &str = "settings.tray_labels";
/// `kv_meta` key storing the live Linux global hotkey registration status for Settings > Shortcuts.
#[cfg(any(target_os = "linux", test))]
pub(crate) const HOTKEY_STATUS_KV_KEY: &str = "runtime.quick_entry_hotkey_status";
/// Default quick-entry shortcut combo (matches Dart `kDefaultQuickEntryShortcut`).
pub(crate) const DEFAULT_QUICK_ENTRY_SHORTCUT: &str = "Ctrl+Alt+Shift+B";

/// Localized labels for the desktop system tray menu.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TrayLabels {
    pub(crate) quick_ask: String,
    pub(crate) open: String,
    pub(crate) quit: String,
}

impl Default for TrayLabels {
    fn default() -> Self {
        Self {
            quick_ask: "Quick Ask".to_owned(),
            open: "Open".to_owned(),
            quit: "Quit".to_owned(),
        }
    }
}

/// Reads whether the desktop system tray is enabled in `settings.ui_prefs`.
/// Fails closed to `false` when unset or unreadable.
pub(crate) fn tray_enabled_in_storage(engine: &InProcessEngine) -> bool {
    let raw = match engine.storage().get_kv_meta(UI_PREFS_KV_KEY) {
        Ok(Some(v)) => v,
        Ok(None) => return false,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "reading tray preference failed");
            return false;
        }
    };
    parse_tray_enabled(&raw)
}

/// Parses `systemTrayEnabled` from a `settings.ui_prefs` JSON blob.
pub(crate) fn parse_tray_enabled(raw: &str) -> bool {
    let val = match serde_json::from_str::<serde_json::Value>(raw) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(error = %err, "parsing tray preference JSON failed");
            return false;
        }
    };
    val.get("systemTrayEnabled")
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false)
}

/// Reads the configured global quick-entry shortcut from `settings.ui_prefs`.
/// Falls back to `DEFAULT_QUICK_ENTRY_SHORTCUT` when unset; empty string disables it.
pub(crate) fn quick_entry_shortcut_in_storage(engine: &InProcessEngine) -> String {
    let raw = match engine.storage().get_kv_meta(UI_PREFS_KV_KEY) {
        Ok(Some(v)) => v,
        Ok(None) => return DEFAULT_QUICK_ENTRY_SHORTCUT.to_owned(),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "reading quick entry shortcut failed"
            );
            return DEFAULT_QUICK_ENTRY_SHORTCUT.to_owned();
        }
    };
    parse_quick_entry_shortcut(&raw)
}

/// Parses `quickEntryShortcut` from a `settings.ui_prefs` JSON blob.
pub(crate) fn parse_quick_entry_shortcut(raw: &str) -> String {
    let val = match serde_json::from_str::<serde_json::Value>(raw) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(error = %err, "parsing quick entry shortcut JSON failed");
            return DEFAULT_QUICK_ENTRY_SHORTCUT.to_owned();
        }
    };
    match val
        .get("quickEntryShortcut")
        .and_then(serde_json::Value::as_str)
    {
        Some(s) => s.trim().to_owned(),
        None => DEFAULT_QUICK_ENTRY_SHORTCUT.to_owned(),
    }
}

/// Reads localized tray labels from `settings.tray_labels`, falling back to defaults.
pub(crate) fn tray_labels_in_storage(engine: &InProcessEngine) -> TrayLabels {
    let raw = match engine.storage().get_kv_meta(TRAY_LABELS_KV_KEY) {
        Ok(Some(v)) => v,
        Ok(None) => return TrayLabels::default(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "reading tray labels failed");
            return TrayLabels::default();
        }
    };
    parse_tray_labels(&raw)
}

/// Parses localized `quickAsk`/`open`/`quit` labels from JSON, keeping defaults for missing/blank entries.
pub(crate) fn parse_tray_labels(raw: &str) -> TrayLabels {
    let mut out = TrayLabels::default();
    let val = match serde_json::from_str::<serde_json::Value>(raw) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(error = %err, "parsing tray labels JSON failed");
            return out;
        }
    };
    if let Some(quick_ask) = val
        .get("quickAsk")
        .or_else(|| val.get("quick_ask"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        quick_ask.clone_into(&mut out.quick_ask);
    }
    if let Some(open) = val
        .get("open")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        open.clone_into(&mut out.open);
    }
    if let Some(quit) = val
        .get("quit")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        quit.clone_into(&mut out.quit);
    }
    out
}

/// Escapes underscores for `dbusmenu` / `ksni` labels (`_` marks a mnemonic unless doubled).
pub(crate) fn escape_dbusmenu_label(label: &str) -> String {
    label.replace('_', "__")
}

/// Fallback 24x24 ARGB32 (network byte order) Bistre sepia-ink emblem for Linux tray hosts when
/// the `bistre` theme icon is not installed system-wide (portable tarball / `AppImage`).
pub(crate) fn fallback_argb32_icon_24() -> (i32, i32, Vec<u8>) {
    const SIZE: usize = 24;
    // Double-scaled integer coordinates (`2*x - 23`, center at 11.5) avoid float casts.
    const OUTER_R2_SQ: i32 = 21 * 21;
    const INNER_R2_SQ: i32 = 18 * 18;
    let mut data = vec![0_u8; SIZE * SIZE * 4];

    for y in 0..SIZE {
        let y_i32 = i32::try_from(y).unwrap_or(0);
        let dy2 = y_i32 * 2 - 23;
        for x in 0..SIZE {
            let x_i32 = i32::try_from(x).unwrap_or(0);
            let dx2 = x_i32 * 2 - 23;
            let dist_sq = dx2 * dx2 + dy2 * dy2;
            if dist_sq > OUTER_R2_SQ {
                continue;
            }
            let offset = (y * SIZE + x) * 4;
            let is_nib = (9..=14).contains(&x) && (5..=18).contains(&y) && {
                let half2 = if y < 12 { y_i32 - 4 } else { 19 - y_i32 };
                dx2.abs() <= half2 + 1
            };
            let is_nib_slit = x == 12 && (11..=16).contains(&y);
            // Warm paper disc (#F6EFE2) with sepia ink ring and nib (#3B281B).
            let (a, r, g, b) = if dist_sq >= INNER_R2_SQ || (is_nib && !is_nib_slit) {
                (0xFF, 0x3B, 0x28, 0x1B)
            } else {
                (0xFF, 0xF6, 0xEF, 0xE2)
            };
            if let Some(pixel) = data.get_mut(offset..offset + 4) {
                pixel.copy_from_slice(&[a, r, g, b]);
            }
        }
    }
    (24, 24, data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_tray_enabled_and_fails_closed_on_bad_json() {
        assert!(parse_tray_enabled(r#"{"systemTrayEnabled":true}"#));
        assert!(!parse_tray_enabled(r#"{"systemTrayEnabled":false}"#));
        assert!(!parse_tray_enabled("{}"));
        assert!(!parse_tray_enabled("not json"));
    }

    #[test]
    fn parses_tray_labels_and_escapes_mnemonics() {
        let labels =
            parse_tray_labels(r#"{"quickAsk":"Quick_Ask","open":"Open Bistre","quit":"Quit_Now"}"#);
        assert_eq!(labels.quick_ask, "Quick_Ask");
        assert_eq!(labels.open, "Open Bistre");
        assert_eq!(labels.quit, "Quit_Now");
        assert_eq!(escape_dbusmenu_label(&labels.quit), "Quit__Now");
        assert_eq!(escape_dbusmenu_label(&labels.quick_ask), "Quick__Ask");

        let defaults = parse_tray_labels(r#"{"open":"   "}"#);
        assert_eq!(defaults, TrayLabels::default());
        assert_eq!(
            parse_quick_entry_shortcut(r#"{"quickEntryShortcut":"Ctrl+Alt+Q"}"#),
            "Ctrl+Alt+Q"
        );
        assert_eq!(
            parse_quick_entry_shortcut(r#"{"quickEntryShortcut":""}"#),
            ""
        );
        assert_eq!(
            parse_quick_entry_shortcut("{}"),
            DEFAULT_QUICK_ENTRY_SHORTCUT
        );
    }

    #[test]
    fn fallback_icon_has_expected_argb32_dimensions() {
        let (w, h, data) = fallback_argb32_icon_24();
        assert_eq!((w, h), (24, 24));
        assert_eq!(data.len(), 24 * 24 * 4);
        assert_eq!(data.get((12 * 24 + 12) * 4).copied(), Some(0xFF));
    }

    #[tokio::test]
    async fn storage_helpers_read_tray_prefs_and_labels() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), None)?;
        assert!(!tray_enabled_in_storage(&engine));
        assert_eq!(tray_labels_in_storage(&engine), TrayLabels::default());

        engine
            .set_kv_meta(
                UI_PREFS_KV_KEY.to_owned(),
                r#"{"systemTrayEnabled":true,"quickEntryShortcut":"Ctrl+Alt+K"}"#.to_owned(),
            )
            .await?;
        engine
            .set_kv_meta(
                TRAY_LABELS_KV_KEY.to_owned(),
                r#"{"quickAsk":"Question rapide","open":"Ouvrir","quit":"Quitter"}"#.to_owned(),
            )
            .await?;
        assert!(tray_enabled_in_storage(&engine));
        assert_eq!(quick_entry_shortcut_in_storage(&engine), "Ctrl+Alt+K");
        assert_eq!(
            tray_labels_in_storage(&engine),
            TrayLabels {
                quick_ask: "Question rapide".to_owned(),
                open: "Ouvrir".to_owned(),
                quit: "Quitter".to_owned(),
            }
        );
        engine.shutdown().await?;
        Ok(())
    }
}
