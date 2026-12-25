use std::collections::HashSet;

use crate::{
    AppSettings, MoneyMicros, SettingId, SettingMutation, SettingValue, TrustPreset, UiPrefsRecord,
    apply_setting_mutation_in_memory, normalize_theme_id, parse_slash_setting, project_settings,
};

#[test]
fn projection_covers_every_setting_id_uniquely() {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let mut seen = HashSet::new();
    for section in &proj.sections {
        assert_ne!(section.id, "");
        assert_ne!(section.title_key, "");
        for row in &section.rows {
            assert!(seen.insert(row.id), "duplicate setting id: {:?}", row.id);
            assert_ne!(row.anchor_key, "");
            assert_ne!(row.label_key, "");
        }
    }
    assert_eq!(seen.len(), SettingId::ALL.len());
}

#[test]
fn legacy_ui_prefs_preserves_unknown_keys() {
    let legacy = r##"{
        "showModelIcon": false,
        "codeSyntaxThemeLight": "sepia_warm",
        "codeSyntaxThemeDark": "espresso_amber",
        "quickEntryShortcut": "Ctrl+Alt+Space",
        "customTheme": { "bgCanvas": "#112233" }
    }"##;
    let parsed = UiPrefsRecord::from_legacy_json(Some(legacy));
    assert_eq!(parsed.chat_density, "compact");
    assert_eq!(parsed.code_syntax_theme_light, "");
    assert_eq!(parsed.code_syntax_theme_dark, "");
    assert!(parsed.syntax_theme_auto_migrated);
    assert_eq!(
        parsed
            .extra
            .get("quickEntryShortcut")
            .and_then(|v| v.as_str()),
        Some("Ctrl+Alt+Space")
    );
    assert!(parsed.extra.contains_key("customTheme"));

    let detailed = UiPrefsRecord::from_legacy_json(Some(r#"{"showUserTimestamp": true}"#));
    assert_eq!(detailed.chat_density, "detailed");
    assert_eq!(normalize_theme_id("night_blue"), "night");
    assert_eq!(normalize_theme_id("warm_ivory"), "day");
}

#[test]
fn mutation_validation_fails_closed_without_mutating() {
    let mut s = AppSettings::default();
    let mut u = UiPrefsRecord::default();
    let orig_s = s.clone();
    let orig_u = u.clone();

    let bad_cases = [
        SettingMutation {
            id: SettingId::Theme,
            value: SettingValue::Text("neon".to_owned()),
        },
        SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(4),
        },
        SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(99),
        },
        SettingMutation {
            id: SettingId::CustomAccentHex,
            value: SettingValue::Text("zzzzzz".to_owned()),
        },
        SettingMutation {
            id: SettingId::WalletDailyCeilingMicros,
            value: SettingValue::Text("-5".to_owned()),
        },
        SettingMutation {
            id: SettingId::TrustPreset,
            value: SettingValue::Text("yolo".to_owned()),
        },
        SettingMutation {
            id: SettingId::AutoCompactAtPercent,
            value: SettingValue::Int(10),
        },
        SettingMutation {
            id: SettingId::OtaFeedUrl,
            value: SettingValue::Text("http://insecure.test".to_owned()),
        },
        SettingMutation {
            id: SettingId::Locale,
            value: SettingValue::Text("xx".to_owned()),
        },
        SettingMutation {
            id: SettingId::SendOnEnter,
            value: SettingValue::Int(1),
        },
    ];
    for case in &bad_cases {
        assert!(apply_setting_mutation_in_memory(&mut s, &mut u, case).is_err());
    }
    assert_eq!(s, orig_s);
    assert_eq!(u, orig_u);
}

fn slash_verb_parity_cases() -> [(&'static str, SettingMutation); 9] {
    [
        (
            "/theme dark",
            SettingMutation {
                id: SettingId::Theme,
                value: SettingValue::Text("night".to_owned()),
            },
        ),
        (
            "/font-size 18",
            SettingMutation {
                id: SettingId::FontSizePx,
                value: SettingValue::Int(18),
            },
        ),
        (
            "/layout document",
            SettingMutation {
                id: SettingId::LayoutMode,
                value: SettingValue::Text("open_folio".to_owned()),
            },
        ),
        (
            "/density compact",
            SettingMutation {
                id: SettingId::ChatDensity,
                value: SettingValue::Text("compact".to_owned()),
            },
        ),
        (
            "/trust balanced",
            SettingMutation {
                id: SettingId::TrustPreset,
                value: SettingValue::Text("balanced".to_owned()),
            },
        ),
        (
            "/budget $12.50",
            SettingMutation {
                id: SettingId::WalletDailyCeilingMicros,
                value: SettingValue::Text("$12.50".to_owned()),
            },
        ),
        (
            "/private off",
            SettingMutation {
                id: SettingId::ProviderStatelessDefault,
                value: SettingValue::Bool(false),
            },
        ),
        (
            "/enter-sends off",
            SettingMutation {
                id: SettingId::SendOnEnter,
                value: SettingValue::Bool(false),
            },
        ),
        (
            "/compact-at 75%",
            SettingMutation {
                id: SettingId::AutoCompactAtPercent,
                value: SettingValue::Int(75),
            },
        ),
    ]
}

#[test]
fn slash_verbs_match_ui_mutations_identically() -> Result<(), Box<dyn std::error::Error>> {
    let (mut s_slash, mut u_slash) = (AppSettings::default(), UiPrefsRecord::default());
    let (mut s_ui, mut u_ui) = (AppSettings::default(), UiPrefsRecord::default());

    for (cmd, ui_mut) in slash_verb_parity_cases() {
        let parsed = parse_slash_setting(cmd).ok_or("known verb")??;
        assert_eq!(parsed, ui_mut);
        apply_setting_mutation_in_memory(&mut s_slash, &mut u_slash, &parsed)?;
        apply_setting_mutation_in_memory(&mut s_ui, &mut u_ui, &ui_mut)?;
    }
    assert_eq!(s_slash, s_ui);
    assert_eq!(u_slash, u_ui);
    assert_eq!(
        s_slash.wallet_daily_ceiling_micros,
        Some(MoneyMicros::from_micros(12_500_000))
    );
    assert_eq!(s_slash.trust_preset, TrustPreset::GuidedCraft);
    assert!(parse_slash_setting("/compact keep auth notes").is_none());
    assert!(parse_slash_setting("/goal ship feature").is_none());
    Ok(())
}

#[test]
fn reasoning_effort_uses_localized_keys_and_locale_keeps_autonyms()
-> Result<(), Box<dyn std::error::Error>> {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let find_choices = |id: SettingId| {
        proj.sections
            .iter()
            .flat_map(|s| s.rows.iter())
            .find(|r| r.id == id)
            .and_then(|r| match &r.control {
                crate::ControlSpec::SegmentedChoice { choices, .. } => Some(choices.as_slice()),
                _ => None,
            })
    };

    let effort_choices = find_choices(SettingId::ReasoningEffort).ok_or("effort row")?;
    assert_eq!(effort_choices.len(), 8);
    for c in effort_choices {
        assert!(
            c.literal_label.is_none(),
            "effort choice `{}` must use localized label_key",
            c.value
        );
        assert!(
            c.label_key.starts_with("chat.effort"),
            "unexpected effort label_key: {}",
            c.label_key
        );
    }

    let locale_choices = find_choices(SettingId::Locale).ok_or("locale row")?;
    let autonyms: Vec<Option<&str>> = locale_choices
        .iter()
        .map(|c| c.literal_label.as_deref())
        .collect();
    assert_eq!(
        autonyms,
        vec![Some("English"), Some("Tiếng Việt"), Some("العربية")]
    );
    Ok(())
}
