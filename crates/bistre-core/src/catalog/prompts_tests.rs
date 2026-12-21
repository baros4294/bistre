use bistre_protocol::{DiagnosticKey, PromptScope, PromptTemplateRecord};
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
    assert!(initial.len() >= 6);

    let saved = engine
        .save_prompt_template(PromptTemplateRecord {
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
        })
        .await?;
    assert_eq!(saved.title, "API Review");
    assert_eq!(saved.tags, vec!["coding", "review"]);

    let Err(empty_err) = engine
        .save_prompt_template(PromptTemplateRecord {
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
        })
        .await
    else {
        return Err("empty title must fail".into());
    };
    assert_eq!(empty_err.key, DiagnosticKey::InvalidInput);

    let exported = engine.export_prompt_templates_json().await?;
    assert!(exported.contains("API Review"));
    assert!(!exported.contains("builtin_code_review"));

    let dir2 = tempdir()?;
    let engine2 = InProcessEngine::open(dir2.path(), None)?;
    let imported = engine2.import_prompt_templates_json(exported).await?;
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
