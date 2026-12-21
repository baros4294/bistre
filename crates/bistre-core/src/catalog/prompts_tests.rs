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
    assert!(initial.len() >= 6);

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
