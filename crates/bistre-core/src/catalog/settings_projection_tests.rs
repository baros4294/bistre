use std::sync::Arc;

use bistre_protocol::{KV_UI_PREFS_KEY, SettingId, SettingMutation, SettingValue, TrustPreset};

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
async fn legacy_ui_prefs_migrate_on_projection() -> TestResult {
    let (_dir, engine) = open_test_engine()?;
    engine.storage.set_kv_meta(
        KV_UI_PREFS_KEY.to_owned(),
        r#"{"showThinkingCards":false,"quickEntryShortcut":"Ctrl+Shift+B"}"#.to_owned(),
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
async fn slash_setting_matches_ui_mutation() -> TestResult {
    let (_dir_a, engine_a) = open_test_engine()?;
    let (_dir_b, engine_b) = open_test_engine()?;

    let slash_res = engine_a
        .apply_slash_setting("/trust strict".to_owned())
        .await?
        .ok_or("matched verb missing")?;
    let ui_res = engine_b
        .apply_setting_mutation(SettingMutation {
            id: SettingId::TrustPreset,
            value: SettingValue::Text("strict".to_owned()),
        })
        .await?;

    assert_eq!(slash_res.settings, ui_res.settings);
    assert_eq!(slash_res.settings.trust_preset, TrustPreset::Strict);
    assert_eq!(slash_res.projection, ui_res.projection);

    let ignored = engine_a
        .apply_slash_setting("/compact keep decisions".to_owned())
        .await?;
    assert!(ignored.is_none());
    Ok(())
}
