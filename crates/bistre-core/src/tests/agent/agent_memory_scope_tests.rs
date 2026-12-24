//! Thread and project scope isolation tests for `agent_memory` and prompt memory injection.

use bistre_protocol::{DiagnosticKey, ProjectRecord, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::json;

use crate::agent_context::{
    append_agent_prompt_context, resolve_thread_project, run_agent_memory,
    saved_memory_delta_section, snapshot_saved_memory_entries,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_project(
    storage: &StorageHandle,
    name: &str,
) -> Result<ProjectRecord, Box<dyn std::error::Error>> {
    Ok(storage.save_project(ProjectRecord {
        id: String::new(),
        name: name.to_owned(),
        folder_path: String::new(),
        instructions: String::new(),
        created_at_ms: 0,
    })?)
}

fn seed_mem(
    storage: &StorageHandle,
    scope: &str,
    scope_id: &str,
    key: &str,
    content: &str,
    pinned: bool,
) -> Result<bistre_protocol::MemoryEntryRecord, Box<dyn std::error::Error>> {
    Ok(storage.upsert_memory_entry(
        None,
        scope.to_owned(),
        scope_id.to_owned(),
        key.to_owned(),
        content.to_owned(),
        None,
        pinned,
    )?)
}

type SeededScopes = (String, String, String, String, String, String);

fn seed_isolated_fixture(
    storage: &StorageHandle,
) -> Result<SeededScopes, Box<dyn std::error::Error>> {
    let proj_alpha = seed_project(storage, "Alpha")?;
    let proj_beta = seed_project(storage, "Beta")?;
    let thread_a = storage.create_thread(
        Some(proj_alpha.id.clone()),
        "A",
        ThreadMode::Act,
        Some("private"),
        None,
    )?;
    let thread_b =
        storage.create_thread(Some(proj_beta.id.clone()), "B", ThreadMode::Act, None, None)?;
    let thread_c = storage.create_thread(None, "C", ThreadMode::Act, None, None)?;
    let mem_ta = seed_mem(
        storage,
        "thread",
        &thread_a.id,
        "ta_key",
        "CANARY_THREAD_A_PRIVATE",
        true,
    )?;
    seed_mem(
        storage,
        "project",
        &proj_alpha.id,
        "pa_key",
        "CANARY_PROJECT_ALPHA_SECRET",
        true,
    )?;
    seed_mem(
        storage,
        "project",
        "default",
        "pdef_key",
        "CANARY_DEFAULT_BUCKET",
        false,
    )?;
    seed_mem(
        storage,
        "global",
        "default",
        "g_key",
        "CANARY_GLOBAL_OK",
        false,
    )?;
    Ok((
        thread_a.id,
        thread_b.id,
        thread_c.id,
        mem_ta.id,
        proj_alpha.id,
        proj_beta.id,
    ))
}

#[test]
fn agent_memory_list_and_search_isolate_threads_and_projects() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_read.sqlite"))?;
    let (thread_a, thread_b, thread_c, _mem_ta_id, proj_alpha, proj_beta) =
        seed_isolated_fixture(&storage)?;

    assert_eq!(
        resolve_thread_project(&storage, &thread_a)?,
        Some(proj_alpha.clone())
    );
    assert_eq!(
        resolve_thread_project(&storage, &thread_b)?,
        Some(proj_beta)
    );
    assert_eq!(resolve_thread_project(&storage, &thread_c)?, None);

    let list_a = run_agent_memory(
        &storage,
        &thread_a,
        &json!({"action": "list", "scope": "project"}),
    )?;
    assert!(list_a.output_text.contains("CANARY_PROJECT_ALPHA_SECRET"));

    let list_b = run_agent_memory(
        &storage,
        &thread_b,
        &json!({"action": "list", "scope": "thread"}),
    )?;
    assert!(!list_b.output_text.contains("CANARY_THREAD_A_PRIVATE"));

    let search_b = run_agent_memory(
        &storage,
        &thread_b,
        &json!({"action": "search", "query": "CANARY"}),
    )?;
    assert!(search_b.output_text.contains("CANARY_GLOBAL_OK"));
    assert!(!search_b.output_text.contains("CANARY_THREAD_A_PRIVATE"));
    assert!(!search_b.output_text.contains("CANARY_PROJECT_ALPHA_SECRET"));

    let list_c = run_agent_memory(&storage, &thread_c, &json!({"action": "list"}))?;
    assert!(!list_c.output_text.contains("CANARY_DEFAULT_BUCKET"));
    Ok(())
}

#[test]
fn agent_memory_save_and_delete_block_cross_scope_mutation() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_write.sqlite"))?;
    let (thread_a, thread_b, thread_c, mem_ta_id, proj_alpha, _proj_beta) =
        seed_isolated_fixture(&storage)?;

    // A project-bound thread saves and recalls scope="project" memories under its project ID.
    let save_proj = run_agent_memory(
        &storage,
        &thread_a,
        &json!({"action": "save", "scope": "project", "key": "conv", "content": "ALPHA_CONVENTION"}),
    )?;
    assert!(save_proj.output_text.contains("scope=project"));
    let stored = storage.list_memory_entries(Some("project"))?;
    assert!(stored.iter().any(|m| {
        m.scope == "project" && m.scope_id == proj_alpha && m.content == "ALPHA_CONVENTION"
    }));
    let list_b = run_agent_memory(
        &storage,
        &thread_b,
        &json!({"action": "list", "scope": "project"}),
    )?;
    assert!(!list_b.output_text.contains("ALPHA_CONVENTION"));

    let save_hijack = run_agent_memory(
        &storage,
        &thread_b,
        &json!({"action": "save", "id": mem_ta_id, "scope": "global", "key": "k", "content": "PWNED"}),
    )
    .err()
    .map(|e| e.key);
    assert_eq!(save_hijack, Some(DiagnosticKey::ToolPathDenied));

    let del_hijack = run_agent_memory(
        &storage,
        &thread_b,
        &json!({"action": "delete", "id": mem_ta_id}),
    )
    .err()
    .map(|e| e.key);
    assert_eq!(del_hijack, Some(DiagnosticKey::StorageNotFound));

    // Unassigned thread cannot save into a fallback "default" project bucket.
    let save_unassigned = run_agent_memory(
        &storage,
        &thread_c,
        &json!({"action": "save", "scope": "project", "key": "k", "content": "v"}),
    )
    .err()
    .map(|e| e.key);
    assert_eq!(save_unassigned, Some(DiagnosticKey::InvalidInput));

    let all = storage.list_memory_entries(None)?;
    assert!(
        all.iter()
            .any(|m| m.id == mem_ta_id && m.content == "CANARY_THREAD_A_PRIVATE")
    );
    Ok(())
}

#[test]
fn prompt_context_and_prefix_delta_isolate_project_memories() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_prompt.sqlite"))?;
    let proj_alpha = seed_project(&storage, "Alpha")?;
    let proj_beta = seed_project(&storage, "Beta")?;
    let thread_a = storage.create_thread(
        Some(proj_alpha.id.clone()),
        "A",
        ThreadMode::Act,
        Some("private"),
        None,
    )?;
    let thread_b =
        storage.create_thread(Some(proj_beta.id.clone()), "B", ThreadMode::Act, None, None)?;

    seed_mem(
        &storage,
        "thread",
        &thread_a.id,
        "pin_ta",
        "PINNED_THREAD_A_SECRET",
        true,
    )?;
    seed_mem(
        &storage,
        "project",
        &proj_alpha.id,
        "pin_pa",
        "PINNED_PROJECT_ALPHA_SECRET",
        true,
    )?;
    seed_mem(
        &storage,
        "project",
        &proj_beta.id,
        "pin_pb",
        "PINNED_PROJECT_BETA_VISIBLE",
        true,
    )?;
    seed_mem(
        &storage,
        "thread",
        &thread_b.id,
        "own_tb",
        "OWN_THREAD_B_VISIBLE",
        false,
    )?;
    seed_mem(
        &storage,
        "global",
        "default",
        "g_vis",
        "GLOBAL_VISIBLE",
        false,
    )?;

    let mut prompt = String::new();
    append_agent_prompt_context(&storage, &thread_b.id, ThreadMode::Act, &mut prompt);
    assert!(prompt.contains("GLOBAL_VISIBLE"));
    assert!(prompt.contains("OWN_THREAD_B_VISIBLE"));
    assert!(prompt.contains("PINNED_PROJECT_BETA_VISIBLE"));
    assert!(!prompt.contains("PINNED_THREAD_A_SECRET"));
    assert!(!prompt.contains("PINNED_PROJECT_ALPHA_SECRET"));

    let baseline_a = snapshot_saved_memory_entries(&storage, &thread_a.id);
    let baseline_b = snapshot_saved_memory_entries(&storage, &thread_b.id);
    seed_mem(
        &storage,
        "project",
        &proj_beta.id,
        "delta_pb",
        "DELTA_PROJECT_BETA_NEW",
        false,
    )?;
    let delta_b =
        saved_memory_delta_section(&storage, &thread_b.id, &baseline_b).unwrap_or_default();
    let delta_a =
        saved_memory_delta_section(&storage, &thread_a.id, &baseline_a).unwrap_or_default();
    assert!(delta_b.contains("DELTA_PROJECT_BETA_NEW"));
    assert!(!delta_a.contains("DELTA_PROJECT_BETA_NEW"));
    Ok(())
}
