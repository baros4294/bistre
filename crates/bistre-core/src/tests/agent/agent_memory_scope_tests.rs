//! Thread, workspace, and global scope isolation tests for `agent_memory` and prompt memory injection.

use bistre_protocol::{DiagnosticKey, MemoryScopeKind, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::json;

use crate::agent_context::{
    append_agent_prompt_context, run_agent_memory, saved_memory_delta_section,
    snapshot_saved_memory_entries,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_mem(
    storage: &StorageHandle,
    scope: MemoryScopeKind,
    scope_id: &str,
    key: &str,
    content: &str,
    pinned: bool,
) -> Result<bistre_protocol::MemoryEntryRecord, Box<dyn std::error::Error>> {
    Ok(storage.upsert_memory_entry(
        None,
        scope,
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
        MemoryScopeKind::Thread,
        &thread_a.id,
        "ta_key",
        "CANARY_THREAD_A_PRIVATE",
        true,
    )?;
    seed_mem(
        storage,
        MemoryScopeKind::Workspace,
        "other-workspace",
        "pdef_key",
        "CANARY_DEFAULT_BUCKET",
        false,
    )?;
    seed_mem(
        storage,
        MemoryScopeKind::Global,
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

    // Legacy "project" and unknown scopes are rejected explicitly on save.
    let save_project = run_agent_memory(
        &storage,
        &thread_c,
        &json!({"action": "save", "scope": "project", "key": "k", "content": "v"}),
    )
    .err()
    .map(|e| (e.key, e.detail_code));
    assert_eq!(
        save_project,
        Some((
            DiagnosticKey::InvalidInput,
            Some("invalid_memory_scope".to_owned())
        ))
    );

    let save_unknown = run_agent_memory(
        &storage,
        &thread_c,
        &json!({"action": "save", "scope": "team", "key": "k", "content": "v"}),
    )
    .err()
    .map(|e| (e.key, e.detail_code));
    assert_eq!(
        save_unknown,
        Some((
            DiagnosticKey::InvalidInput,
            Some("invalid_memory_scope".to_owned())
        ))
    );

    let all = storage.list_memory_entries(None)?;
    assert!(
        all.iter()
            .any(|m| m.id == mem_ta_id && m.content == "CANARY_THREAD_A_PRIVATE")
    );
    Ok(())
}

#[test]
fn agent_memory_workspace_scope_roundtrip_and_isolation() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mem_ws.sqlite"))?;
    let a1 = storage.create_thread(Some("ws-alpha".into()), "A1", ThreadMode::Act, None, None)?;
    let a2 = storage.create_thread(Some("ws-alpha".into()), "A2", ThreadMode::Act, None, None)?;
    let b1 = storage.create_thread(Some("ws-beta".into()), "B1", ThreadMode::Act, None, None)?;

    run_agent_memory(
        &storage,
        &a1.id,
        &json!({"action": "save", "scope": "workspace", "key": "ws_note", "content": "ALPHA_WORKSPACE_SECRET"}),
    )?;
    let stored = storage.list_memory_entries(Some(MemoryScopeKind::Workspace))?;
    let saved_id = stored
        .iter()
        .find(|m| {
            m.scope == MemoryScopeKind::Workspace && m.scope_id == "ws-alpha" && m.key == "ws_note"
        })
        .map(|m| m.id.clone())
        .ok_or("expected workspace memory row for ws-alpha")?;

    let list_a2 = run_agent_memory(
        &storage,
        &a2.id,
        &json!({"action": "list", "scope": "workspace"}),
    )?;
    assert!(list_a2.output_text.contains("ALPHA_WORKSPACE_SECRET"));

    let search_a2 = run_agent_memory(
        &storage,
        &a2.id,
        &json!({"action": "search", "scope": "workspace", "query": "ALPHA_WORKSPACE_SECRET"}),
    )?;
    assert!(search_a2.output_text.contains("ALPHA_WORKSPACE_SECRET"));

    let list_b = run_agent_memory(
        &storage,
        &b1.id,
        &json!({"action": "list", "scope": "workspace"}),
    )?;
    assert!(!list_b.output_text.contains("ALPHA_WORKSPACE_SECRET"));

    let search_b = run_agent_memory(
        &storage,
        &b1.id,
        &json!({"action": "search", "query": "ALPHA_WORKSPACE_SECRET"}),
    )?;
    assert!(!search_b.output_text.contains("ALPHA_WORKSPACE_SECRET"));

    let overwrite_b = run_agent_memory(
        &storage,
        &b1.id,
        &json!({"action": "save", "id": saved_id, "scope": "workspace", "key": "ws_note", "content": "POISON"}),
    )
    .err()
    .map(|e| e.key);
    assert_eq!(overwrite_b, Some(DiagnosticKey::ToolPathDenied));

    let delete_b = run_agent_memory(
        &storage,
        &b1.id,
        &json!({"action": "delete", "id": saved_id}),
    )
    .err()
    .map(|e| e.key);
    assert_eq!(delete_b, Some(DiagnosticKey::StorageNotFound));

    run_agent_memory(
        &storage,
        &a2.id,
        &json!({"action": "delete", "id": saved_id}),
    )?;
    let list_after_del = run_agent_memory(
        &storage,
        &a1.id,
        &json!({"action": "list", "scope": "workspace"}),
    )?;
    assert!(
        !list_after_del
            .output_text
            .contains("ALPHA_WORKSPACE_SECRET")
    );

    let unassigned_err = run_agent_memory(
        &storage,
        "nonexistent-thread",
        &json!({"action": "save", "scope": "workspace", "key": "k", "content": "v"}),
    )
    .err()
    .map(|e| (e.key, e.detail_code));
    assert_eq!(
        unassigned_err,
        Some((
            DiagnosticKey::InvalidInput,
            Some("thread_workspace_not_assigned".to_owned())
        ))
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
        MemoryScopeKind::Thread,
        &thread_a.id,
        "pin_ta",
        "PINNED_THREAD_A_SECRET",
        true,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Thread,
        &thread_b.id,
        "own_tb",
        "OWN_THREAD_B_VISIBLE",
        false,
    )?;
    seed_mem(
        &storage,
        MemoryScopeKind::Global,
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
        MemoryScopeKind::Thread,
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
