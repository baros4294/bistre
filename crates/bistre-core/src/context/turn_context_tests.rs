use super::*;
use crate::{MoneyMicros, compaction};
use serde_json::{Value, json};

#[path = "goal_turn_tests.rs"]
mod goal_tests;

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// A daily or per-chat limit, or one that cannot be read, holds back the provider's
/// tools.
#[test]
fn any_spending_limit_counts_and_an_unreadable_one_counts_too() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("cap.sqlite"))?;
    assert!(
        spending_capped(&storage, "t1"),
        "the default daily limit counts"
    );
    let mut settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = None;
    storage.save_settings(settings)?;
    assert!(!spending_capped(&storage, "t1"));
    storage.set_kv_meta("thread_spend_limit:t1".to_owned(), "500000".to_owned())?;
    assert!(spending_capped(&storage, "t1"));
    assert!(!spending_capped(&storage, "t2"));
    storage.set_kv_meta("thread_spend_limit:t2".to_owned(), "lots".to_owned())?;
    assert!(
        spending_capped(&storage, "t2"),
        "a malformed limit fails closed"
    );
    settings = storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(1_000_000));
    storage.save_settings(settings)?;
    assert!(spending_capped(&storage, "t3"));
    Ok(())
}

fn seed_twenty_tool_calls(
    storage: &StorageHandle,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Tools", ThreadMode::Act, None, None)?;
    let mut parent = Some(
        storage
            .append_node(
                thread.id.clone(),
                None,
                NodeRole::User,
                "Run 20 reads".to_owned(),
                None,
            )?
            .id,
    );
    let payload = "line status ok: src/app.rs -> verified ".repeat(45);
    for i in 0..20 {
        let call_id = format!("call-{i}");
        let a_meta = json!({
            "tool_calls": [{
                "call_id": call_id,
                "name": "read",
                "arguments_json": format!("{{\"path\":\"src/file_{i}.rs\"}}")
            }]
        })
        .to_string();
        let a = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::Assistant,
            String::new(),
            Some(a_meta),
        )?;
        let t_meta = json!({
            "tool_result": { "call_id": call_id, "name": "read", "is_error": false }
        })
        .to_string();
        let t = storage.append_node(
            thread.id.clone(),
            Some(a.id),
            NodeRole::Tool,
            format!("step {i}: {payload}"),
            Some(t_meta),
        )?;
        parent = Some(t.id);
    }
    let leaf = storage
        .append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            "Summarize".to_owned(),
            None,
        )?
        .id;
    Ok((thread.id, leaf))
}

#[test]
fn tool_history_preserved_in_turn_projection() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("tool_hist.sqlite"))?;
    let (thread_id, leaf) = seed_twenty_tool_calls(&storage)?;

    let projected = project_turn_history_with_options(
        &storage,
        &thread_id,
        &leaf,
        TurnHistoryOptions {
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    let tools: Vec<&NodeRecord> = projected
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(tools.len(), 20);
    assert!(tools.iter().all(|n| !n.content.contains("history_open")));
    Ok(())
}

#[test]
fn context_prune_mask_in_turn_projection_preserves_tool_call_id() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("mask_proj.sqlite"))?;
    let thread = storage.create_thread(None, "Mask", ThreadMode::Act, None, None)?;
    let u1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Read log".to_owned(),
        None,
    )?;
    let a1 = storage.append_node(
        thread.id.clone(),
        Some(u1.id),
        NodeRole::Assistant,
        String::new(),
        Some(json!({ "tool_calls": [{ "call_id": "call-mask-1", "name": "read", "arguments_json": "{}" }] }).to_string()),
    )?;
    let t1 = storage.append_node(
        thread.id.clone(),
        Some(a1.id),
        NodeRole::Tool,
        "huge payload ".repeat(300),
        Some(json!({ "tool_result": { "call_id": "call-mask-1", "name": "read", "is_error": false } }).to_string()),
    )?;
    let u2 = storage.append_node(
        thread.id.clone(),
        Some(t1.id.clone()),
        NodeRole::User,
        "Next".to_owned(),
        None,
    )?;
    assert!(!history_has_client_filter(&storage, &thread.id));

    let out = crate::context_prune::dispatch(
        &storage,
        &thread.id,
        &json!({ "action": "mask", "node_ids": [t1.id] }),
    )?;
    assert!(out.ok);
    assert!(history_has_client_filter(&storage, &thread.id));

    let projected = project_turn_history(&storage, &thread.id, &u2.id, false)?;
    let masked = projected
        .iter()
        .find(|n| n.id == t1.id)
        .ok_or("masked tool")?;
    assert!(masked.content.contains("[tool output masked"));
    assert!(!masked.content.contains("history_open"));
    let meta = crate::replay_policy::parse_turn_wire_meta(masked.provider_meta_json.as_deref());
    assert_eq!(
        meta.tool_result.map(|r| r.call_id),
        Some("call-mask-1".to_owned())
    );
    Ok(())
}

fn seed_branching_export_thread(
    storage: &StorageHandle,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Branches", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Q".to_owned(),
        None,
    )?;
    let meta = json!({
        "thinking_text": "kept_thought",
        "continuation_segments": [
            { "segment_index": 0, "text_len": 12, "signature": "drop_seg_sig", "response_id": "drop_resp" },
            { "segment_index": 1, "thinking_text": "part2", "server_state": { "response_id": "drop_ss" } }
        ]
    })
    .to_string();
    let b1 = storage.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "A1".to_owned(),
        Some(meta),
    )?;
    let b2 = storage.append_node(
        thread.id.clone(),
        Some(root.id),
        NodeRole::Assistant,
        "A2".to_owned(),
        None,
    )?;
    let leaf = storage.append_node(
        thread.id.clone(),
        Some(b2.id),
        NodeRole::User,
        "Follow".to_owned(),
        None,
    )?;
    Ok((thread.id, b1.id, leaf.id))
}

#[test]
fn export_thread_round_trips_multi_branch_dag_with_continuation_segments() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_io.sqlite"))?;
    let (thread_id, b1_id, leaf_id) = seed_branching_export_thread(&storage)?;
    let single_json = storage.export_thread(&thread_id, "json")?;
    assert!(!single_json.contains("drop_seg_sig") && !single_json.contains("drop_resp"));
    assert!(!single_json.contains("drop_ss") && single_json.contains("continuation_segments"));
    let mut parsed: Value = serde_json::from_str(&single_json)?;
    if let Some(arr) = parsed
        .pointer_mut("/threads/0/nodes")
        .and_then(Value::as_array_mut)
    {
        arr.reverse();
    }
    assert_eq!(
        crate::storage_files::import_threads_json(&storage, &parsed.to_string())?,
        1
    );
    let imported = storage
        .list_threads(None)?
        .into_iter()
        .find(|t| t.id != thread_id)
        .ok_or("missing")?;
    let nodes = storage.list_nodes(&imported.id)?;
    assert_eq!(nodes.len(), 4);
    let head = imported
        .active_head_node_id
        .as_deref()
        .ok_or("missing head")?;
    let branch = storage.list_branch(&imported.id, head)?;
    let contents: Vec<&str> = branch.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, ["Q", "A2", "Follow"]);
    let a1 = nodes
        .iter()
        .find(|n| n.content == "A1")
        .ok_or("missing A1")?;
    assert!(
        a1.provider_meta_json
            .as_deref()
            .unwrap_or("")
            .contains("part2")
    );
    assert_ne!(b1_id, leaf_id);
    let cyclic = json!({
        "title": "Cycle", "mode": "act", "nodes": [
            { "id": "a", "parent_id": "b", "role": "user", "content": "1" },
            { "id": "b", "parent_id": "a", "role": "assistant", "content": "2" }
        ]
    });
    assert!(crate::storage_files::import_threads_json(&storage, &cyclic.to_string()).is_err());
    Ok(())
}

struct FoldFilterFixture {
    tid: String,
    pin_id: String,
    excl_id: String,
    tool_id: String,
    leaf_id: String,
}

fn seed_foldable_filter_thread(
    storage: &StorageHandle,
) -> Result<FoldFilterFixture, Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "Filters", ThreadMode::Act, None, None)?;
    let pin = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Pinned root".to_owned(),
        None,
    )?;
    let mut parent = Some(pin.id.clone());
    for i in 0..10 {
        let role = if i % 2 == 0 {
            NodeRole::Assistant
        } else {
            NodeRole::User
        };
        let n = storage.append_node(
            thread.id.clone(),
            parent,
            role,
            format!("turn-{i}: {}", "context ".repeat(35)),
            None,
        )?;
        parent = Some(n.id);
    }
    let excl = storage.append_node(
        thread.id.clone(),
        parent,
        NodeRole::User,
        "Exclude me".to_owned(),
        None,
    )?;
    let a_tool = storage.append_node(
        thread.id.clone(),
        Some(excl.id.clone()),
        NodeRole::Assistant,
        String::new(),
        Some(json!({ "tool_calls": [{ "call_id": "c-fold-1", "name": "read", "arguments_json": "{}" }] }).to_string()),
    )?;
    let t_tool = storage.append_node(
        thread.id.clone(),
        Some(a_tool.id),
        NodeRole::Tool,
        "big tool output ".repeat(40),
        Some(
            json!({ "tool_result": { "call_id": "c-fold-1", "name": "read", "is_error": false } })
                .to_string(),
        ),
    )?;
    let leaf = storage.append_node(
        thread.id.clone(),
        Some(t_tool.id.clone()),
        NodeRole::User,
        "Final question".to_owned(),
        None,
    )?;
    Ok(FoldFilterFixture {
        tid: thread.id,
        pin_id: pin.id,
        excl_id: excl.id,
        tool_id: t_tool.id,
        leaf_id: leaf.id,
    })
}

#[test]
fn dag_fold_preserves_pin_exclusions_masks_limits() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_fold_filters.sqlite"))?;
    let fx = seed_foldable_filter_thread(&storage)?;

    storage.set_kv_meta(
        format!("thread_context_start:{}", fx.tid),
        fx.pin_id.clone(),
    )?;
    crate::context_exclusion::set(&storage, &fx.tid, &fx.excl_id, true)?;
    crate::context_prune::dispatch(
        &storage,
        &fx.tid,
        &json!({ "action": "mask", "node_ids": [fx.tool_id] }),
    )?;

    let folded = maybe_fold_active_branch(&storage, &fx.tid, &fx.leaf_id, Some(600), 50, 999)?
        .ok_or("expected branch fold")?;
    let head = folded.to_hex().as_str().to_owned();
    assert_ne!(head, fx.leaf_id);

    let projected = project_turn_history(&storage, &fx.tid, &head, false)?;
    assert_eq!(
        projected.first().map(|n| n.id.as_str()),
        Some(fx.pin_id.as_str())
    );
    assert!(
        projected
            .iter()
            .any(crate::replay_policy::is_branch_fold_record)
    );
    assert!(projected.iter().all(|n| n.content != "Exclude me"));
    let masked = projected
        .iter()
        .find(|n| n.role == NodeRole::Tool)
        .ok_or("masked tool")?;
    assert!(masked.content.contains("[tool output masked"));
    assert_eq!(
        projected.last().map(|n| n.content.as_str()),
        Some("Final question")
    );
    Ok(())
}

#[test]
fn dag_projection_fails_closed_for_missing_node_id() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("missing_dag.sqlite"))?;
    let thread = storage.create_thread(None, "Missing", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let missing_id = "0".repeat(64);
    let err = project_turn_history(&storage, &thread.id, &missing_id, false)
        .err()
        .ok_or("expected StorageNotFound")?;
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);
    Ok(())
}

#[test]
fn auto_retryable_ignores_transient_substring_in_reason() {
    use crate::error_policy::{FailureKind, failure_error};

    let bad_req = failure_error(
        FailureKind::BadRequest,
        400,
        None,
        Some("unknown field transient_id in request"),
    );
    assert!(!is_auto_retryable(&bad_req));

    let transient = failure_error(
        FailureKind::Transient,
        400,
        None,
        Some("server is busy, please try again later"),
    );
    assert!(is_auto_retryable(&transient));

    let exact_transient = BistreError::with_http_retry(
        DiagnosticKey::ProviderRequestFailed,
        bistre_protocol::HttpRetryMeta {
            status: 400,
            transient: true,
            retry_after_ms: None,
            reason: None,
        },
    );
    assert!(is_auto_retryable(&exact_transient));

    let reason_substring = BistreError::with_http_retry(
        DiagnosticKey::ProviderRequestFailed,
        bistre_protocol::HttpRetryMeta {
            status: 400,
            transient: false,
            retry_after_ms: None,
            reason: Some("transient_invalid_argument".to_owned()),
        },
    );
    assert!(!is_auto_retryable(&reason_substring));
}

#[test]
fn maybe_fold_active_branch_remaps_pins_todos() -> TestResult {
    use bistre_protocol::CreateTodoInput;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_pins_todos.sqlite"))?;
    let fx = seed_foldable_filter_thread(&storage)?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", fx.tid),
        json!([fx.leaf_id]).to_string(),
    )?;
    let todo = storage.create_todo(CreateTodoInput {
        thread_id: fx.tid.clone(),
        title: "Keep across fold".to_owned(),
        created_at_node_id: Some(fx.leaf_id.clone()),
        ..CreateTodoInput::default()
    })?;

    let folded = maybe_fold_active_branch(&storage, &fx.tid, &fx.leaf_id, Some(600), 50, 999)?
        .ok_or("expected branch fold")?;
    let head = folded.to_hex().as_str().to_owned();
    assert_ne!(head, fx.leaf_id);

    let pinned = storage.list_pinned_nodes(&fx.tid)?;
    assert_eq!(pinned.len(), 1);
    assert_eq!(pinned.first().map(|n| n.id.as_str()), Some(head.as_str()));
    let todos = storage.list_todos(&fx.tid)?;
    assert_eq!(
        todos
            .iter()
            .find(|t| t.id == todo.id)
            .and_then(|t| t.created_at_node_id.as_deref()),
        Some(head.as_str())
    );
    Ok(())
}

#[test]
fn role_alternation_merges_user_attachments_chips() -> TestResult {
    let u1 = NodeRecord {
        id: "u1".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: "First".to_owned(),
        provider_meta_json: Some(
            json!({
                "attachments": [{ "id": "a1", "filename": "f1.png", "mime_type": "image/png" }],
                "context_attachments": [{ "kind": "file", "target": "src/a.rs", "label": "@file:src/a.rs", "content": "", "truncated": false, "ok": true }]
            })
            .to_string(),
        ),
        created_at_ms: 1,
    };
    let u2 = NodeRecord {
        id: "u2".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: Some("u1".to_owned()),
        role: NodeRole::User,
        content: "Second".to_owned(),
        provider_meta_json: Some(
            json!({
                "attachments": [{ "id": "a2", "filename": "f2.txt", "mime_type": "text/plain" }],
                "context_attachments": [{ "kind": "file", "target": "src/b.rs", "label": "@file:src/b.rs", "content": "", "truncated": false, "ok": true }]
            })
            .to_string(),
        ),
        created_at_ms: 2,
    };
    let merged = compaction::enforce_role_alternation_with(vec![u1, u2], false);
    assert_eq!(merged.len(), 1);
    let meta: Value = serde_json::from_str(
        merged
            .first()
            .and_then(|n| n.provider_meta_json.as_deref())
            .ok_or("missing merged meta")?,
    )?;
    assert_eq!(
        meta.get("attachments")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(2)
    );
    assert_eq!(
        meta.get("context_attachments")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(2)
    );
    Ok(())
}

#[test]
fn context_exclusion_preserves_leading_user_and_strict_alternation() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("excl_alt.sqlite"))?;
    let thread = storage.create_thread(None, "Alt", ThreadMode::Act, None, None)?;
    let tid = thread.id;
    let u1 = storage.append_node(tid.clone(), None, NodeRole::User, "u1".to_owned(), None)?;
    let a1 = storage.append_node(
        tid.clone(),
        Some(u1.id.clone()),
        NodeRole::Assistant,
        "a1".to_owned(),
        None,
    )?;
    let u2 = storage.append_node(
        tid.clone(),
        Some(a1.id),
        NodeRole::User,
        "u2".to_owned(),
        None,
    )?;
    let a2 = storage.append_node(
        tid.clone(),
        Some(u2.id.clone()),
        NodeRole::Assistant,
        "a2".to_owned(),
        None,
    )?;
    let u3 = storage.append_node(
        tid.clone(),
        Some(a2.id),
        NodeRole::User,
        "u3".to_owned(),
        None,
    )?;
    let empty: std::collections::HashMap<String, String> = std::collections::HashMap::new();

    for exclude_id in [&u1.id, &u2.id] {
        crate::context_exclusion::set(&storage, &tid, &u1.id, false)?;
        crate::context_exclusion::set(&storage, &tid, &u2.id, false)?;
        crate::context_exclusion::set(&storage, &tid, exclude_id, true)?;
        let projected = project_turn_history(&storage, &tid, &u3.id, false)?;

        let anth = crate::wire_history::build_anthropic_messages_with_opts(
            &projected, None, &empty, None, None, true,
        );
        assert_eq!(
            anth.first()
                .and_then(|m| m.get("role"))
                .and_then(Value::as_str),
            Some("user")
        );
        for pair in anth.windows(2) {
            assert_ne!(
                pair.first().and_then(|m| m.get("role")),
                pair.get(1).and_then(|m| m.get("role"))
            );
        }

        let gc = crate::wire_history_gemini::build_gemini_generate_contents_with_opts(
            &projected, None, &empty, None, None, true,
        );
        assert_eq!(
            gc.first()
                .and_then(|m| m.get("role"))
                .and_then(Value::as_str),
            Some("user")
        );
        for pair in gc.windows(2) {
            assert_ne!(
                pair.first().and_then(|m| m.get("role")),
                pair.get(1).and_then(|m| m.get("role"))
            );
        }
    }
    Ok(())
}

#[test]
fn history_projection_retry_after_failed_turn_orphans_zero_rows() -> TestResult {
    use bistre_protocol::CreateTodoInput;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_retry.sqlite"))?;
    let fx = seed_foldable_filter_thread(&storage)?;
    let todo = storage.create_todo(CreateTodoInput {
        thread_id: fx.tid.clone(),
        title: "Survive retry".to_owned(),
        created_at_node_id: Some(fx.leaf_id.clone()),
        completed_at_node_id: Some(fx.leaf_id.clone()),
        ..CreateTodoInput::default()
    })?;
    storage.save_workspace_checkpoint(
        fx.tid.clone(),
        None,
        Some(fx.leaf_id.clone()),
        "src/main.rs".to_owned(),
        "h0".to_owned(),
        "h1".to_owned(),
        b"before".to_vec(),
    )?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", fx.tid),
        json!([fx.leaf_id]).to_string(),
    )?;
    storage.set_kv_meta(
        format!("thread_context_start:{}", fx.tid),
        fx.pin_id.clone(),
    )?;

    // First turn compacts, then fails before thread_commit.
    let first_head = maybe_fold_active_branch(&storage, &fx.tid, &fx.leaf_id, Some(600), 50, 999)?
        .ok_or("expected first fold")?;
    let first_hex = first_head.to_hex();
    assert_ne!(first_hex.as_str(), fx.leaf_id.as_str());
    assert_eq!(
        storage
            .get_thread(&fx.tid)?
            .and_then(|t| t.active_head_node_id)
            .as_deref(),
        Some(first_hex.as_str())
    );
    assert!(storage.get_dag_ref(&fx.tid, "folded")?.is_none());

    // Retry loads committed active_head_node_id from storage and invokes maybe_fold_active_branch.
    let reloaded_head = storage
        .get_thread(&fx.tid)?
        .and_then(|t| t.active_head_node_id)
        .ok_or("missing committed active head")?;
    let second_fold =
        maybe_fold_active_branch(&storage, &fx.tid, &reloaded_head, Some(600), 50, 1000)?;
    assert!(second_fold.is_none());

    // A stale retry with the pre-fold head fails closed with a head conflict.
    let stale_err = maybe_fold_active_branch(&storage, &fx.tid, &fx.leaf_id, Some(600), 50, 1001)
        .err()
        .ok_or("expected stale head conflict")?;
    assert_eq!(stale_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        stale_err.detail_code.as_deref(),
        Some(bistre_storage::STORAGE_DETAIL_HEAD_CONFLICT)
    );

    // Every side-table row stays attached to the active branch head with zero orphans.
    let todos = storage.list_todos_for_branch(&fx.tid, Some(first_hex.as_str()))?;
    assert_eq!(
        todos
            .iter()
            .find(|t| t.id == todo.id)
            .and_then(|t| t.created_at_node_id.as_deref()),
        Some(first_hex.as_str())
    );
    let cps = storage.list_checkpoints_metadata(&fx.tid, 10)?;
    assert_eq!(
        cps.first().and_then(|c| c.node_id.as_deref()),
        Some(first_hex.as_str())
    );
    let pinned = storage.list_pinned_nodes(&fx.tid)?;
    assert_eq!(
        pinned.first().map(|n| n.id.as_str()),
        Some(first_hex.as_str())
    );
    assert_eq!(
        storage
            .get_kv_meta(&format!("thread_context_start:{}", fx.tid))?
            .as_deref(),
        Some(fx.pin_id.as_str())
    );
    Ok(())
}

#[test]
fn current_thread_reserve_paid_request_estimates_attachment_tokens_off_worker() -> TestResult {
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let engine = crate::InProcessEngine::open_for_test(
            dir.path(),
            crate::http_clients::provider_client()?,
        )?;
        let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
        let thread =
            engine
                .storage
                .create_thread(None, "ReserveOffload", ThreadMode::Act, None, None)?;
        let stored = crate::attachments::store_attachment_bytes(
            dir.path(),
            "spec.txt".to_owned(),
            "text/plain".to_owned(),
            "token estimation payload words ".repeat(120).as_bytes(),
        )?;
        let node = NodeRecord {
            id: "n_att_est".to_owned(),
            thread_id: thread.id.clone(),
            parent_id: None,
            role: NodeRole::User,
            content: "Review attached spec".to_owned(),
            provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
            created_at_ms: 0,
        };
        let provider = crate::test_support::provider(
            bistre_protocol::ProviderDialect::OpenAi,
            "http://127.0.0.1:9/v1",
        );
        let prov_adv = crate::provider_prefs::ProviderAdvancedPrefs::default();

        let (reservation, estimated_tokens) =
            assert_future_runs_on_blocking_pool(reserve_paid_request(
                &engine.storage,
                &services,
                &thread.id,
                &provider,
                &prov_adv,
                "test-chat-model",
                PromptBudget::Tokens(25),
                &[node],
                bistre_protocol::SpendPurpose::Chat,
            ))
            .await??;
        drop(reservation);

        assert!(
            estimated_tokens > 25,
            "estimated input tokens ({estimated_tokens}) must include attachment tokens"
        );
        Ok(())
    })
}

#[test]
fn force_fold_after_clearing_context_pin_absorbs_prior_fold_and_allows_delete() -> TestResult {
    use bistre_protocol::dag::unfold_branch;
    use bistre_protocol::{NodeId, NodeKind, NodePayload};

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("pin_unpin_core.sqlite"))?;
    let t = storage.create_thread(None, "PinUnpinCore", ThreadMode::Act, None, None)?;
    let mut parent = None;
    let mut ids = Vec::new();
    for i in 0..8 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let rec = storage.append_node(t.id.clone(), parent, role, format!("turn-{i}"), None)?;
        parent = Some(rec.id.clone());
        ids.push(rec.id);
    }
    let expected: Vec<String> = (0..8).map(|i| format!("turn-{i}")).collect();
    let pin_key = format!("thread_context_start:{}", t.id);
    storage.set_kv_meta(pin_key.clone(), ids.get(1).ok_or("missing turn-1")?.clone())?;

    let head1 = force_fold_active_branch(&storage, &t.id, ids.last().ok_or("missing head")?, 100)?
        .ok_or("expected first forced fold")?;
    storage.delete_kv_meta(pin_key)?;
    let head2 = force_fold_active_branch(&storage, &t.id, head1.to_hex().as_str(), 200)?
        .ok_or("expected second forced fold after clearing pin")?;

    let dag = storage.load_thread_dag(&t.id)?;
    let folds = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert!(folds.iter().any(|n| matches!(
        n.payload.as_ref(),
        NodePayload::BranchFold {
            folded_count: 6,
            ..
        }
    )));
    let unfolded: Vec<String> = unfold_branch(&dag, &head2)?
        .into_iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(unfolded, expected);

    storage.delete_node(t.id.clone(), ids.get(3).ok_or("missing turn-3")?.clone())?;
    let head3 = storage
        .get_thread(&t.id)?
        .and_then(|th| th.active_head_node_id)
        .ok_or("missing active head after delete")?;
    let dag_after = storage.load_thread_dag(&t.id)?;
    let unfolded_after: Vec<String> = unfold_branch(&dag_after, &NodeId::parse(&head3)?)?
        .into_iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.clone()),
            _ => None,
        })
        .collect();
    let expected_after: Vec<String> = expected.into_iter().filter(|m| m != "turn-3").collect();
    assert_eq!(unfolded_after, expected_after);
    Ok(())
}
