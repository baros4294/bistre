//! Cross-platform tray preference parsing and fallback icon rasterization for `bistre-daemon`.

#![cfg(any(target_os = "linux", test))]

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use bistre_core::InProcessEngine;
use serde::Deserialize;
use serde_json::value::RawValue;

/// `kv_meta` key storing Flutter UI display preferences (`systemTrayEnabled`).
pub(crate) const UI_PREFS_KV_KEY: &str = "settings.ui_prefs";
/// `kv_meta` key storing localized tray menu labels (`{"open":"...","quit":"..."}`).
pub(crate) const TRAY_LABELS_KV_KEY: &str = "settings.tray_labels";

/// Localized labels for the desktop system tray menu.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TrayLabels {
    pub(crate) open: String,
    pub(crate) quit: String,
}

impl Default for TrayLabels {
    fn default() -> Self {
        Self {
            open: "Open".to_owned(),
            quit: "Quit".to_owned(),
        }
    }
}

fn read_kv_meta(engine: &InProcessEngine, key: &str, ctx: &str) -> Option<String> {
    match engine.storage().get_kv_meta(key) {
        Ok(val) => val,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "{ctx}");
            None
        }
    }
}

#[derive(ThinDeserialize)]
#[thin_serde(rename_all = "camelCase")]
struct TrayPrefsWire<'a> {
    #[thin_serde(default, borrow)]
    system_tray_enabled: Option<&'a RawValue>,
}

#[derive(ThinDeserialize)]
struct TrayLabelsWire<'a> {
    #[thin_serde(default, borrow)]
    open: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    quit: Option<&'a RawValue>,
}

fn raw_str<'a>(raw: Option<&'a RawValue>) -> Option<Cow<'a, str>> {
    let s = raw?.get();
    match serde_json::from_str::<&'a str>(s) {
        Ok(borrowed) => Some(Cow::Borrowed(borrowed)),
        Err(_) if s.starts_with('"') => match serde_json::from_str::<String>(s) {
            Ok(owned) => Some(Cow::Owned(owned)),
            Err(_) => None,
        },
        Err(_) => None,
    }
}

fn parse_json_wire<'a, T: Deserialize<'a>>(raw: &'a str, ctx: &str) -> Option<T> {
    match serde_json::from_str(raw) {
        Ok(val) => Some(val),
        Err(err) => {
            tracing::warn!(error = %err, "{ctx}");
            None
        }
    }
}

fn assign_non_empty(slot: &mut String, val: Option<&str>) {
    if let Some(s) = val.map(str::trim).filter(|s| !s.is_empty()) {
        s.clone_into(slot);
    }
}

/// Reads whether the desktop system tray is enabled in `settings.ui_prefs`.
/// Fails closed to `false` when unset or unreadable.
pub(crate) fn tray_enabled_in_storage(engine: &InProcessEngine) -> bool {
    read_kv_meta(engine, UI_PREFS_KV_KEY, "reading tray preference failed")
        .is_some_and(|raw| parse_tray_enabled(&raw))
}

/// Parses `systemTrayEnabled` from a `settings.ui_prefs` JSON blob.
pub(crate) fn parse_tray_enabled(raw: &str) -> bool {
    parse_json_wire::<TrayPrefsWire<'_>>(raw, "parsing tray preference JSON failed")
        .and_then(
            |v| match serde_json::from_str::<bool>(v.system_tray_enabled?.get()) {
                Ok(flag) => Some(flag),
                Err(_) => None,
            },
        )
        .unwrap_or(false)
}

/// Reads localized tray labels from `settings.tray_labels`, falling back to defaults.
pub(crate) fn tray_labels_in_storage(engine: &InProcessEngine) -> TrayLabels {
    read_kv_meta(engine, TRAY_LABELS_KV_KEY, "reading tray labels failed")
        .map_or_else(TrayLabels::default, |raw| parse_tray_labels(&raw))
}

/// Parses localized `open`/`quit` labels from JSON, keeping defaults for missing/blank entries.
pub(crate) fn parse_tray_labels(raw: &str) -> TrayLabels {
    let mut out = TrayLabels::default();
    if let Some(v) = parse_json_wire::<TrayLabelsWire<'_>>(raw, "parsing tray labels JSON failed") {
        assign_non_empty(&mut out.open, raw_str(v.open).as_deref());
        assign_non_empty(&mut out.quit, raw_str(v.quit).as_deref());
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
    const INK: [u8; 4] = [0xFF, 0x3B, 0x28, 0x1B];
    const PAPER: [u8; 4] = [0xFF, 0xF6, 0xEF, 0xE2];
    let mut data = vec![0_u8; 24 * 24 * 4];
    for y in 0..24_i32 {
        let dy2 = y * 2 - 23;
        for x in 0..24_i32 {
            let (dx2, dist_sq) = (x * 2 - 23, (x * 2 - 23).pow(2) + dy2 * dy2);
            if dist_sq > 21 * 21 {
                continue;
            }
            let half2 = if y < 12 { y - 4 } else { 19 - y };
            let nib = (9..=14).contains(&x)
                && (5..=18).contains(&y)
                && dx2.abs() <= half2 + 1
                && !(x == 12 && (11..=16).contains(&y));
            let idx = usize::try_from(y * 24 + x).unwrap_or(0) * 4;
            if let Some(px) = data.get_mut(idx..idx + 4) {
                px.copy_from_slice(if dist_sq >= 18 * 18 || nib {
                    &INK
                } else {
                    &PAPER
                });
            }
        }
    }
    (24, 24, data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_tray_enabled_rejects_bad_json() {
        assert!(parse_tray_enabled(r#"{"systemTrayEnabled":true}"#));
        assert!(parse_tray_enabled(
            r#"{"unknown":{"nested":1},"systemTrayEnabled":true}"#
        ));
        assert!(!parse_tray_enabled(r#"{"systemTrayEnabled":false}"#));
        assert!(!parse_tray_enabled(r#"{"systemTrayEnabled":"true"}"#));
        assert!(!parse_tray_enabled(r#"{"systemTrayEnabled":1}"#));
        assert!(!parse_tray_enabled(r#"{"systemTrayEnabled":null}"#));
        assert!(!parse_tray_enabled("{}"));
        assert!(!parse_tray_enabled("[]"));
        assert!(!parse_tray_enabled("not json"));
    }

    #[test]
    fn parses_tray_labels_escapes_mnemonics() {
        let labels = parse_tray_labels(r#"{"open":"Open_Bistre","quit":"Quit_Now"}"#);
        assert_eq!(labels.open, "Open_Bistre");
        assert_eq!(labels.quit, "Quit_Now");
        assert_eq!(escape_dbusmenu_label(&labels.open), "Open__Bistre");
        assert_eq!(escape_dbusmenu_label(&labels.quit), "Quit__Now");

        let defaults = parse_tray_labels(r#"{"open":"   "}"#);
        assert_eq!(defaults, TrayLabels::default());

        // Non-string entries keep defaults without discarding valid sibling fields.
        let mixed = parse_tray_labels(r#"{"open":123,"quit":" Exit\u0021 "}"#);
        assert_eq!(
            mixed,
            TrayLabels {
                open: "Open".to_owned(),
                quit: "Exit!".to_owned(),
            }
        );
        assert_eq!(parse_tray_labels("not json"), TrayLabels::default());

        // Legacy payloads with unknown keys are tolerated cleanly on upgrade.
        let legacy = parse_tray_labels(r#"{"unknown":"Ignored","open":"Show","quit":"Exit"}"#);
        assert_eq!(
            legacy,
            TrayLabels {
                open: "Show".to_owned(),
                quit: "Exit".to_owned(),
            }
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
    async fn storage_helpers_read_tray_prefs_labels() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), None)?;
        assert!(!tray_enabled_in_storage(&engine));
        assert_eq!(tray_labels_in_storage(&engine), TrayLabels::default());

        engine
            .set_kv_meta(
                UI_PREFS_KV_KEY.to_owned(),
                r#"{"systemTrayEnabled":true,"legacyUnknownKey":"kept"}"#.to_owned(),
            )
            .await?;
        engine
            .set_kv_meta(
                TRAY_LABELS_KV_KEY.to_owned(),
                r#"{"open":"Ouvrir","quit":"Quitter"}"#.to_owned(),
            )
            .await?;
        assert!(tray_enabled_in_storage(&engine));
        assert_eq!(
            tray_labels_in_storage(&engine),
            TrayLabels {
                open: "Ouvrir".to_owned(),
                quit: "Quitter".to_owned(),
            }
        );
        engine.shutdown().await?;
        Ok(())
    }
}
