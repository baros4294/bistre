use std::collections::HashSet;

use crate::{
    AppSettings, ChoicePresentation, ControlSpec, CustomThemeOverrides, MoneyMicros, SettingId,
    SettingMutation, SettingMutationResult, SettingValue, TrustPreset, UiPrefsRecord,
    apply_setting_mutation_in_memory, decode_setting_mutation_result,
    encode_setting_mutation_result, normalize_theme_id, parse_slash_setting, project_settings,
};

#[test]
fn projection_covers_every_setting_id_uniquely() {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let mut seen = HashSet::new();
    let mut anchors = HashSet::new();
    for section in &proj.sections {
        assert_ne!(section.id, "");
        assert_ne!(section.title_key, "");
        for row in &section.rows {
            assert!(seen.insert(row.id), "duplicate setting id: {:?}", row.id);
            assert!(
                anchors.insert(row.anchor_key.clone()),
                "duplicate anchor key: {}",
                row.anchor_key
            );
            assert_ne!(row.anchor_key, "");
            assert_ne!(row.label_key, "");
        }
    }
    assert_eq!(seen.len(), SettingId::ALL.len());
}

#[test]
fn general_profile_projects_toggles_show_user_avatar() -> Result<(), Box<dyn std::error::Error>> {
    let mut settings = AppSettings::default();
    let mut prefs = UiPrefsRecord::default();
    let proj = project_settings(&settings, &prefs);
    let profile = proj
        .sections
        .iter()
        .find(|s| s.id == "general.profile")
        .ok_or("missing general.profile section")?;
    let row = profile
        .rows
        .iter()
        .find(|r| r.id == SettingId::ShowUserAvatar)
        .ok_or("missing ShowUserAvatar row in general.profile")?;
    assert_eq!(row.label_key, "settings.profile.show_avatar");
    assert_eq!(row.control, ControlSpec::Toggle { value: true });

    apply_setting_mutation_in_memory(
        &mut settings,
        &mut prefs,
        &SettingMutation {
            id: SettingId::ShowUserAvatar,
            value: SettingValue::Bool(false),
        },
    )?;
    let updated_proj = project_settings(&settings, &prefs);
    let updated_row = updated_proj
        .sections
        .iter()
        .flat_map(|s| s.rows.iter())
        .find(|r| r.id == SettingId::ShowUserAvatar)
        .ok_or("missing updated ShowUserAvatar row")?;
    assert_eq!(updated_row.control, ControlSpec::Toggle { value: false });
    Ok(())
}

#[test]
fn setting_id_as_str_from_str_key_match_serde_json() -> Result<(), Box<dyn std::error::Error>> {
    let mut seen_keys = HashSet::new();
    for &id in SettingId::ALL
        .iter()
        .chain(SettingId::NON_PROJECTED.iter())
        .chain(std::iter::once(&SettingId::Unknown))
    {
        let serde_key = serde_json::to_string(&id)?;
        let expected = serde_key.trim_matches('"');
        assert_eq!(id.as_str(), expected, "as_str mismatch for {id:?}");
        assert_eq!(
            SettingId::from_str_key(expected),
            id,
            "from_str_key mismatch for {expected}"
        );
        let serde_roundtrip: SettingId = serde_json::from_str(&serde_key)?;
        assert_eq!(serde_roundtrip, id);
        assert!(
            seen_keys.insert(id.as_str()),
            "duplicate key {}",
            id.as_str()
        );
    }
    for unknown in ["", "layout_mode", "future_setting_key"] {
        assert_eq!(SettingId::from_str_key(unknown), SettingId::Unknown);
    }
    Ok(())
}

#[test]
fn default_font_size_is_14_in_projection() -> Result<(), Box<dyn std::error::Error>> {
    let defaults = AppSettings::default();
    assert_eq!(defaults.font_size_px, 14);
    let from_empty: AppSettings = serde_json::from_str("{}")?;
    assert_eq!(from_empty.font_size_px, 14);

    let proj = project_settings(&defaults, &UiPrefsRecord::default());
    let row = proj
        .sections
        .iter()
        .flat_map(|sec| sec.rows.iter())
        .find(|r| r.id == SettingId::FontSizePx)
        .ok_or("missing FontSizePx row")?;
    let ControlSpec::Slider {
        value,
        default_value,
        ..
    } = &row.control
    else {
        return Err("FontSizePx row must be Slider".into());
    };
    assert_eq!((*value, *default_value), (14, 14));
    Ok(())
}

#[test]
fn projection_splits_subpage_sections_cleanly() -> Result<(), Box<dyn std::error::Error>> {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let sec = |id: &str| {
        proj.sections
            .iter()
            .find(|s| s.id == id)
            .ok_or_else(|| format!("missing section {id}"))
    };
    let updates = sec("data.updates")?;
    assert!(
        !updates
            .rows
            .iter()
            .any(|r| r.id == SettingId::ResetUserSettings)
    );
    let storage = sec("data.storage")?;
    assert_eq!(
        storage.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![SettingId::ResetUserSettings]
    );
    let workspace = sec("agent.workspace")?;
    assert_eq!(
        workspace.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![SettingId::PersistentMode]
    );
    let sleep = sec("agent.sleep")?;
    assert_eq!(
        sleep.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![
            SettingId::KeepAwakeWhileRunning,
            SettingId::WindowsKeepAwakeOnBattery,
            SettingId::DaemonKeepAliveWhenActive,
            SettingId::UnattendedPolicy,
            SettingId::AndroidKeepReady,
        ]
    );
    let device = sec("agent.device")?;
    assert_eq!(
        device.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![
            SettingId::ComputerUseEnabled,
            SettingId::TermuxBridgeEnabled,
        ]
    );
    let budget = sec("trust.budget")?;
    assert_eq!(
        budget.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![
            SettingId::WalletUnlimited,
            SettingId::WalletDailyCeilingMicros
        ]
    );
    let prices = sec("trust.prices")?;
    assert_eq!(
        prices.rows.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![SettingId::PricingAutoRefresh]
    );
    let default_behavior = sec("default_models.behavior")?;
    assert_eq!(
        default_behavior.title_key,
        "settings.prefs.behavior_heading"
    );
    assert_eq!(
        default_behavior
            .rows
            .iter()
            .map(|r| r.id)
            .collect::<Vec<_>>(),
        vec![SettingId::ReasoningEffort]
    );
    Ok(())
}

#[test]
fn theme_choices_cover_all_normalized_ids() -> Result<(), Box<dyn std::error::Error>> {
    let expected = ["system", "day", "night"];
    for raw in expected {
        let mut s = AppSettings::default();
        raw.clone_into(&mut s.theme);
        let proj = project_settings(&s, &UiPrefsRecord::default());
        let theme_row = proj
            .sections
            .iter()
            .flat_map(|sec| sec.rows.iter())
            .find(|r| r.id == SettingId::Theme)
            .ok_or("missing Theme row")?;
        let ControlSpec::SegmentedChoice {
            value,
            choices,
            presentation,
        } = &theme_row.control
        else {
            return Err("Theme row must be SegmentedChoice".into());
        };
        assert_eq!(*presentation, ChoicePresentation::Segmented);
        assert_eq!(value, normalize_theme_id(raw));
        let values: Vec<&str> = choices.iter().map(|c| c.value.as_str()).collect();
        assert_eq!(values, expected);
    }
    Ok(())
}

#[test]
fn ui_prefs_from_json_uses_canonical_fields_preserves_unknown_keys() {
    let raw = r##"{
        "chatDensity": "compact",
        "sidebarTab": "assistant",
        "codeSyntaxThemeLight": "sepia_warm",
        "codeSyntaxThemeDark": "espresso_amber",
        "quickEntryShortcut": "Ctrl+Alt+Space",
        "customTheme": { "bgCanvas": "#112233" }
    }"##;
    let parsed = UiPrefsRecord::from_json(Some(raw));
    assert_eq!(parsed.chat_density, "compact");
    assert_eq!(parsed.sidebar_tab.as_deref(), Some("assistant"));
    assert!(!parsed.extra.contains_key("sidebarTab"));
    assert_eq!(parsed.code_syntax_theme_light, "sepia_warm");
    assert_eq!(parsed.code_syntax_theme_dark, "espresso_amber");
    assert_eq!(
        parsed
            .extra
            .get("quickEntryShortcut")
            .and_then(|v| v.as_str()),
        Some("Ctrl+Alt+Space")
    );
    assert!(!parsed.extra.contains_key("customTheme"));
    assert_eq!(
        parsed.custom_theme,
        Some(CustomThemeOverrides {
            bg_canvas: Some("#112233".to_owned()),
            ..CustomThemeOverrides::default()
        })
    );
    let empty_tab = UiPrefsRecord {
        sidebar_tab: Some(String::new()),
        ..UiPrefsRecord::default()
    };
    assert!(!empty_tab.to_json_string().contains("\"sidebarTab\""));
    assert!(
        !UiPrefsRecord::default()
            .to_json_string()
            .contains("\"sidebarTab\"")
    );
    assert!(
        parsed
            .to_json_string()
            .contains(r#""sidebarTab":"assistant""#)
    );

    let fallback = UiPrefsRecord::from_json(Some(r#"{"showUserTimestamp": true}"#));
    assert_eq!(fallback.chat_density, "balanced");
    assert_eq!(normalize_theme_id("system"), "system");
    assert_eq!(normalize_theme_id("night"), "night");
    assert_eq!(normalize_theme_id("sepia"), "day");
    assert_eq!(normalize_theme_id("pure_black"), "night");
    assert_eq!(normalize_theme_id("unknown_theme"), "day");
}

#[test]
fn custom_theme_overrides_json_binary_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let default_theme = CustomThemeOverrides::default();
    assert!(default_theme.is_empty());
    assert!(default_theme.is_default());

    let no_contrast_only = CustomThemeOverrides {
        auto_contrast: false,
        ..CustomThemeOverrides::default()
    };
    assert!(no_contrast_only.is_empty());
    assert!(!no_contrast_only.is_default());

    let default_prefs = UiPrefsRecord {
        custom_theme: Some(default_theme),
        ..UiPrefsRecord::default()
    };
    assert!(!default_prefs.to_json_string().contains("\"customTheme\""));

    let mut s = AppSettings::default();
    let mut u = UiPrefsRecord::default();
    apply_setting_mutation_in_memory(
        &mut s,
        &mut u,
        &SettingMutation {
            id: SettingId::CustomThemeJson,
            value: SettingValue::Text(
                r##"{"bgCanvas":"1a2b3c","accentBrass":"#c49a38","autoContrast":false}"##
                    .to_owned(),
            ),
        },
    )?;
    assert!(!u.extra.contains_key("customTheme"));
    let expected = CustomThemeOverrides {
        bg_canvas: Some("#1A2B3C".to_owned()),
        accent_brass: Some("#C49A38".to_owned()),
        auto_contrast: false,
        ..CustomThemeOverrides::default()
    };
    assert_eq!(u.custom_theme, Some(expected.clone()));

    let res = SettingMutationResult {
        settings: s.clone(),
        ui_prefs_json: u.to_json_string(),
        projection: project_settings(&s, &u),
    };
    let wire = encode_setting_mutation_result(&res)?;
    let decoded = decode_setting_mutation_result(&wire)?;
    let decoded_prefs = UiPrefsRecord::from_json(Some(&decoded.ui_prefs_json));
    assert_eq!(decoded_prefs.custom_theme, Some(expected));
    assert!(!decoded_prefs.extra.contains_key("customTheme"));
    Ok(())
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

fn slash_verb_parity_cases() -> [(&'static str, SettingMutation); 7] {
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
fn reasoning_effort_uses_localized_keys_locale_keeps_autonyms()
-> Result<(), Box<dyn std::error::Error>> {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let find_choices = |id: SettingId| {
        proj.sections
            .iter()
            .flat_map(|s| s.rows.iter())
            .find(|r| r.id == id)
            .and_then(|r| match &r.control {
                ControlSpec::SegmentedChoice { choices, .. } => Some(choices.as_slice()),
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

    let locale_row = proj
        .sections
        .iter()
        .flat_map(|s| s.rows.iter())
        .find(|r| r.id == SettingId::Locale)
        .ok_or("locale row")?;
    let ControlSpec::SegmentedChoice {
        choices: locale_choices,
        presentation,
        ..
    } = &locale_row.control
    else {
        return Err("locale control must be SegmentedChoice".into());
    };
    assert_eq!(*presentation, ChoicePresentation::SearchableDropdown);
    let autonyms: Vec<Option<&str>> = locale_choices
        .iter()
        .map(|c| c.literal_label.as_deref())
        .collect();
    assert_eq!(
        autonyms,
        vec![Some("English"), Some("Tiếng Việt"), Some("العربية")]
    );
    assert!(
        locale_choices
            .iter()
            .all(|c| !c.search_terms.is_empty() && c.search_terms.contains(&c.value)),
        "locale choices must project searchable terms including locale code"
    );
    for id in [SettingId::AccentPreset, SettingId::ReasoningEffort] {
        let row = proj
            .sections
            .iter()
            .flat_map(|s| s.rows.iter())
            .find(|r| r.id == id)
            .ok_or("expected extensible setting row")?;
        let ControlSpec::SegmentedChoice { presentation, .. } = &row.control else {
            return Err("extensible setting must be SegmentedChoice".into());
        };
        assert_eq!(*presentation, ChoicePresentation::SearchableDropdown);
    }
    Ok(())
}

#[test]
fn unknown_settings_keys_deserialize_cleanly_without_ui_projection()
-> Result<(), Box<dyn std::error::Error>> {
    let settings: AppSettings = serde_json::from_str(r#"{"layout_mode":"open_folio"}"#)?;
    assert_eq!(settings, AppSettings::default());

    let legacy_id: SettingId = serde_json::from_str(r#""layout_mode""#)?;
    assert_eq!(legacy_id, SettingId::Unknown);

    assert!(parse_slash_setting("/layout document").is_none());

    let proj = project_settings(&settings, &UiPrefsRecord::default());
    let has_layout_row = proj
        .sections
        .iter()
        .flat_map(|sec| sec.rows.iter())
        .any(|row| row.anchor_key == "appearance.layout");
    assert!(
        !has_layout_row,
        "unknown settings keys must not project into UI rows"
    );
    Ok(())
}

#[test]
fn projected_choices_ota_slugs_roundtrip() -> Result<(), Box<dyn std::error::Error>> {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let mut choice_count = 0usize;
    for section in &proj.sections {
        for row in &section.rows {
            if let ControlSpec::SegmentedChoice { choices, .. } = &row.control {
                for opt in choices {
                    let (mut s, mut u) = (AppSettings::default(), UiPrefsRecord::default());
                    let mutation = SettingMutation {
                        id: row.id,
                        value: SettingValue::Text(opt.value.clone()),
                    };
                    apply_setting_mutation_in_memory(&mut s, &mut u, &mutation)?;
                    choice_count += 1;
                }
            }
        }
    }
    assert!(choice_count > 0);

    let (mut s, mut u) = (AppSettings::default(), UiPrefsRecord::default());
    apply_setting_mutation_in_memory(
        &mut s,
        &mut u,
        &SettingMutation {
            id: SettingId::AccentPreset,
            value: SettingValue::Text("preset".to_owned()),
        },
    )?;
    for deleted in ["forest", "indigo"] {
        let res = apply_setting_mutation_in_memory(
            &mut s,
            &mut u,
            &SettingMutation {
                id: SettingId::AccentPreset,
                value: SettingValue::Text(deleted.to_owned()),
            },
        );
        assert!(res.is_err(), "deleted accent `{deleted}` must be rejected");
    }

    for valid_feed in [
        "",
        "baros4294/bistre",
        "https://github.com/baros4294/bistre/releases/latest",
        "https://example.com/custom/manifest.json",
    ] {
        apply_setting_mutation_in_memory(
            &mut s,
            &mut u,
            &SettingMutation {
                id: SettingId::OtaFeedUrl,
                value: SettingValue::Text(valid_feed.to_owned()),
            },
        )?;
        assert_eq!(s.ota_feed_url, valid_feed);
    }
    for bad_feed in [
        "http://insecure.test",
        "not a url",
        "owner/repo/extra",
        "https://",
    ] {
        let res = apply_setting_mutation_in_memory(
            &mut s,
            &mut u,
            &SettingMutation {
                id: SettingId::OtaFeedUrl,
                value: SettingValue::Text(bad_feed.to_owned()),
            },
        );
        assert!(
            res.is_err(),
            "invalid OTA feed `{bad_feed}` must be rejected"
        );
    }
    Ok(())
}

#[test]
fn slider_unit_keys_use_plain_unit_suffix_not_interpolation() {
    let proj = project_settings(&AppSettings::default(), &UiPrefsRecord::default());
    let mut saw_px = 0usize;
    for sec in &proj.sections {
        for row in &sec.rows {
            if let ControlSpec::Slider {
                unit_key: Some(key),
                ..
            } = &row.control
            {
                assert_ne!(
                    key, "settings.appearance.pixels",
                    "slider {:?} must use plain unit key, not interpolation template",
                    row.id
                );
                if key == "settings.appearance.px_unit" {
                    saw_px += 1;
                }
            }
        }
    }
    assert_eq!(saw_px, 2);
}

#[test]
fn clock_format_projection_mutations_slash_verb() -> Result<(), Box<dyn std::error::Error>> {
    let defaults = AppSettings::default();
    assert_eq!(defaults.clock_format, "24h");
    let from_empty: AppSettings = serde_json::from_str("{}")?;
    assert_eq!(from_empty.clock_format, "24h");

    let proj = project_settings(&defaults, &UiPrefsRecord::default());
    let row = proj
        .sections
        .iter()
        .find(|sec| sec.id == "general.language")
        .and_then(|sec| sec.rows.iter().find(|r| r.id == SettingId::ClockFormat))
        .ok_or("missing ClockFormat row in general.language")?;
    assert_eq!(row.anchor_key, "appearance.clock_format");
    assert_eq!(row.slash_verb.as_deref(), Some("/clock-format"));
    assert!(row.description_key.is_none());
    let ControlSpec::SegmentedChoice {
        value,
        choices,
        presentation,
    } = &row.control
    else {
        return Err("ClockFormat row must be SegmentedChoice".into());
    };
    assert_eq!(value, "24h");
    assert_eq!(*presentation, ChoicePresentation::Segmented);
    let choice_vals: Vec<&str> = choices.iter().map(|c| c.value.as_str()).collect();
    assert_eq!(choice_vals, vec!["24h", "12h", "system"]);

    let (mut s, mut u) = (AppSettings::default(), UiPrefsRecord::default());
    for valid in ["12h", "system", "24h"] {
        let parsed =
            parse_slash_setting(&format!("/clock-format {valid}")).ok_or("known verb")??;
        assert_eq!(
            parsed,
            SettingMutation {
                id: SettingId::ClockFormat,
                value: SettingValue::Text(valid.to_owned()),
            }
        );
        apply_setting_mutation_in_memory(&mut s, &mut u, &parsed)?;
        assert_eq!(s.clock_format, valid);
    }

    for invalid_val in ["", "24", "12", "iso", "military"] {
        let before = s.clock_format.clone();
        let res = apply_setting_mutation_in_memory(
            &mut s,
            &mut u,
            &SettingMutation {
                id: SettingId::ClockFormat,
                value: SettingValue::Text(invalid_val.to_owned()),
            },
        );
        assert!(
            res.is_err(),
            "invalid clock_format `{invalid_val}` must fail"
        );
        assert_eq!(s.clock_format, before);
    }
    Ok(())
}

#[test]
fn projection_clamps_sliders_reflects_enter_hint_motion_platform()
-> Result<(), Box<dyn std::error::Error>> {
    let settings = AppSettings {
        send_on_enter: false,
        reduce_motion_override: true,
        font_size_px: 99,
        line_height_bps: 1_000,
        reading_width_px: 5_000,
        ..AppSettings::default()
    };
    let proj = project_settings(&settings, &UiPrefsRecord::default());
    let find_row = |id: SettingId| {
        proj.sections
            .iter()
            .flat_map(|sec| sec.rows.iter())
            .find(|r| r.id == id)
            .ok_or_else(|| format!("missing row {id:?}"))
    };

    assert_eq!(
        find_row(SettingId::SendOnEnter)?.description_key.as_deref(),
        Some("settings.appearance.enter_sends_off")
    );
    assert!(matches!(
        &find_row(SettingId::ReduceMotionOverride)?.control,
        ControlSpec::SegmentedChoice { value, .. } if value == "reduced"
    ));
    assert!(matches!(
        &find_row(SettingId::FontSizePx)?.control,
        ControlSpec::Slider { value: 28, .. }
    ));
    assert!(matches!(
        &find_row(SettingId::LineHeightBps)?.control,
        ControlSpec::Slider { value: 13_000, .. }
    ));
    assert!(matches!(
        &find_row(SettingId::ReadingWidthPx)?.control,
        ControlSpec::Slider { value: 1120, .. }
    ));
    for notify_id in [
        SettingId::DesktopNotifyOnComplete,
        SettingId::DesktopNotifyOnApproval,
        SettingId::DesktopNotifyOnFailure,
        SettingId::DesktopNotifySound,
    ] {
        let row = find_row(notify_id)?;
        assert_eq!(row.section_id, "general.notifications");
        assert_eq!(
            row.platform,
            crate::SettingPlatform::All,
            "notification setting {notify_id:?} must project on both desktop and Android"
        );
    }
    for desktop_id in [SettingId::RunOnStartup, SettingId::SystemTrayEnabled] {
        let row = find_row(desktop_id)?;
        assert_eq!(row.section_id, "general.desktop");
        assert_eq!(
            row.platform,
            crate::SettingPlatform::Desktop,
            "desktop-only setting {desktop_id:?} must not project on Android"
        );
    }
    Ok(())
}

#[test]
fn app_settings_deserialization_ignores_removed_auto_compact_field()
-> Result<(), Box<dyn std::error::Error>> {
    let parsed: AppSettings = serde_json::from_str(r#"{"auto_compact_at_percent": 85}"#)?;
    assert_eq!(parsed, AppSettings::default());
    Ok(())
}
