//! Structural and round-trip invariants for the 47 secondary binary RPCs (`BinExtra`).

use std::collections::HashSet;

use bistre_protocol::BinaryRpcPayload;

use crate::InProcessEngine;
use crate::engine::bin_rpc::{
    binary_rpc_handler_names, extra_binary_rpc_handler_names, try_dispatch_binary_rpc,
};
use crate::engine::engine_rpc::{bin_extra_rpc_method_names, json_rpc_handler_names};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Verifies `EXTRA_BINARY_RPC_HANDLERS` has 39 unique entries matching every `BinExtra` method
/// across the RPC tables, is strictly disjoint from `BINARY_RPC_HANDLERS`, and is excluded from
/// the shipped JSON dispatch table when `desktop-ipc` is disabled.
#[test]
fn extra_binary_rpc_table_matches_bin_extra_wire_tags_is_disjoint() {
    let extra_names = extra_binary_rpc_handler_names();
    let extra_set: HashSet<&str> = extra_names.iter().copied().collect();
    assert_eq!(
        extra_set.len(),
        extra_names.len(),
        "duplicate entry in EXTRA_BINARY_RPC_HANDLERS"
    );
    assert_eq!(
        extra_set.len(),
        47,
        "expected 47 secondary binary RPCs in EXTRA_BINARY_RPC_HANDLERS"
    );

    let tagged_names = bin_extra_rpc_method_names();
    let tagged_set: HashSet<&str> = tagged_names.iter().copied().collect();
    assert_eq!(
        tagged_set.len(),
        tagged_names.len(),
        "duplicate BinExtra tag across RPC tables"
    );
    assert_eq!(
        extra_set, tagged_set,
        "EXTRA_BINARY_RPC_HANDLERS drifted from BinExtra RPC table tags"
    );

    let core_set: HashSet<&str> = binary_rpc_handler_names().into_iter().collect();
    let core_overlap: Vec<&str> = extra_set.intersection(&core_set).copied().collect();
    assert!(
        core_overlap.is_empty(),
        "EXTRA_BINARY_RPC_HANDLERS overlaps BINARY_RPC_HANDLERS: {core_overlap:?}"
    );

    let json_set: HashSet<&str> = json_rpc_handler_names().into_iter().collect();
    let core_json_overlap: Vec<&str> = core_set.intersection(&json_set).copied().collect();
    assert!(
        core_json_overlap.is_empty(),
        "BINARY_RPC_HANDLERS overlaps JSON dispatch table: {core_json_overlap:?}"
    );

    #[cfg(not(feature = "desktop-ipc"))]
    {
        let extra_json_overlap: Vec<&str> = extra_set.intersection(&json_set).copied().collect();
        assert!(
            extra_json_overlap.is_empty(),
            "BinExtra methods must not be registered in shipped JSON dispatch table: {extra_json_overlap:?}"
        );
    }

    #[cfg(feature = "desktop-ipc")]
    {
        let missing_for_ipc: Vec<&str> = extra_set.difference(&json_set).copied().collect();
        assert!(
            missing_for_ipc.is_empty(),
            "BinExtra methods must remain in JSON dispatch when desktop-ipc is enabled: {missing_for_ipc:?}"
        );
    }
}

/// Verifies all 38 secondary binary RPCs reject malformed params with `detail_code = "rpc_params"`
/// and round-trip cleanly through `try_dispatch_binary_rpc`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn extra_binary_rpcs_reject_malformed_params_round_trip() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;

    for method in extra_binary_rpc_handler_names() {
        let res = try_dispatch_binary_rpc(engine.as_ref(), method, "\"not arguments\"").await;
        let err = res
            .ok_or_else(|| format!("expected binary handler for {method}"))?
            .err();
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("rpc_params"),
            "{method}"
        );
    }

    let cases = [
        ("storage_stats", "[]"),
        ("wallet_spend_breakdown", "[0]"),
        ("list_storage_files", ""),
        ("list_unread_done_summary", "null"),
        ("power_guard_status", "[]"),
        ("pending_tool_approvals", "[]"),
        ("list_app_skills", "[]"),
        ("list_cron_jobs", "[]"),
        ("list_memory_entries", "[null]"),
        ("search_nodes", r#"["hello",null,5]"#),
        ("list_skills_state", "[null]"),
        ("set_android_power_state", "[true,true]"),
        ("local_stt_status", "[]"),
    ];
    for (method, params) in cases {
        let payload = try_dispatch_binary_rpc(engine.as_ref(), method, params)
            .await
            .ok_or_else(|| format!("missing binary handler for {method}"))??;
        assert!(
            matches!(payload, BinaryRpcPayload::RpcBytes(ref bytes) if !bytes.is_empty()),
            "expected non-empty RpcBytes payload for {method}"
        );
    }

    let thread = engine
        .create_thread(
            None,
            "BinExtra roundtrip".to_owned(),
            crate::ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let draft_payload = try_dispatch_binary_rpc(
        engine.as_ref(),
        "save_draft",
        &serde_json::json!([thread.id, "unsent draft"]).to_string(),
    )
    .await
    .ok_or("missing save_draft binary handler")??;
    assert!(matches!(
        draft_payload,
        BinaryRpcPayload::RpcBytes(ref bytes) if !bytes.is_empty()
    ));

    let todo_payload = try_dispatch_binary_rpc(
        engine.as_ref(),
        "create_todo",
        &serde_json::json!([{
            "thread_id": thread.id,
            "title": "Binary todo",
            "details": "roundtrip",
            "status": "pending",
            "priority": 1
        }])
        .to_string(),
    )
    .await
    .ok_or("missing create_todo binary handler")??;
    assert!(matches!(
        todo_payload,
        BinaryRpcPayload::RpcBytes(ref bytes) if !bytes.is_empty()
    ));
    let created = engine
        .list_todos_for_branch(thread.id.clone(), None)
        .await?
        .into_iter()
        .next()
        .ok_or("expected created todo")?;
    let updated_payload = try_dispatch_binary_rpc(
        engine.as_ref(),
        "update_todo",
        &serde_json::json!([created.id, {"status": "completed"}]).to_string(),
    )
    .await
    .ok_or("missing update_todo binary handler")??;
    assert!(matches!(
        updated_payload,
        BinaryRpcPayload::RpcBytes(ref bytes) if !bytes.is_empty()
    ));

    let run = engine
        .storage
        .create_agent_run(bistre_storage::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: crate::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    let steps_payload = try_dispatch_binary_rpc(
        engine.as_ref(),
        "list_run_steps",
        &serde_json::json!([run.id]).to_string(),
    )
    .await
    .ok_or("missing list_run_steps binary handler")??;
    assert!(matches!(
        steps_payload,
        BinaryRpcPayload::RpcBytes(ref bytes) if bytes == &[0, 0, 0, 0]
    ));
    Ok(())
}
