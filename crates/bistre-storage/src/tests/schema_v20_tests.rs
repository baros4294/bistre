//! Tests for Schema v20 (`prompt_templates` table, `prompt_presets_json` migration,
//! one-time built-in starter seeding, integrity checks, and prompt repository CRUD).

use bistre_protocol::{AppSettings, DiagnosticKey, PromptScope, PromptTemplateRecord};
use tempfile::tempdir;

use crate::durability::{open_writer_connection, verify_db_integrity};
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn v19_to_v20_migrates_prompt_presets_and_seeds_builtins_once() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v19.sqlite");

    // Create a DB, store legacy prompt_presets_json in AppSettings, then rewind to v19
    // and drop prompt_templates + seed marker to simulate an authentic v19 database.
    {
        let storage = StorageHandle::open(&db_path)?;
        let settings = AppSettings {
            prompt_presets_json: r#"[{"name":"Code Reviewer","text":"You are a strict Rust reviewer."},{"name":"Concise Tutor","text":"Explain with short examples."}]"#.to_owned(),
            ..AppSettings::default()
        };
        storage.save_settings(settings)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "DROP TABLE IF EXISTS prompt_templates;
             DELETE FROM kv_meta WHERE key = 'prompts_builtin_seeded_v1';",
        )?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }

    let upgraded = StorageHandle::open(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    assert!(
        std::fs::metadata(dir.path().join(format!(
            "upgrade_v19.sqlite.pre-v{CURRENT_SCHEMA_VERSION}.bak"
        )))
        .is_ok()
    );

    let reader = upgraded.open_reader()?;
    verify_db_integrity(&reader, &db_path)?;
    drop(reader);

    let system_prompts = upgraded.list_prompt_templates(Some(PromptScope::System), false)?;
    assert_eq!(system_prompts.len(), 2);
    assert!(system_prompts.iter().any(|p| p.title == "Code Reviewer"
        && p.body == "You are a strict Rust reviewer."
        && !p.is_builtin));
    assert!(system_prompts.iter().any(|p| p.title == "Concise Tutor"
        && p.body == "Explain with short examples."
        && !p.is_builtin));

    let user_prompts = upgraded.list_prompt_templates(Some(PromptScope::User), false)?;
    assert!(user_prompts.len() >= 6);
    assert!(user_prompts.iter().all(|p| p.is_builtin && !p.is_hidden));
    upgraded.shutdown()?;
    Ok(())
}

#[test]
fn prompt_templates_crud_hide_usage_and_import_batch() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("prompts_crud.sqlite");
    let storage = StorageHandle::open_test_ephemeral(&db_path)?;

    let created = storage.save_prompt_template(PromptTemplateRecord {
        id: String::new(),
        title: "Release notes".to_owned(),
        body: "Summarize {{changes}} for {{audience|users}}.".to_owned(),
        tags: vec!["writing".to_owned(), "release".to_owned()],
        scope: PromptScope::User,
        is_builtin: false,
        is_hidden: false,
        usage_count: 0,
        created_at_ms: 0,
        updated_at_ms: 0,
    })?;
    assert_ne!(created.id, "");
    assert_eq!(created.tags, vec!["writing", "release"]);

    storage.increment_prompt_template_usage(created.id.clone())?;
    let listed = storage.list_prompt_templates(Some(PromptScope::User), false)?;
    let found = listed
        .iter()
        .find(|p| p.id == created.id)
        .ok_or("saved prompt missing")?;
    assert_eq!(found.usage_count, 1);

    // Built-in prompts cannot be deleted directly, but can be hidden and unhidden.
    let builtin_id = listed
        .iter()
        .find(|p| p.is_builtin)
        .map(|p| p.id.clone())
        .ok_or("missing builtin starter")?;
    let Err(del_err) = storage.delete_prompt_template(builtin_id.clone()) else {
        return Err("builtin delete must fail".into());
    };
    assert_eq!(del_err.key, DiagnosticKey::InvalidInput);

    let hidden = storage.set_prompt_template_hidden(builtin_id.clone(), true)?;
    assert!(hidden.is_hidden);
    let visible = storage.list_prompt_templates(Some(PromptScope::User), false)?;
    assert!(!visible.iter().any(|p| p.id == builtin_id));
    let with_hidden = storage.list_prompt_templates(Some(PromptScope::User), true)?;
    assert!(
        with_hidden
            .iter()
            .any(|p| p.id == builtin_id && p.is_hidden)
    );

    // Custom prompts can be deleted cleanly.
    storage.delete_prompt_template(created.id.clone())?;
    let after_delete = storage.list_prompt_templates(Some(PromptScope::User), true)?;
    assert!(!after_delete.iter().any(|p| p.id == created.id));

    // Batch import inserts custom prompts without corrupting built-ins.
    let imported = storage.import_prompt_templates_batch(vec![PromptTemplateRecord {
        id: builtin_id.clone(),
        title: "Imported copy".to_owned(),
        body: "Hello {{name}}".to_owned(),
        tags: vec!["imported".to_owned()],
        scope: PromptScope::User,
        is_builtin: false,
        is_hidden: false,
        usage_count: 0,
        created_at_ms: 0,
        updated_at_ms: 0,
    }])?;
    assert_eq!(imported, 1);
    let after_import = storage.list_prompt_templates(Some(PromptScope::User), true)?;
    assert!(
        after_import
            .iter()
            .any(|p| p.title == "Imported copy" && p.id != builtin_id)
    );
    storage.shutdown()?;
    Ok(())
}
