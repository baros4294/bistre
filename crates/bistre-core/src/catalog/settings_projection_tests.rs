use std::sync::Arc;

use bistre_protocol::{KV_UI_PREFS_KEY, SettingId, SettingMutation, SettingValue, TrustPreset};

use crate::InProcessEngine;

fn open_test_engine() -> (tempfile::TempDir, Arc<InProcessEngine>) {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let engine = InProcessEngine::open(dir.path(), None).expect("open engine");
    (dir, engine)
}

#[tokio::test]
async fn projection_mutation_roundtrip_persists_stores() {
    let (_dir, engine) = open_test_engine();
    let proj = engine.get_settings_projection().await.expect("projection");
    assert!(!proj.sections.is_empty());

    let res = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(20),
        })
        .await
        .expect("font size mutation");
    assert_eq!(res.settings.font_size_px, 20);

    let res2 = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::ChatDensity,
            value: SettingValue::Text("compact".to_owned()),
        })
        .await
        .expect("density mutation");
    assert!(res2.ui_prefs_json.contains("\"chatDensity\":\"compact\""));

    let reloaded = engine.storage.load_settings().expect("reload settings");
    assert_eq!(reloaded.font_size_px, 20);
}

#[tokio::test]
async fn invalid_mutation_fails_closed_preserves_storage() {
    let (_dir, engine) = open_test_engine();
    let before = engine.storage.load_settings().expect("before");

    let err = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::FontSizePx,
            value: SettingValue::Int(999),
        })
        .await;
    assert!(err.is_err());

    let after = engine.storage.load_settings().expect("after");
    assert_eq!(before, after);
}

#[tokio::test]
async fn legacy_ui_prefs_migrate_on_projection() {
    let (_dir, engine) = open_test_engine();
    engine
        .storage
        .set_kv_meta(
            KV_UI_PREFS_KEY.to_owned(),
            r#"{"showThinkingCards":false,"quickEntryShortcut":"Ctrl+Shift+B"}"#.to_owned(),
        )
        .expect("seed legacy ui prefs");

    let proj = engine.get_settings_projection().await.expect("projection");
    let density_row = proj
        .sections
        .iter()
        .flat_map(|s| &s.rows)
        .find(|r| r.id == SettingId::ChatDensity)
        .expect("density row");
    match &density_row.control {
        bistre_protocol::ControlSpec::SegmentedChoice { value, .. } => {
            assert_eq!(value, "compact");
        }
        other => panic!("unexpected control: {other:?}"),
    }

    let res = engine
        .apply_setting_mutation(SettingMutation {
            id: SettingId::SendOnEnter,
            value: SettingValue::Bool(false),
        })
        .await
        .expect("mutate send on enter");
    assert!(
        res.ui_prefs_json
            .contains("\"quickEntryShortcut\":\"Ctrl+Shift+B\"")
    );
}

#[tokio::test]
async fn slash_setting_matches_ui_mutation() {
    let (_dir_a, engine_a) = open_test_engine();
    let (_dir_b, engine_b) = open_test_engine();

    let slash_res = engine_a
        .apply_slash_setting("/trust strict".to_owned())
        .await
        .expect("slash ok")
        .expect("matched verb");
    let ui_res = engine_b
        .apply_setting_mutation(SettingMutation {
            id: SettingId::TrustPreset,
            value: SettingValue::Text("strict".to_owned()),
        })
        .await
        .expect("ui ok");

    assert_eq!(slash_res.settings, ui_res.settings);
    assert_eq!(slash_res.settings.trust_preset, TrustPreset::Strict);
    assert_eq!(slash_res.projection, ui_res.projection);

    let ignored = engine_a
        .apply_slash_setting("/compact keep decisions".to_owned())
        .await
        .expect("non-setting verb");
    assert!(ignored.is_none());
}
