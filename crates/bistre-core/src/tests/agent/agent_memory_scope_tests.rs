//! Thread and global scope isolation tests for `agent_memory` and prompt memory injection.

use bistre_protocol::{DiagnosticKey, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::json;

use crate::agent_context::{
    append_agent_prompt_context, resolve_thread_project, run_agent_memory,
    saved_memory_delta_section, snapshot_saved_memory_entries,
};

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

type SeededScopes = (String, String, String, String);

fn seed_isolated_fixture(
    storage: &StorageHandle,
) -> Result<SeededScopes, Box<dyn std::error::Error>> {
    let thread_a = storage.create_thread(None, "A", ThreadMode::Act, Some("private"), None)?;
    let thread_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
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
fn agent_memory_list_and_search_isolate_threads() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_read.sqlite"))?;
    let (thread_a, thread_b, thread_c, _mem_ta_id) = seed_isolated_fixture(&storage)?;

    assert_eq!(resolve_thread_project(&storage, &thread_a), None);
    assert_eq!(resolve_thread_project(&storage, &thread_b), None);
    assert_eq!(resolve_thread_project(&storage, &thread_c), None);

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
fn prompt_context_and_prefix_delta_isolate_thread_memories() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_prompt.sqlite"))?;
    let thread_a = storage.create_thread(None, "A", ThreadMode::Act, Some("private"), None)?;
    let thread_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;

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
    assert!(!prompt.contains("PINNED_THREAD_A_SECRET"));

    let baseline_a = snapshot_saved_memory_entries(&storage, &thread_a.id);
    let baseline_b = snapshot_saved_memory_entries(&storage, &thread_b.id);
    seed_mem(
        &storage,
        "thread",
        &thread_b.id,
        "delta_tb",
        "DELTA_THREAD_B_NEW",
        false,
    )?;
    let delta_b =
        saved_memory_delta_section(&storage, &thread_b.id, &baseline_b).unwrap_or_default();
    let delta_a =
        saved_memory_delta_section(&storage, &thread_a.id, &baseline_a).unwrap_or_default();
    assert!(delta_b.contains("DELTA_THREAD_B_NEW"));
    assert!(!delta_a.contains("DELTA_THREAD_B_NEW"));
    Ok(())
}
