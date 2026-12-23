use std::path::Path;

use bistre_protocol::{DiagnosticKey, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::json;
use tempfile::tempdir;

use super::*;
use crate::agent_context::{
    WorkspaceToolRun, append_agent_prompt_context_with_home, run_workspace_file_tool,
};
use crate::context::skills::{
    SkillToggleRequest, dispatch_skill_load_with_home, dispatch_skill_resource_with_home,
    list_skills_state_with_home, set_skill_enabled_with_home,
};
use crate::tools::ReadLedger;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn write_file(path: &Path, text: &str) -> TestResult {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    bistre_protocol::atomic_write_bytes(path, text.as_bytes())?;
    Ok(())
}

fn assert_tokens_in_order(haystack: &str, tokens: &[&str]) -> TestResult {
    let mut prev = 0_usize;
    for token in tokens {
        let pos = haystack
            .find(token)
            .ok_or_else(|| format!("missing {token}"))?;
        assert!(pos >= prev, "out of order: {token}");
        prev = pos;
    }
    Ok(())
}

#[test]
fn static_precedence_and_trust_off_load_layered_rules() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let home = tmp.path().join("home");
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws)?;

    write_file(&data_dir.join("AGENTS.md"), "APP_GLOBAL_RULE")?;
    write_file(&home.join(".codex/AGENTS.md"), "CODEX_GLOBAL_RULE")?;
    write_file(&home.join(".claude/CLAUDE.md"), "CLAUDE_GLOBAL_RULE")?;
    write_file(
        &home.join(concat!(".config/open", "code/AGENTS.md")),
        "XDG_GLOBAL_RULE",
    )?;
    write_file(&home.join(".pi/agent/AGENTS.md"), "PI_GLOBAL_RULE")?;
    write_file(&ws.join("AGENTS.md"), "WS_AGENTS_RULE")?;
    write_file(&ws.join("CLAUDE.md"), "WS_CLAUDE_RULE")?;
    write_file(&ws.join("AGENTS.override.md"), "WS_OVERRIDE_RULE")?;
    write_file(&ws.join("CLAUDE.local.md"), "WS_LOCAL_RULE")?;
    write_file(&ws.join(".claude/rules/style.md"), "UNCONDITIONAL_STYLE")?;
    write_file(
        &ws.join(".claude/rules/api.md"),
        "---\npaths:\n  - \"crates/api/**/*.rs\"\n---\nSCOPED_API_RULE",
    )?;

    let storage = StorageHandle::open_test_ephemeral(data_dir.join("bistre.sqlite"))?;
    storage.set_kv_meta("agent.workspace_root".to_owned(), ws.display().to_string())?;
    let mut settings = storage.load_settings()?;
    settings.trust_preset = TrustPreset::Off;
    storage.save_settings(settings)?;
    let thread = storage.create_thread(None, "off", ThreadMode::Act, None, None)?;

    let mut off_prompt = "Base".to_owned();
    append_agent_prompt_context_with_home(
        &storage,
        &thread.id,
        ThreadMode::Act,
        &mut off_prompt,
        Some(&home),
    );
    assert!(!off_prompt.contains("[Runtime]"), "{off_prompt}");
    assert!(!off_prompt.contains("CODEX_GLOBAL_RULE"), "{off_prompt}");
    assert!(!off_prompt.contains("SCOPED_API_RULE"), "{off_prompt}");

    assert_tokens_in_order(
        &off_prompt,
        &[
            "APP_GLOBAL_RULE",
            "WS_AGENTS_RULE",
            "WS_CLAUDE_RULE",
            "WS_OVERRIDE_RULE",
            "WS_LOCAL_RULE",
            "UNCONDITIONAL_STYLE",
        ],
    )?;

    storage.set_kv_meta(EXTERNAL_USER_DIRS_META_KEY.to_owned(), "true".to_owned())?;
    let mut opt_in_prompt = "Base".to_owned();
    append_agent_prompt_context_with_home(
        &storage,
        &thread.id,
        ThreadMode::Act,
        &mut opt_in_prompt,
        Some(&home),
    );
    assert_tokens_in_order(
        &opt_in_prompt,
        &[
            "APP_GLOBAL_RULE",
            "CODEX_GLOBAL_RULE",
            "CLAUDE_GLOBAL_RULE",
            "XDG_GLOBAL_RULE",
            "PI_GLOBAL_RULE",
            "WS_AGENTS_RULE",
        ],
    )?;
    Ok(())
}

#[test]
fn lazy_nested_rules_inject_once_per_thread_and_preserve_system_hash() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    write_file(&ws.join("AGENTS.md"), "ROOT_RULE")?;
    write_file(&ws.join("crates/AGENTS.md"), "CRATES_PARENT_RULE")?;
    write_file(&ws.join("crates/api/CLAUDE.local.md"), "API_LOCAL_RULE")?;
    write_file(
        &ws.join(".claude/rules/api.md"),
        "---\npaths:\n  - \"crates/api/**/*.rs\"\n---\nAPI_GLOB_RULE",
    )?;
    write_file(
        &ws.join(".claude/rules/web.md"),
        "---\npaths: [\"packages/web/**\"]\n---\nWEB_GLOB_RULE",
    )?;
    write_file(
        &ws.join("crates/api/src/lib.rs"),
        "pub fn ok() -> u8 { 1 }\n",
    )?;

    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("lazy.sqlite"))?;
    storage.set_kv_meta("agent.workspace_root".to_owned(), ws.display().to_string())?;
    let t1 = storage.create_thread(None, "t1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "t2", ThreadMode::Act, None, None)?;

    let frozen_before =
        crate::turn_context::build_frozen_system_prompt(&storage, &t1.id, ThreadMode::Act, "Sys")?;
    let hash_before = blake3::hash(frozen_before.as_bytes());
    assert!(!frozen_before.contains("CRATES_PARENT_RULE"));
    assert!(!frozen_before.contains("API_GLOB_RULE"));

    let ledger = ReadLedger::default();
    let roots = vec![ws.clone()];
    let run_read = |tid: &str| {
        run_workspace_file_tool(
            &WorkspaceToolRun {
                storage: &storage,
                read_ledger: &ledger,
                roots: &roots,
                thread_id: tid,
                run_id: None,
                node_id: None,
                data_dir: None,
            },
            "read",
            &json!({ "path": "crates/api/src/lib.rs" }),
        )
    };

    let first = run_read(&t1.id)?;
    assert!(first.output_text.contains("CRATES_PARENT_RULE"));
    assert!(first.output_text.contains("API_LOCAL_RULE"));
    assert!(first.output_text.contains("API_GLOB_RULE"));
    assert!(first.output_text.contains("<untrusted_workspace_file"));
    assert!(!first.output_text.contains("WEB_GLOB_RULE"));

    let second = run_read(&t1.id)?;
    assert!(!second.output_text.contains("CRATES_PARENT_RULE"));
    assert!(!second.output_text.contains("API_LOCAL_RULE"));
    assert!(!second.output_text.contains("API_GLOB_RULE"));

    let other_thread = run_read(&t2.id)?;
    assert!(other_thread.output_text.contains("CRATES_PARENT_RULE"));
    assert!(other_thread.output_text.contains("API_GLOB_RULE"));

    let frozen_after =
        crate::turn_context::build_frozen_system_prompt(&storage, &t1.id, ThreadMode::Act, "Sys")?;
    assert_eq!(frozen_before, frozen_after);
    assert_eq!(hash_before, blake3::hash(frozen_after.as_bytes()));
    Ok(())
}

#[test]
fn lazy_rules_trigger_on_write_grep_and_glob() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    write_file(&ws.join("pkg/a/AGENTS.override.md"), "PKG_A_OVERRIDE")?;
    write_file(&ws.join("pkg/b/CLAUDE.md"), "PKG_B_CLAUDE")?;
    write_file(&ws.join("pkg/c/AGENTS.md"), "PKG_C_AGENTS")?;
    write_file(
        &ws.join("pkg/b/mod.rs"),
        "pub const MARKER: &str = \"hit\";\n",
    )?;
    write_file(&ws.join("pkg/c/item.rs"), "pub fn item() {}\n")?;

    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("tools.sqlite"))?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let ledger = ReadLedger::default();
    let roots = vec![ws];
    let ctx = WorkspaceToolRun {
        storage: &storage,
        read_ledger: &ledger,
        roots: &roots,
        thread_id: &thread.id,
        run_id: None,
        node_id: None,
        data_dir: None,
    };

    let write_out = run_workspace_file_tool(
        &ctx,
        "write",
        &json!({ "path": "pkg/a/new.rs", "content": "pub fn x() {}\n" }),
    )?;
    assert!(write_out.output_text.contains("PKG_A_OVERRIDE"));

    let grep_out = run_workspace_file_tool(&ctx, "grep", &json!({ "pattern": "MARKER" }))?;
    assert!(grep_out.output_text.contains("PKG_B_CLAUDE"));

    let glob_out = run_workspace_file_tool(&ctx, "glob", &json!({ "pattern": "pkg/c/*.rs" }))?;
    assert!(glob_out.output_text.contains("PKG_C_AGENTS"));
    Ok(())
}

#[test]
fn cross_harness_workspace_skills_dedup_and_load_with_opaque_slugs() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let home = tmp.path().join("home");
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(&data_dir)?;

    write_file(
        &ws.join(".agents/skills/dup/SKILL.md"),
        "---\nname: dup\ndescription: Agents copy wins\n---\nAGENTS_DUP_BODY",
    )?;
    write_file(
        &ws.join(".claude/skills/dup/SKILL.md"),
        "---\nname: dup\ndescription: Claude duplicate\n---\nCLAUDE_DUP_BODY",
    )?;
    write_file(
        &ws.join(".claude/skills/claude-only/SKILL.md"),
        "---\nname: claude-only\ndescription: Claude workspace skill\n---\nCLAUDE_WS_BODY",
    )?;
    write_file(
        &ws.join(".claude/skills/claude-only/notes.txt"),
        "WS_RESOURCE_OK",
    )?;
    write_file(
        &ws.join(concat!(".open", "code/skills/oc-only/SKILL.md")),
        "---\nname: oc-only\ndescription: Cross-harness skill\n---\nOC_WS_BODY",
    )?;

    let storage = StorageHandle::open_test_ephemeral(data_dir.join("ws_skills.sqlite"))?;
    storage.set_kv_meta("agent.workspace_root".to_owned(), ws.display().to_string())?;
    let thread = storage.create_thread(None, "s", ThreadMode::Act, None, None)?;
    let roots = vec![ws];

    let state =
        list_skills_state_with_home(&storage, &data_dir, &roots, Some(&thread.id), Some(&home))?;
    let slugs: Vec<&str> = state.iter().map(|s| s.slug.as_str()).collect();
    assert!(slugs.contains(&"ws0:dup"));
    assert!(slugs.contains(&"ws0:claude-only"));
    assert!(slugs.contains(&"ws0:oc-only"));

    let dup_entry = state
        .iter()
        .find(|s| s.slug == "ws0:dup")
        .ok_or("missing dup")?;
    assert_eq!(dup_entry.description, "Agents copy wins");

    let loaded_ws = dispatch_skill_load_with_home(
        &storage,
        &data_dir,
        &roots,
        &thread.id,
        &json!({ "slug": "ws0:oc-only" }),
        Some(&home),
    )?;
    assert!(loaded_ws.output_text.contains("OC_WS_BODY"));

    let ws_res = dispatch_skill_resource_with_home(
        &storage,
        &data_dir,
        &roots,
        &thread.id,
        &json!({ "slug": "ws0:claude-only", "rel_path": "notes.txt" }),
        Some(&home),
    )?;
    assert_eq!(ws_res.output_text, "WS_RESOURCE_OK");
    Ok(())
}

fn seed_user_global_skills(home: &Path) -> TestResult {
    write_file(
        &home.join(".agents/skills/user-agents/SKILL.md"),
        "---\nname: user-agents\ndescription: User agents skill\n---\nUSER_AGENTS_BODY",
    )?;
    write_file(
        &home.join(".claude/skills/user-claude/SKILL.md"),
        "---\nname: user-claude\ndescription: User claude skill\n---\nUSER_CLAUDE_BODY",
    )?;
    write_file(
        &home.join(".claude/skills/user-claude/ref.txt"),
        "USER_RESOURCE_OK",
    )
}

#[test]
fn opt_in_user_global_skills_respect_toggle_and_load_with_opaque_slugs() -> TestResult {
    let tmp = tempdir()?;
    let data_dir = tmp.path().join("data");
    let home = tmp.path().join("home");
    let ws = tmp.path().join("ws");
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws)?;
    seed_user_global_skills(&home)?;

    let storage = StorageHandle::open_test_ephemeral(data_dir.join("user_skills.sqlite"))?;
    storage.set_kv_meta("agent.workspace_root".to_owned(), ws.display().to_string())?;
    let thread = storage.create_thread(None, "s", ThreadMode::Act, None, None)?;
    let roots = vec![ws];

    let default_state =
        list_skills_state_with_home(&storage, &data_dir, &roots, Some(&thread.id), Some(&home))?;
    assert!(!default_state.iter().any(|s| s.slug.starts_with("user:")));

    let denied = dispatch_skill_load_with_home(
        &storage,
        &data_dir,
        &roots,
        &thread.id,
        &json!({ "slug": "user:user-claude" }),
        Some(&home),
    );
    assert_eq!(
        denied.err().map(|e| e.key),
        Some(DiagnosticKey::ToolPathDenied)
    );

    storage.set_kv_meta(EXTERNAL_USER_DIRS_META_KEY.to_owned(), "true".to_owned())?;
    let opt_in_state =
        list_skills_state_with_home(&storage, &data_dir, &roots, Some(&thread.id), Some(&home))?;
    let opt_in_slugs: Vec<&str> = opt_in_state.iter().map(|s| s.slug.as_str()).collect();
    assert!(opt_in_slugs.contains(&"user:user-agents"));
    assert!(opt_in_slugs.contains(&"user:user-claude"));

    let disabled = set_skill_enabled_with_home(
        &storage,
        &data_dir,
        &roots,
        &SkillToggleRequest {
            slug: "user:user-agents",
            enabled: false,
            thread_id: Some(&thread.id),
        },
        Some(&home),
    )?;
    assert!(disabled.not_sent);

    let mut prompt = "Base".to_owned();
    append_agent_prompt_context_with_home(
        &storage,
        &thread.id,
        ThreadMode::Act,
        &mut prompt,
        Some(&home),
    );
    assert!(prompt.contains("slug: user:user-claude"), "{prompt}");
    assert!(!prompt.contains("slug: user:user-agents"), "{prompt}");

    let loaded_user = dispatch_skill_load_with_home(
        &storage,
        &data_dir,
        &roots,
        &thread.id,
        &json!({ "slug": "user:user-claude" }),
        Some(&home),
    )?;
    assert!(loaded_user.output_text.contains("USER_CLAUDE_BODY"));

    let user_res = dispatch_skill_resource_with_home(
        &storage,
        &data_dir,
        &roots,
        &thread.id,
        &json!({ "slug": "user:user-claude", "rel_path": "ref.txt" }),
        Some(&home),
    )?;
    assert_eq!(user_res.output_text, "USER_RESOURCE_OK");
    Ok(())
}

#[test]
fn layered_rules_and_cross_harness_skills_refuse_hardlinks_and_symlinks() -> TestResult {
    const CANARY: &str = "CANARY_OUTSIDE_SECRET";
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    let outer = tmp.path().join("outer");
    write_file(&outer.join("canary.txt"), CANARY)?;
    write_file(
        &outer.join("SKILL.md"),
        "---\nname: esc\ndescription: CANARY_OUTSIDE_SECRET\n---\n",
    )?;
    write_file(&ws.join("safe.txt"), "SAFE_DATA")?;
    for d in [
        ".claude/rules",
        ".claude/skills",
        concat!(".open", "code/skills"),
        "sub/pkg",
    ] {
        std::fs::create_dir_all(ws.join(d))?;
    }
    std::fs::hard_link(ws.join("safe.txt"), ws.join("sub/CLAUDE.local.md"))?;
    std::fs::hard_link(ws.join("safe.txt"), ws.join(".claude/rules/hardlink.md"))?;
    assert!(
        discover_nested_and_scoped_rules(
            &ws,
            &["sub/pkg/main.rs".into(), "../outer/canary.txt".into()]
        )
        .iter()
        .all(|(p, _)| !p.ends_with("CLAUDE.local.md"))
    );
    assert!(
        discover_workspace_static_instructions(&ws)
            .iter()
            .all(|(p, _)| !p.ends_with("hardlink.md"))
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(&outer, ws.join(".claude/skills/escape"))?;
        symlink(&outer, ws.join(concat!(".open", "code/skills/escape")))?;
        symlink(outer.join("canary.txt"), ws.join(".claude/rules/leak.md"))?;
        symlink(outer.join("canary.txt"), ws.join("sub/AGENTS.override.md"))?;
        assert!(
            crate::skills::discover_workspace_skills(&ws)
                .iter()
                .all(|s| !s.description.contains(CANARY))
        );
        assert!(
            discover_workspace_static_instructions(&ws)
                .iter()
                .all(|(_, t)| !t.contains(CANARY))
        );
        assert!(
            discover_nested_and_scoped_rules(&ws, &["sub/pkg/main.rs".into()])
                .iter()
                .all(|(_, t)| !t.contains(CANARY))
        );
        let fake_home = tmp.path().join("fake_home");
        std::fs::create_dir_all(fake_home.join(".claude/skills"))?;
        symlink(&outer, fake_home.join(".claude/skills/escape"))?;
        symlink(
            outer.join("canary.txt"),
            fake_home.join(".claude/CLAUDE.md"),
        )?;
        assert!(
            discover_user_global_instructions(None, Some(&fake_home), true)
                .iter()
                .all(|(_, t)| !t.contains(CANARY))
        );
        assert!(
            crate::skills::discover_user_global_skills(&fake_home)
                .iter()
                .all(|s| !s.description.contains(CANARY))
        );
    }
    Ok(())
}
