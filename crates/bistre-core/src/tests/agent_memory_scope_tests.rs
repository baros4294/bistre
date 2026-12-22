//! Thread and project scope isolation tests for `agent_memory` and prompt memory injection.

use bistre_protocol::{DiagnosticKey, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::json;

use crate::agent_context::{append_agent_prompt_context, run_agent_memory};

type TestResult = Result<(), Box<dyn std::error::Error>>;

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

fn seed_isolated_fixture(
    storage: &StorageHandle,
) -> Result<(String, String, String, String), Box<dyn std::error::Error>> {
    let thread_a = storage.create_thread(None, "A", ThreadMode::Act, Some("private"), None)?;
    let thread_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    let thread_c = storage.create_thread(None, "C", ThreadMode::Act, None, None)?;
    storage.set_kv_meta(
        format!("thread_project:{}", thread_a.id),
        "proj-alpha".into(),
    )?;
    storage.set_kv_meta(
        format!("thread_project:{}", thread_b.id),
        "proj-beta".into(),
    )?;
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
        "proj-alpha",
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
    Ok((thread_a.id, thread_b.id, thread_c.id, mem_ta.id))
}

#[test]
fn agent_memory_list_and_search_isolate_threads_and_projects() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_read.sqlite"))?;
    let (_thread_a, thread_b, thread_c, _mem_ta_id) = seed_isolated_fixture(&storage)?;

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
    let (_thread_a, thread_b, thread_c, mem_ta_id) = seed_isolated_fixture(&storage)?;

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
fn prompt_context_isolates_pinned_entries_across_threads_and_projects() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_prompt.sqlite"))?;
    let thread_a = storage.create_thread(None, "A", ThreadMode::Act, Some("private"), None)?;
    let thread_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    storage.set_kv_meta(
        format!("thread_project:{}", thread_a.id),
        "proj-alpha".into(),
    )?;
    storage.set_kv_meta(
        format!("thread_project:{}", thread_b.id),
        "proj-beta".into(),
    )?;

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
        "proj-alpha",
        "pin_pa",
        "PINNED_PROJECT_ALPHA_SECRET",
        true,
    )?;
    seed_mem(
        &storage,
        "project",
        "proj-beta",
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
    Ok(())
}
