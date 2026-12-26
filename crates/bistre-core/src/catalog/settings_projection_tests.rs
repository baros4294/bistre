use std::sync::Arc;

use bistre_protocol::{KV_UI_PREFS_KEY, SettingId, SettingMutation, SettingValue};

use crate::InProcessEngine;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn open_test_engine()
-> Result<(tempfile::TempDir, Arc<InProcessEngine>), Box<dyn std::error::Error>> {
    let dir = tempfile::TempDir::new()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    Ok((dir, engine))
}

#[tokio::test]
async fn projection_mutation_roundtrip_persists_stores() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    let proj = engine.get_settings_projection().await?;
    assert_ne!(proj.sections.len(), 0);

    let res = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(20),
        })
        .await?;
    assert_eq!(res.settings.font_size_px, 20);

    let res2 = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::ChatDensity,
            value: SettingValue::Text("compact".to_owned()),
        })
        .await?;
    assert!(res2.ui_prefs_json.contains("\"chatDensity\":\"compact\""));

    let reloaded = engine.storage.load_settings()?;
    assert_eq!(reloaded.font_size_px, 20);
    Ok(())
}

#[tokio::test]
async fn invalid_mutation_fails_closed_preserves_storage() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    let before = engine.storage.load_settings()?;

    let err = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(999),
        })
        .await;
    assert!(err.is_err());

    let after = engine.storage.load_settings()?;
    assert_eq!(before, after);
    Ok(())
}

#[tokio::test]
async fn canonical_ui_prefs_project_and_preserve_unknown_keys() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    engine.storage.set_kv_meta(
        KV_UI_PREFS_KEY.to_owned(),
        r#"{"chatDensity":"compact","quickEntryShortcut":"Ctrl+Shift+B"}"#.to_owned(),
    )?;

    let proj = engine.get_settings_projection().await?;
    let density_row = proj
        .sections
        .iter()
        .flat_map(|s| &s.rows)
        .find(|r| r.id == SettingId::ChatDensity)
        .ok_or("density row missing")?;
    let bistre_protocol::ControlSpec::SegmentedChoice { value, .. } = &density_row.control else {
        return Err(format!("unexpected control: {:?}", density_row.control).into());
    };
    assert_eq!(value, "compact");

    let res = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::SendOnEnter,
            value: SettingValue::Bool(false),
        })
        .await?;
    assert!(
        res.ui_prefs_json
            .contains("\"quickEntryShortcut\":\"Ctrl+Shift+B\"")
    );
    Ok(())
}

#[tokio::test]
async fn extended_app_settings_mutations_persist_atomically() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    let cases = [
        (
            SettingId::ProseFontFamily,
            SettingValue::Text("Literata".to_owned()),
        ),
        (
            SettingId::ProseFontPath,
            SettingValue::Text("/fonts/literata.ttf".to_owned()),
        ),
        (
            SettingId::MonoFontFamily,
            SettingValue::Text("JetBrains Mono".to_owned()),
        ),
        (
            SettingId::MonoFontPath,
            SettingValue::Text("/fonts/jbmono.ttf".to_owned()),
        ),
        (SettingId::SidebarOpen, SettingValue::Bool(false)),
        (
            SettingId::ActiveProviderId,
            SettingValue::Text("prov-1".to_owned()),
        ),
        (
            SettingId::ActiveModelId,
            SettingValue::Text("test-chat-model".to_owned()),
        ),
        (
            SettingId::WindowBoundsJson,
            SettingValue::Text(r#"{"w":1200,"h":800}"#.to_owned()),
        ),
        (
            SettingId::CustomShortcutsJson,
            SettingValue::Text(r#"{"new_chat":"Ctrl+N"}"#.to_owned()),
        ),
        (
            SettingId::UserAvatarPath,
            SettingValue::Text("/tmp/avatar.png".to_owned()),
        ),
        (
            SettingId::DisabledThinkingLevels,
            SettingValue::Text(r#"["high","off","high"]"#.to_owned()),
        ),
        (
            SettingId::PromptPresetsJson,
            SettingValue::Text(r#"[{"id":"p1","title":"Review"}]"#.to_owned()),
        ),
    ];
    let mut last_res = None;
    for (id, value) in cases {
        last_res = Some(
            engine
                .apply_setting_mutation(SettingMutation { id, value })
                .await?,
        );
    }
    let res = last_res.ok_or("missing result")?;
    let reloaded = engine.storage.load_settings()?;
    assert_eq!(res.settings, reloaded);
    assert_eq!(reloaded.prose_font_family, "Literata");
    assert_eq!(reloaded.prose_font_path, "/fonts/literata.ttf");
    assert_eq!(reloaded.mono_font_family, "JetBrains Mono");
    assert_eq!(reloaded.mono_font_path, "/fonts/jbmono.ttf");
    assert!(!reloaded.sidebar_open);
    assert_eq!(reloaded.active_provider_id, "prov-1");
    assert_eq!(reloaded.active_model_id, "test-chat-model");
    assert_eq!(reloaded.window_bounds_json, r#"{"w":1200,"h":800}"#);
    assert_eq!(reloaded.custom_shortcuts_json, r#"{"new_chat":"Ctrl+N"}"#);
    assert_eq!(reloaded.user_avatar_path, "/tmp/avatar.png");
    assert_eq!(reloaded.disabled_thinking_levels, vec!["high", "off"]);
    assert_eq!(
        reloaded.prompt_presets_json,
        r#"[{"id":"p1","title":"Review"}]"#
    );
    assert_ne!(res.projection.sections.len(), 0);
    Ok(())
}

#[tokio::test]
async fn extended_ui_pref_mutations_persist_and_fail_closed() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::ShowUserAvatar,
            value: SettingValue::Bool(false),
        })
        .await?;
    engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::CodeSyntaxThemeLight,
            value: SettingValue::Text("github_light".to_owned()),
        })
        .await?;
    engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::CodeSyntaxThemeDark,
            value: SettingValue::Text("slate_dark".to_owned()),
        })
        .await?;
    let custom = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::CustomThemeJson,
            value: SettingValue::Text(
                r##"{"bgCanvas":"#1a2b3c","autoContrast":false}"##.to_owned(),
            ),
        })
        .await?;
    assert!(custom.ui_prefs_json.contains("\"showUserAvatar\":false"));
    assert!(
        custom
            .ui_prefs_json
            .contains("\"codeSyntaxThemeLight\":\"github_light\"")
    );
    assert!(
        custom
            .ui_prefs_json
            .contains("\"codeSyntaxThemeDark\":\"slate_dark\"")
    );
    assert!(custom.ui_prefs_json.contains("\"bgCanvas\":\"#1A2B3C\""));
    assert!(custom.ui_prefs_json.contains("\"autoContrast\":false"));

    for bad in [
        SettingMutation {
            id: SettingId::CodeSyntaxThemeLight,
            value: SettingValue::Text("neon_rainbow".to_owned()),
        },
        SettingMutation {
            id: SettingId::CustomThemeJson,
            value: SettingValue::Text(r#"{"bgCanvas":"not-hex"}"#.to_owned()),
        },
        SettingMutation {
            id: SettingId::CustomThemeJson,
            value: SettingValue::Text(r##"{"unknownToken":"#112233"}"##.to_owned()),
        },
        SettingMutation {
            id: SettingId::WindowBoundsJson,
            value: SettingValue::Text("[1,2,3]".to_owned()),
        },
        SettingMutation {
            id: SettingId::DisabledThinkingLevels,
            value: SettingValue::Text(r#"["bogus"]"#.to_owned()),
        },
    ] {
        assert!(engine.apply_setting_mutation(bad).await.is_err());
    }

    let cleared = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::CustomThemeJson,
            value: SettingValue::Text(r#"{"autoContrast":true}"#.to_owned()),
        })
        .await?;
    assert!(!cleared.ui_prefs_json.contains("\"customTheme\""));
    Ok(())
}
