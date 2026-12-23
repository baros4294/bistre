use super::*;
use crate::tools::classify_tool_risk;
use bistre_protocol::ToolRiskTier;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn write_test_file(path: &Path, body: &str) -> TestResult {
    bistre_protocol::atomic_write_bytes_private(path, body.as_bytes())?;
    Ok(())
}

fn write_skill_fixture(dir: &Path, name: &str, resource_rel: &str, body: &str) -> TestResult {
    std::fs::create_dir_all(dir)?;
    write_test_file(
        &dir.join("SKILL.md"),
        &format!("---\nname: {name}\ndescription: test skill\n---\nInstructions.\n"),
    )?;
    let res_path = dir.join(resource_rel);
    if let Some(parent) = res_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    write_test_file(&res_path, body)?;
    Ok(())
}

#[test]
fn skill_resource_reads_valid_app_and_workspace_skills() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let ws = tmp.path().join("ws");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("skills.sqlite"))?;
    write_skill_fixture(
        &data_dir.join("skills").join("code-review"),
        "Code Review",
        "refs/checklist.md",
        "app-resource-ok",
    )?;
    write_skill_fixture(
        &ws.join(".agents").join("skills").join("rust-lint"),
        "rust_lint",
        "notes.txt",
        "ws-resource-ok",
    )?;

    let app_out = dispatch_skill_resource(
        &storage,
        &data_dir,
        std::slice::from_ref(&ws),
        &json!({"slug": "app:code-review", "rel_path": "refs/checklist.md"}),
    )?;
    assert!(app_out.ok);
    assert_eq!(app_out.output_text, "app-resource-ok");

    let ws_out = dispatch_skill_resource(
        &storage,
        &data_dir,
        std::slice::from_ref(&ws),
        &json!({"slug": "ws0:rust-lint", "rel_path": "notes.txt"}),
    )?;
    assert!(ws_out.ok);
    assert_eq!(ws_out.output_text, "ws-resource-ok");
    Ok(())
}

#[test]
fn skill_resource_reads_app_skill_with_non_canonical_data_dir() -> TestResult {
    let tmp = tempdir()?;
    let real_data = tmp.path().join("data");
    std::fs::create_dir_all(tmp.path().join("alias"))?;
    let non_canon_data = tmp.path().join("alias").join("..").join("data");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("noncanon.sqlite"))?;
    write_skill_fixture(
        &real_data.join("skills").join("code-review"),
        "Code Review",
        "refs/checklist.md",
        "non-canon-ok",
    )?;

    let out = dispatch_skill_resource(
        &storage,
        &non_canon_data,
        &[],
        &json!({"slug": "app:code-review", "rel_path": "refs/checklist.md"}),
    )?;
    assert!(out.ok);
    assert_eq!(out.output_text, "non-canon-ok");
    Ok(())
}

#[test]
fn skill_resource_rejects_traversal_absolute_and_windows_slugs() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let outside = tmp.path().join("outside");
    let ws = tmp.path().join("ws");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("reject.sqlite"))?;
    std::fs::create_dir_all(data_dir.join("skills").join("unlisted-dir"))?;
    std::fs::create_dir_all(outside.join(".aws"))?;
    std::fs::create_dir_all(ws.join(".agents").join("skills"))?;
    write_test_file(&outside.join("canary.txt"), "CANARY_OUTSIDE")?;
    write_test_file(&data_dir.join("data_dir_canary.txt"), "CANARY_DATA")?;
    write_test_file(&outside.join(".aws").join("config"), "CANARY_AWS")?;
    write_test_file(
        &data_dir.join("skills").join("unlisted-dir").join("a.txt"),
        "UNLISTED",
    )?;

    let cases = [
        (format!("app:{}", outside.display()), "canary.txt"),
        ("app:..".to_owned(), "data_dir_canary.txt"),
        ("app:../..".to_owned(), "canary.txt"),
        (format!("app:{}/.aws", outside.display()), "config"),
        (format!("ws0:{}", outside.display()), "canary.txt"),
        ("ws0:../../..".to_owned(), "canary.txt"),
        ("app:C:\\Windows".to_owned(), "win.ini"),
        ("app:\\\\server\\share".to_owned(), "file.txt"),
        ("app:foo/bar".to_owned(), "a.txt"),
        ("app:foo\\bar".to_owned(), "a.txt"),
        ("app:unlisted-dir".to_owned(), "a.txt"),
    ];
    for (slug, rel_path) in cases {
        let Err(err) = dispatch_skill_resource(
            &storage,
            &data_dir,
            std::slice::from_ref(&ws),
            &json!({"slug": slug, "rel_path": rel_path}),
        ) else {
            return Err(format!("malicious or unlisted slug was accepted: {slug}").into());
        };
        assert!(matches!(
            err.key,
            DiagnosticKey::StorageNotFound | DiagnosticKey::ToolPathDenied
        ));
    }
    Ok(())
}

#[cfg(unix)]
#[test]
fn skill_resource_rejects_symlinked_skill_directories() -> TestResult {
    use std::os::unix::fs::symlink;

    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let ws = tmp.path().join("ws");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("symlink.sqlite"))?;
    let external = tmp.path().join("external-skill");
    write_skill_fixture(&external, "linked-skill", "secret.txt", "CANARY_SYMLINK")?;

    std::fs::create_dir_all(data_dir.join("skills"))?;
    std::fs::create_dir_all(ws.join(".agents").join("skills"))?;
    symlink(&external, data_dir.join("skills").join("linked-skill"))?;
    symlink(
        &external,
        ws.join(".agents").join("skills").join("linked-skill"),
    )?;

    let Err(app_err) = dispatch_skill_resource(
        &storage,
        &data_dir,
        std::slice::from_ref(&ws),
        &json!({"slug": "app:linked-skill", "rel_path": "secret.txt"}),
    ) else {
        return Err("symlinked app skill directory was accepted".into());
    };
    assert!(matches!(
        app_err.key,
        DiagnosticKey::StorageNotFound | DiagnosticKey::ToolPathDenied
    ));

    let Err(ws_err) = dispatch_skill_resource(
        &storage,
        &data_dir,
        std::slice::from_ref(&ws),
        &json!({"slug": "ws0:linked-skill", "rel_path": "secret.txt"}),
    ) else {
        return Err("symlinked workspace skill directory was accepted".into());
    };
    assert!(matches!(
        ws_err.key,
        DiagnosticKey::StorageNotFound | DiagnosticKey::ToolPathDenied
    ));
    Ok(())
}

#[test]
fn classify_tool_risk_checks_skill_resource_slug_and_rel_path() {
    assert_eq!(
        classify_tool_risk(
            "skill_resource",
            &json!({"slug": "app:code-review", "rel_path": "refs/guide.md"})
        ),
        ToolRiskTier::Tier0ReadOnly
    );
    assert_eq!(
        classify_tool_risk(
            "skill_resource",
            &json!({"slug": "ws0:rust-lint", "rel_path": "notes.txt"})
        ),
        ToolRiskTier::Tier0ReadOnly
    );
    for args in [
        json!({"slug": "app:/tmp/outside", "rel_path": "canary.txt"}),
        json!({"slug": "app:..", "rel_path": "data_dir_canary.txt"}),
        json!({"slug": "app:/tmp/outside/.aws", "rel_path": "config"}),
        json!({"slug": "ws0:../../..", "rel_path": "canary.txt"}),
        json!({"slug": "app:C:\\Windows", "rel_path": "win.ini"}),
        json!({"slug": "app:code-review", "rel_path": ".env"}),
        json!({"slug": "app:code-review", "rel_path": "../other/secret.txt"}),
    ] {
        assert_eq!(
            classify_tool_risk("skill_resource", &args),
            ToolRiskTier::Tier3Blocked,
            "expected Tier3Blocked for {args}"
        );
    }
}
