//! Runtime `agentskills.io` agent tools (`skill_unload`, `skill_search`, `skill_resource`).

use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, normalize_windows_verbatim, open_confined,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tools::ToolExecutionOutput;
use crate::tools::secret_paths::is_forbidden_secret_path;

use super::{
    KV_THREAD_UNLOADED_PREFIX, MAX_SKILL_RESOURCE_BYTES, list_skills_state, load_string_set,
    opaque_skill_slug,
};

fn req_arg<'a>(args: &'a Value, key: &str, detail: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, detail))
}

fn readonly_output(tool_name: &str, summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: tool_name.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    }
}

/// Ephemeral-overlay `skill_unload(slug)`: marks a skill unloaded for `thread_id` without
/// mutating historical tool nodes via `context_exclusion`.
pub(crate) fn dispatch_skill_unload(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = req_arg(args, "slug", "skill_slug_empty")?;
    let key = format!("{KV_THREAD_UNLOADED_PREFIX}{thread_id}");
    let mut set = load_string_set(storage, &key)?;
    set.insert(slug.to_owned());
    let mut vec: Vec<String> = set.into_iter().collect();
    vec.sort();
    let raw =
        serde_json::to_string(&vec).map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
    storage.set_kv_meta(key, raw)?;
    Ok(readonly_output(
        "skill_unload",
        format!("Unloaded skill {slug}"),
        format!("Skill `{slug}` unloaded from active overlay for this chat."),
    ))
}

/// Searches available enabled skills by keywords (`skill_search(query)`).
pub(crate) fn dispatch_skill_search(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let query = req_arg(args, "query", "skill_query_empty")?;
    let needle = query.to_ascii_lowercase();
    let terms: Vec<&str> = needle.split_whitespace().collect();
    let states = list_skills_state(storage, data_dir, workspace_roots, Some(thread_id))?;
    let matches: Vec<Value> = states
        .into_iter()
        .filter(|s| s.effective_enabled && !s.disable_model_invocation)
        .filter(|s| {
            let hay = format!("{} {} {}", s.slug, s.name, s.description).to_ascii_lowercase();
            terms.iter().any(|t| hay.contains(t))
        })
        .take(12)
        .map(|s| json!({ "slug": s.slug, "name": s.name, "description": s.description }))
        .collect();
    Ok(readonly_output(
        "skill_search",
        format!("{} skill matches", matches.len()),
        serde_json::to_string_pretty(&matches).unwrap_or_else(|_| "[]".to_owned()),
    ))
}

/// Confined `skill_resource(slug, rel_path)` reader using `open_confined` + secret-path denial.
pub(crate) fn dispatch_skill_resource(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = req_arg(args, "slug", "skill_slug_empty")?;
    let rel_path = req_arg(args, "rel_path", "skill_rel_path")?;
    let denied = |detail| BistreError::with_detail(DiagnosticKey::ToolPathDenied, detail);
    if is_forbidden_secret_path(rel_path) {
        return Err(denied("skill_resource_secret_denied"));
    }
    let (skills_base, skill_dir_name) = resolve_skill_dir_by_slug(data_dir, workspace_roots, slug)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_not_found")
        })?;
    let confined_rel = skill_dir_name.join(rel_path);
    let (file, verified_rel) = open_confined(&skills_base, &confined_rel, ConfinedOpen::Read)
        .map_err(|_| denied("skill_resource_denied"))?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if !verified_rel.starts_with(&skill_dir_name)
        || is_forbidden_secret_path(&verified_str)
        || !file.metadata().is_ok_and(|m| m.is_file())
        || !file_link_count(&file).is_ok_and(|n| n <= 1)
    {
        return Err(denied("skill_resource_denied"));
    }
    let mut raw = Vec::new();
    file.take(MAX_SKILL_RESOURCE_BYTES)
        .read_to_end(&mut raw)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "skill_resource_read")
        })?;
    let text = String::from_utf8_lossy(&raw).into_owned();
    Ok(readonly_output(
        "skill_resource",
        format!("Read {slug}/{rel_path}"),
        text,
    ))
}

fn is_valid_skill_slug_short(short: &str) -> bool {
    let valid_chars = !short.is_empty()
        && !short.starts_with('-')
        && !short.ends_with('-')
        && short
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    let mut comps = Path::new(short).components();
    valid_chars
        && matches!(
            (comps.next(), comps.next()),
            (Some(Component::Normal(_)), None)
        )
}

fn resolve_skill_dir_by_slug(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    slug: &str,
) -> Option<(PathBuf, PathBuf)> {
    let (prefix, short) = slug.split_once(':')?;
    if !is_valid_skill_slug_short(short) {
        return None;
    }
    let (source, bases, entries) = if prefix == "app" {
        (
            "app".to_owned(),
            vec![crate::skill_install::skills_dir(data_dir)],
            crate::skill_install::list(data_dir),
        )
    } else if let Some(idx_str) = prefix.strip_prefix("ws")
        && let Ok(idx) = idx_str.parse::<usize>()
        && let Some(root) = workspace_roots.get(idx)
        && let Ok(canon_ws) = std::fs::canonicalize(root).map(normalize_windows_verbatim)
    {
        (
            format!("ws{idx}"),
            vec![
                canon_ws.join(".agents").join("skills"),
                canon_ws.join("skills"),
            ],
            crate::skills::discover_workspace_skills(root),
        )
    } else {
        return None;
    };
    let entry = entries
        .into_iter()
        .find(|e| opaque_skill_slug(&source, &e.name) == slug)?;
    let skill_dir = Path::new(&entry.path).parent()?;
    bases.into_iter().find_map(|base| {
        let Ok(rel) = skill_dir.strip_prefix(&base) else {
            return None;
        };
        let mut comps = rel.components();
        match (comps.next(), comps.next()) {
            (Some(Component::Normal(name)), None) => Some((base, PathBuf::from(name))),
            _ => None,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::classify_tool_risk;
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
            &data_dir,
            std::slice::from_ref(&ws),
            &json!({"slug": "app:code-review", "rel_path": "refs/checklist.md"}),
        )?;
        assert!(app_out.ok);
        assert_eq!(app_out.output_text, "app-resource-ok");

        let ws_out = dispatch_skill_resource(
            &data_dir,
            std::slice::from_ref(&ws),
            &json!({"slug": "ws0:rust-lint", "rel_path": "notes.txt"}),
        )?;
        assert!(ws_out.ok);
        assert_eq!(ws_out.output_text, "ws-resource-ok");
        Ok(())
    }

    #[test]
    fn skill_resource_rejects_traversal_absolute_and_windows_slugs() -> TestResult {
        let tmp = tempdir()?;
        let data_dir = tmp.path().join("data");
        let outside = tmp.path().join("outside");
        let ws = tmp.path().join("ws");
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
}
