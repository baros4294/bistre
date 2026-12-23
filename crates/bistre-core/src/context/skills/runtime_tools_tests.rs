use super::*;
use crate::tools::classify_tool_risk;
use bistre_protocol::ToolRiskTier;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn dispatch_skill_resource(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let home = crate::rules::resolve_user_home_dir();
    dispatch_skill_resource_with_home(
        storage,
        data_dir,
        workspace_roots,
        thread_id,
        args,
        home.as_deref(),
    )
}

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
        "t1",
        &json!({"slug": "app:code-review", "rel_path": "refs/checklist.md"}),
    )?;
    assert!(app_out.ok);
    assert_eq!(app_out.output_text, "app-resource-ok");

    let ws_out = dispatch_skill_resource(
        &storage,
        &data_dir,
        std::slice::from_ref(&ws),
        "t1",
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
        "t1",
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
            "t1",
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
        "t1",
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
        "t1",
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

fn assert_path_denied(res: BistreResult<ToolExecutionOutput>, label: &str) -> TestResult {
    let Err(err) = res else {
        return Err(format!("expected ToolPathDenied for {label}").into());
    };
    assert_eq!(
        err.key,
        DiagnosticKey::ToolPathDenied,
        "unexpected error for {label}"
    );
    Ok(())
}

fn set_enabled(
    storage: &StorageHandle,
    data_dir: &Path,
    roots: &[PathBuf],
    slug: &str,
    enabled: bool,
    thread_id: Option<&str>,
) -> TestResult {
    let req = super::super::SkillToggleRequest {
        slug,
        enabled,
        thread_id,
    };
    super::super::set_skill_enabled_with_home(storage, data_dir, roots, &req, None)?;
    Ok(())
}

#[test]
fn skill_load_and_resource_enforce_global_and_thread_toggles() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let ws = tmp.path().join("ws");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("toggles.sqlite"))?;
    let skill_dir = ws.join(".agents").join("skills").join("guarded-skill");
    write_skill_fixture(&skill_dir, "guarded-skill", "notes.txt", "SECRET_RES")?;
    let roots = std::slice::from_ref(&ws);
    let slug_args = json!({"slug": "ws0:guarded-skill"});
    let path_args = json!({"path": ".agents/skills/guarded-skill/SKILL.md"});
    let res_args = json!({"slug": "ws0:guarded-skill", "rel_path": "notes.txt"});

    // Global disable blocks slug load, path load, and resource access.
    set_enabled(&storage, &data_dir, roots, "ws0:guarded-skill", false, None)?;
    assert_path_denied(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t1", &slug_args, None),
        "global disabled slug",
    )?;
    assert_path_denied(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t1", &path_args, None),
        "global disabled path",
    )?;
    assert_path_denied(
        dispatch_skill_resource_with_home(&storage, &data_dir, roots, "t1", &res_args, None),
        "global disabled resource",
    )?;

    // Per-thread re-enable override allows t1 while keeping t2 blocked.
    set_enabled(
        &storage,
        &data_dir,
        roots,
        "ws0:guarded-skill",
        true,
        Some("t1"),
    )?;
    assert!(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t1", &slug_args, None)?
            .output_text
            .contains("Instructions.")
    );
    assert!(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t1", &path_args, None)?
            .output_text
            .contains("Instructions.")
    );
    assert_eq!(
        dispatch_skill_resource_with_home(&storage, &data_dir, roots, "t1", &res_args, None)?
            .output_text,
        "SECRET_RES"
    );
    assert_path_denied(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t2", &slug_args, None),
        "other thread still globally disabled",
    )?;

    // Per-thread disable blocks t2 even when globally enabled.
    set_enabled(&storage, &data_dir, roots, "ws0:guarded-skill", true, None)?;
    set_enabled(
        &storage,
        &data_dir,
        roots,
        "ws0:guarded-skill",
        false,
        Some("t2"),
    )?;
    assert_path_denied(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t2", &slug_args, None),
        "thread disabled slug",
    )?;
    assert_path_denied(
        dispatch_skill_load_with_home(&storage, &data_dir, roots, "t2", &path_args, None),
        "thread disabled path",
    )?;
    assert_path_denied(
        dispatch_skill_resource_with_home(&storage, &data_dir, roots, "t2", &res_args, None),
        "thread disabled resource",
    )?;
    Ok(())
}

#[test]
fn skill_load_and_resource_deny_manual_only_and_unindexed_skills() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let ws = tmp.path().join("ws");
    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("manual.sqlite"))?;
    let manual_dir = ws.join(".agents").join("skills").join("manual-only");
    std::fs::create_dir_all(&manual_dir)?;
    write_test_file(
        &manual_dir.join("SKILL.md"),
        "---\nname: manual-only\ndescription: manual only\ndisable-model-invocation: true\n---\nMANUAL_CANARY\n",
    )?;
    write_test_file(&manual_dir.join("notes.txt"), "MANUAL_RES_CANARY")?;
    let unindexed_dir = ws.join("unindexed-skill");
    std::fs::create_dir_all(&unindexed_dir)?;
    write_test_file(
        &unindexed_dir.join("SKILL.md"),
        "---\nname: unindexed\ndescription: hidden\n---\nUNINDEXED_CANARY\n",
    )?;
    let roots = std::slice::from_ref(&ws);

    // Explicit per-thread enable still cannot override disable-model-invocation.
    set_enabled(
        &storage,
        &data_dir,
        roots,
        "ws0:manual-only",
        true,
        Some("t1"),
    )?;

    let search = dispatch_skill_search(
        &storage,
        &data_dir,
        roots,
        "t1",
        &json!({"query": "manual-only"}),
    )?;
    assert_eq!(search.output_text, "[]");
    for (args, label) in [
        (json!({"slug": "ws0:manual-only"}), "manual-only slug"),
        (
            json!({"path": ".agents/skills/manual-only/SKILL.md"}),
            "manual-only path",
        ),
        (
            json!({"path": "unindexed-skill/SKILL.md"}),
            "unindexed SKILL.md path",
        ),
    ] {
        assert_path_denied(
            dispatch_skill_load_with_home(&storage, &data_dir, roots, "t1", &args, None),
            label,
        )?;
    }
    assert_path_denied(
        dispatch_skill_resource_with_home(
            &storage,
            &data_dir,
            roots,
            "t1",
            &json!({"slug": "ws0:manual-only", "rel_path": "notes.txt"}),
            None,
        ),
        "manual-only resource",
    )?;

    // Manual user invocation via crate::skills::load_skill_body continues to work.
    let manual_body = crate::skills::load_skill_body(&ws, &manual_dir.join("SKILL.md"))?;
    assert!(manual_body.contains("MANUAL_CANARY"));
    Ok(())
}
