use bistre_protocol::{
    DiagnosticKey, PromptLibraryCommand as Cmd, PromptLibraryResult as Res, PromptScope,
    PromptTemplateRecord,
};
use tempfile::tempdir;

use crate::InProcessEngine;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test]
async fn prompt_library_validation_crud_and_json_roundtrip() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;

    let initial = engine
        .list_prompt_templates(Some(PromptScope::User), false)
        .await?;
    assert_eq!(initial, []);

    let Res::Saved { prompt: saved } = engine
        .prompt_library_command(Cmd::Save {
            prompt: PromptTemplateRecord {
                id: String::new(),
                title: "  API Review  ".to_owned(),
                body: "Review {{endpoint}} for {{focus|security}}.".to_owned(),
                tags: vec![
                    " Coding ".to_owned(),
                    "coding".to_owned(),
                    "Review".to_owned(),
                    String::new(),
                ],
                scope: PromptScope::User,
                is_builtin: false,
                is_hidden: false,
                usage_count: 0,
                created_at_ms: 0,
                updated_at_ms: 0,
            },
        })
        .await?
    else {
        return Err("expected Saved result".into());
    };
    assert_eq!(saved.title, "API Review");
    assert_eq!(saved.tags, vec!["coding", "review"]);

    let Err(empty_err) = engine
        .prompt_library_command(Cmd::Save {
            prompt: PromptTemplateRecord {
                id: String::new(),
                title: "   ".to_owned(),
                body: "valid".to_owned(),
                tags: Vec::new(),
                scope: PromptScope::User,
                is_builtin: false,
                is_hidden: false,
                usage_count: 0,
                created_at_ms: 0,
                updated_at_ms: 0,
            },
        })
        .await
    else {
        return Err("empty title must fail".into());
    };
    assert_eq!(empty_err.key, DiagnosticKey::InvalidInput);

    let Res::Exported { json: exported } = engine.prompt_library_command(Cmd::ExportJson).await?
    else {
        return Err("expected Exported result".into());
    };
    assert!(exported.contains("API Review"));
    assert!(!exported.contains("builtin_code_review"));

    let dir2 = tempdir()?;
    let engine2 = InProcessEngine::open(dir2.path(), None)?;
    let Res::Imported { count: imported } = engine2
        .prompt_library_command(Cmd::ImportJson { raw_json: exported })
        .await?
    else {
        return Err("expected Imported result".into());
    };
    assert_eq!(imported, 1);
    let listed2 = engine2
        .list_prompt_templates(Some(PromptScope::User), false)
        .await?;
    assert!(
        listed2
            .iter()
            .any(|p| p.title == "API Review" && p.tags == vec!["coding", "review"])
    );

    engine.shutdown().await?;
    engine2.shutdown().await?;
    Ok(())
}

fn test_prompt(id: &str, title: &str, body: &str) -> PromptTemplateRecord {
    PromptTemplateRecord {
        id: id.to_owned(),
        title: title.to_owned(),
        body: body.to_owned(),
        tags: Vec::new(),
        scope: PromptScope::User,
        is_builtin: false,
        is_hidden: false,
        usage_count: 0,
        created_at_ms: 0,
        updated_at_ms: 0,
    }
}

#[tokio::test(flavor = "current_thread")]
async fn prompt_library_enforces_max_templates_and_counts_without_reading_bodies() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let existing = engine.storage.count_prompt_templates()?;
    let to_add = super::MAX_PROMPT_TEMPLATES.saturating_sub(existing);
    let large_body = "x".repeat(8_192);
    let batch: Vec<PromptTemplateRecord> = (0..to_add)
        .map(|i| {
            test_prompt(
                &format!("custom-cap-{i}"),
                &format!("Template {i}"),
                &large_body,
            )
        })
        .collect();
    let imported = engine.storage.import_prompt_templates_batch(batch)?;
    assert_eq!(usize::try_from(imported)?, to_add);
    assert_eq!(
        engine.storage.count_prompt_templates()?,
        super::MAX_PROMPT_TEMPLATES
    );

    let overflow = test_prompt("", "Overflow", "Should fail at cap");
    let Err(save_err) = engine
        .prompt_library_command(Cmd::Save {
            prompt: overflow.clone(),
        })
        .await
    else {
        return Err("saving beyond MAX_PROMPT_TEMPLATES must fail".into());
    };
    assert_eq!(save_err.key, DiagnosticKey::InvalidInput);

    // Updating an existing prompt at the cap must still succeed.
    let Res::Saved { prompt: updated } = engine
        .prompt_library_command(Cmd::Save {
            prompt: test_prompt("custom-cap-0", "Updated at cap", "Updated body"),
        })
        .await?
    else {
        return Err("updating existing prompt at cap must succeed".into());
    };
    assert_eq!(updated.title, "Updated at cap");

    let import_json = serde_json::to_string(&vec![overflow])?;
    let Err(import_err) = engine
        .prompt_library_command(Cmd::ImportJson {
            raw_json: import_json,
        })
        .await
    else {
        return Err("importing beyond MAX_PROMPT_TEMPLATES must fail".into());
    };
    assert_eq!(import_err.key, DiagnosticKey::InvalidInput);

    let t_count = std::time::Instant::now();
    let count = engine.storage.count_prompt_templates()?;
    let count_elapsed = t_count.elapsed();

    let t_list = std::time::Instant::now();
    let listed = engine.storage.list_prompt_templates(None, true)?;
    let list_elapsed = t_list.elapsed();

    assert_eq!(count, listed.len());
    assert!(
        count_elapsed < list_elapsed,
        "expected count_prompt_templates ({count_elapsed:?}) < full list ({list_elapsed:?}) on 500 templates"
    );
    engine.shutdown().await?;
    Ok(())
}
