use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
use bistre_protocol::DiagnosticKey;
use tempfile::tempdir;

use super::discovery::{
    discover_skills_for_thread_with_home, load_skill_body_for_thread_with_home,
};
use super::fs::relative_skill_path;
use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn a_skill_outside_the_workspace_is_a_path_denial() -> TestResult {
    let ws = tempdir()?;
    let outside = tempdir()?;
    let file = outside.path().join("SKILL.md");
    bistre_protocol::atomic_write_bytes(&file, b"---\nname: x\n---\nbody")?;
    let err = load_skill_body(ws.path(), &file)
        .err()
        .ok_or("must be denied")?;
    assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
    Ok(())
}

#[test]
fn discovers_skill_frontmatter_and_loads_body_on_demand() -> TestResult {
    let dir = tempdir()?;
    let skill_dir = dir.path().join(".agents").join("skills").join("review");
    assert!(std::fs::create_dir_all(&skill_dir).is_ok());
    assert!(
        bistre_protocol::atomic_write_bytes(
            &skill_dir.join("SKILL.md"),
            b"---\nname: code-review\ndescription: Rigorous security & diff review\n---\n# Instructions\nCheck every edge case.\n",
        )
        .is_ok()
    );
    assert!(
        bistre_protocol::atomic_write_bytes(
            &dir.path().join("AGENTS.md"),
            b"# Contract\nNo unwrap.\n",
        )
        .is_ok()
    );

    let indexed = discover_workspace_skills(dir.path());
    assert_eq!(indexed.len(), 1);
    let first = indexed.first().ok_or("missing skill")?;
    assert_eq!(first.name, "code-review");
    assert_eq!(first.description, "Rigorous security & diff review");

    let body = Some(load_skill_body(dir.path(), Path::new(&first.path))?);
    assert!(
        body.as_deref()
            .is_some_and(|b| b.contains("Check every edge case"))
    );

    let agents = discover_workspace_instructions(dir.path());
    assert!(!agents.is_empty(), "expected AGENTS.md");
    Ok(())
}

fn write_skill(
    base: &Path,
    rel_dir: &str,
    name: &str,
    desc: &str,
    body: &str,
) -> Result<PathBuf, Box<dyn std::error::Error>> {
    let dir = base.join(rel_dir);
    std::fs::create_dir_all(&dir)?;
    let file = dir.join("SKILL.md");
    bistre_protocol::atomic_write_bytes(
        &file,
        format!("---\nname: {name}\ndescription: {desc}\n---\n{body}").as_bytes(),
    )?;
    Ok(file)
}

#[test]
fn thread_scoped_discovery_includes_primary_secondary_user_and_app_roots() -> TestResult {
    let data = tempdir()?;
    let ws1 = tempdir()?;
    let ws2 = tempdir()?;
    let home = tempdir()?;
    let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
    storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        ws1.path().display().to_string(),
    )?;
    storage.set_kv_meta(
        "agent.workspace_folders".to_owned(),
        serde_json::to_string(&[ws1.path(), ws2.path()])?,
    )?;
    storage.set_kv_meta("agent.external_user_dirs".to_owned(), "true".to_owned())?;

    write_skill(
        ws1.path(),
        ".agents/skills/shared",
        "shared",
        "Primary wins",
        "p1",
    )?;
    write_skill(
        ws2.path(),
        "skills/secondary",
        "secondary",
        "From ws2",
        "p2",
    )?;
    write_skill(
        home.path(),
        ".agents/skills/user-only",
        "user-only",
        "From home",
        "u1",
    )?;
    write_skill(
        home.path(),
        ".agents/skills/shared",
        "shared",
        "User loses",
        "u2",
    )?;
    write_skill(
        data.path(),
        "skills/app-only",
        "app-only",
        "Installed app",
        "a1",
    )?;
    write_skill(data.path(), "skills/shared", "shared", "App loses", "a2")?;

    let found =
        discover_skills_for_thread_with_home(&storage, data.path(), None, Some(home.path()));
    let names: Vec<&str> = found.iter().map(|s| s.name.as_str()).collect();
    assert_eq!(names, vec!["shared", "secondary", "user-only", "app-only"]);
    assert_eq!(
        found.first().map(|s| s.description.as_str()),
        Some("Primary wins")
    );
    Ok(())
}

#[test]
fn thread_scoped_body_load_confines_app_user_and_workspace_roots() -> TestResult {
    let data = tempdir()?;
    let home = tempdir()?;
    let outside = tempdir()?;
    let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
    let app_skill = write_skill(
        data.path(),
        "skills/review",
        "review",
        "App",
        "App instructions",
    )?;
    let user_skill = write_skill(
        home.path(),
        ".agents/skills/global",
        "global",
        "User",
        "User instructions",
    )?;
    let outside_skill = write_skill(outside.path(), "evil", "evil", "Outside", "Secret")?;

    let app_body = load_skill_body_for_thread_with_home(
        &storage,
        data.path(),
        None,
        &app_skill,
        Some(home.path()),
    )?;
    assert!(app_body.contains("App instructions"));

    let user_denied = load_skill_body_for_thread_with_home(
        &storage,
        data.path(),
        None,
        &user_skill,
        Some(home.path()),
    )
    .map_err(|e| e.key);
    assert_eq!(user_denied, Err(DiagnosticKey::ToolPathDenied));

    storage.set_kv_meta("agent.external_user_dirs".to_owned(), "true".to_owned())?;
    let user_body = load_skill_body_for_thread_with_home(
        &storage,
        data.path(),
        None,
        &user_skill,
        Some(home.path()),
    )?;
    assert!(user_body.contains("User instructions"));

    let outside_denied = load_skill_body_for_thread_with_home(
        &storage,
        data.path(),
        None,
        &outside_skill,
        Some(home.path()),
    )
    .map_err(|e| e.key);
    assert_eq!(outside_denied, Err(DiagnosticKey::ToolPathDenied));
    Ok(())
}

#[test]
fn relative_skill_path_matches_canonical_uncanonicalized_and_rejects_symlinks() -> TestResult {
    let base = tempdir()?;
    let root = base.path().join("real").join(".agents").join("skills");
    let skill = write_skill(&root, "global", "global", "User", "Safe body")?;
    let canon_root = std::fs::canonicalize(&root).map(normalize_windows_verbatim)?;
    let canon_skill = std::fs::canonicalize(&skill).map(normalize_windows_verbatim)?;
    let expected_rel = PathBuf::from("global").join("SKILL.md");

    assert_eq!(
        relative_skill_path(&canon_root, &canon_root, &canon_skill),
        Some(expected_rel.clone())
    );
    assert_eq!(
        relative_skill_path(&canon_root, &canon_root, &skill),
        Some(expected_rel.clone())
    );
    assert_eq!(
        relative_skill_path(
            &canon_root,
            &canon_root,
            &root.join(".").join("global").join("SKILL.md")
        ),
        Some(expected_rel.clone())
    );
    assert_eq!(
        relative_skill_path(&canon_root, &canon_root, &canon_root),
        None
    );
    assert_eq!(
        relative_skill_path(&canon_root, &canon_root, &base.path().join("SKILL.md")),
        None
    );

    #[cfg(windows)]
    {
        let flipped = PathBuf::from(canon_root.to_string_lossy().to_ascii_uppercase())
            .join("global")
            .join("SKILL.md");
        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &flipped),
            Some(expected_rel.clone())
        );
        assert!(load_skill_body(&canon_root, &flipped)?.contains("Safe body"));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;

        let alias_home = base.path().join("alias_home");
        symlink(base.path().join("real"), &alias_home)?;
        let aliased_skill = alias_home
            .join(".agents")
            .join("skills")
            .join("global")
            .join("SKILL.md");
        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &aliased_skill),
            Some(expected_rel)
        );
        assert!(load_skill_body(&canon_root, &aliased_skill)?.contains("Safe body"));

        let root_link = base.path().join("root_link");
        symlink(&canon_root, &root_link)?;
        assert_eq!(
            relative_skill_path(
                &canon_root,
                &canon_root,
                &root_link.join("global").join("SKILL.md")
            ),
            None
        );

        let dir_link = root.join("dir_link");
        symlink(root.join("global"), &dir_link)?;
        let dir_link_err =
            load_skill_body(&canon_root, &dir_link.join("SKILL.md")).map_err(|e| e.key);
        assert_eq!(dir_link_err, Err(DiagnosticKey::ToolPathDenied));

        let leaf_dir = root.join("leaf_link_dir");
        std::fs::create_dir_all(&leaf_dir)?;
        let leaf_link = leaf_dir.join("SKILL.md");
        symlink(&canon_skill, &leaf_link)?;
        let leaf_err = load_skill_body(&canon_root, &leaf_link).map_err(|e| e.key);
        assert_eq!(leaf_err, Err(DiagnosticKey::ToolPathDenied));
    }

    Ok(())
}

#[test]
fn dispatch_skill_load_accepts_slug_and_enforces_global_and_thread_disabled() -> TestResult {
    let data = tempdir()?;
    let ws = tempdir()?;
    let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
    write_skill(
        ws.path(),
        ".agents/skills/review",
        "review",
        "Code review skill",
        "Review body",
    )?;
    write_skill(
        ws.path(),
        ".agents/skills/audit",
        "audit",
        "Security audit skill",
        "Audit body",
    )?;
    let roots = vec![ws.path().to_path_buf()];

    let loaded = dispatch_skill_load(
        &storage,
        &roots,
        Some("thread-1"),
        &serde_json::json!({ "slug": "review" }),
    )?;
    assert!(loaded.ok);
    assert!(loaded.output_text.contains("Review body"));

    set_skill_enabled_state(&storage, "review", false, Some("thread-1"))?;
    let idx_t1 = build_skills_index_section(&storage, &roots, Some("thread-1"));
    assert!(!idx_t1.contains("- review:"));
    assert!(idx_t1.contains("- audit:"));

    let blocked_t1 = dispatch_skill_load(
        &storage,
        &roots,
        Some("thread-1"),
        &serde_json::json!({ "slug": "review" }),
    )
    .err()
    .ok_or("thread-disabled skill must fail")?;
    assert_eq!(blocked_t1.key, DiagnosticKey::ToolTierBlocked);
    assert_eq!(blocked_t1.detail_code.as_deref(), Some("skill_disabled"));

    let ok_t2 = dispatch_skill_load(
        &storage,
        &roots,
        Some("thread-2"),
        &serde_json::json!({ "slug": "review" }),
    )?;
    assert!(ok_t2.ok);

    set_skill_enabled_state(&storage, "audit", false, None)?;
    let idx_t2 = build_skills_index_section(&storage, &roots, Some("thread-2"));
    assert!(!idx_t2.contains("- audit:"));
    let blocked_global = dispatch_skill_load(
        &storage,
        &roots,
        Some("thread-2"),
        &serde_json::json!({ "name": "audit" }),
    )
    .err()
    .ok_or("globally disabled skill must fail")?;
    assert_eq!(blocked_global.key, DiagnosticKey::ToolTierBlocked);

    let malformed = dispatch_skill_load(
        &storage,
        &roots,
        Some("thread-2"),
        &serde_json::json!({ "slug": 42 }),
    )
    .err()
    .ok_or("malformed skill_load args must fail")?;
    assert_eq!(malformed.key, DiagnosticKey::InvalidInput);
    Ok(())
}
