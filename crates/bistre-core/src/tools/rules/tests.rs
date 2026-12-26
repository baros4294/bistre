use std::path::Path;

use bistre_protocol::{ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::json;
use tempfile::tempdir;

use super::*;
use crate::agent_context::{
    WorkspaceToolRun, append_agent_prompt_context_with_home, run_workspace_file_tool,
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
        crate::turn_context::build_frozen_system_prompt(&storage, &t1.id, ThreadMode::Act, "Sys");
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
    assert!(first.output_text.contains("<untrusted_data_"));
    assert!(first.output_text.contains("source=\"workspace_file:"));
    assert!(!first.output_text.contains("WEB_GLOB_RULE"));

    let second = run_read(&t1.id)?;
    assert!(!second.output_text.contains("CRATES_PARENT_RULE"));
    assert!(!second.output_text.contains("API_LOCAL_RULE"));
    assert!(!second.output_text.contains("API_GLOB_RULE"));

    let other_thread = run_read(&t2.id)?;
    assert!(other_thread.output_text.contains("CRATES_PARENT_RULE"));
    assert!(other_thread.output_text.contains("API_GLOB_RULE"));

    let frozen_after =
        crate::turn_context::build_frozen_system_prompt(&storage, &t1.id, ThreadMode::Act, "Sys");
    let normalize_nonces = |s: &str| {
        let mut out = String::with_capacity(s.len());
        let mut rest = s;
        while let Some((before, after)) = rest.split_once("untrusted_data_") {
            out.push_str(before);
            out.push_str("untrusted_data_<NONCE>");
            rest = after.trim_start_matches(|c: char| c.is_ascii_hexdigit());
        }
        out.push_str(rest);
        out
    };
    let norm_before = normalize_nonces(&frozen_before);
    let norm_after = normalize_nonces(&frozen_after);
    assert_eq!(norm_before, norm_after);
    assert_eq!(
        blake3::hash(norm_before.as_bytes()),
        blake3::hash(norm_after.as_bytes())
    );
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
fn budget_deferred_nested_rule_injects_on_later_read() -> TestResult {
    let tmp = tempdir()?;
    let ws = tmp.path().join("ws");
    let oversized_a = format!("LARGE_A_RULE\n{}", "a".repeat(20 * 1024));
    write_file(&ws.join("a/AGENTS.md"), &oversized_a)?;
    write_file(&ws.join("a/file.rs"), "pub fn a() {}\n")?;
    write_file(&ws.join("b/AGENTS.md"), "SMALL_B_RULE")?;
    write_file(&ws.join("b/file.rs"), "pub fn b() {}\n")?;

    let storage = StorageHandle::open_test_ephemeral(tmp.path().join("budget.sqlite"))?;
    let thread = storage.create_thread(None, "budget", ThreadMode::Act, None, None)?;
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

    let glob_out = run_workspace_file_tool(&ctx, "glob", &json!({ "pattern": "**/*.rs" }))?;
    assert!(glob_out.output_text.contains("LARGE_A_RULE"));
    assert!(!glob_out.output_text.contains("SMALL_B_RULE"));

    let read_b = run_workspace_file_tool(&ctx, "read", &json!({ "path": "b/file.rs" }))?;
    assert!(read_b.output_text.contains("SMALL_B_RULE"));

    let read_b_again = run_workspace_file_tool(&ctx, "read", &json!({ "path": "b/file.rs" }))?;
    assert!(!read_b_again.output_text.contains("SMALL_B_RULE"));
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
