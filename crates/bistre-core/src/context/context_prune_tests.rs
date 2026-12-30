use serde_json::json;

use super::*;

#[test]
fn context_prune_is_absent_below_threshold_and_offered_at_30_percent() {
    let mut cat = ActiveToolCatalog {
        trust_preset: TrustPreset::GuidedCraft,
        ..ActiveToolCatalog::default()
    };
    assert!(!offer(
        &mut cat,
        ThreadMode::Act,
        20_000,
        Some(100_000),
        false
    ));
    assert_eq!(cat.canonical_schemas, [] as [crate::WireFunctionDef; 0]);

    assert!(offer(
        &mut cat,
        ThreadMode::Act,
        30_000,
        Some(100_000),
        false
    ));
    assert_eq!(cat.canonical_schemas.len(), 1);
    assert_eq!(
        cat.canonical_schemas.first().map(|s| s.name.as_ref()),
        Some(CONTEXT_PRUNE)
    );
}

#[test]
fn schema_is_cached_and_matches_expected_tool_definition() -> Result<(), serde_json::Error> {
    let first = schema();
    let second = schema();
    assert_eq!(first, second);
    assert_eq!(first.name.as_ref(), CONTEXT_PRUNE);
    let params: Value = serde_json::from_str(first.parameters.as_str())?;
    assert_eq!(
        params
            .pointer("/properties/action/enum/0")
            .and_then(Value::as_str),
        Some("mask")
    );
    assert_eq!(
        params.pointer("/required/0").and_then(Value::as_str),
        Some("action")
    );
    Ok(())
}

fn seed_tool_mask_thread(
    storage: &StorageHandle,
) -> Result<(String, NodeRecord, NodeRecord), Box<dyn std::error::Error>> {
    let thread = storage.create_thread(None, "mask", ThreadMode::Act, None, None)?;
    let u = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Read".to_owned(),
        None,
    )?;
    let a_meta = json!({
        "tool_calls": [{ "call_id": "call-read-1", "name": "read", "arguments_json": "{}" }]
    });
    let a = storage.append_node(
        thread.id.clone(),
        Some(u.id),
        NodeRole::Assistant,
        String::new(),
        Some(a_meta.to_string()),
    )?;
    let t_meta = json!({
        "tool_result": {
            "call_id": "call-read-1",
            "name": "read",
            "is_error": false,
            "media_attachments": [{
                "id": "att-1",
                "mime_type": "image/png",
                "filename": "shot.png",
                "byte_len": 1024,
                "sha256": "abc"
            }]
        }
    });
    let tool = storage.append_node(
        thread.id.clone(),
        Some(a.id),
        NodeRole::Tool,
        "large file body ".repeat(200),
        Some(t_meta.to_string()),
    )?;
    let summary = storage.append_node(
        thread.id.clone(),
        Some(tool.id.clone()),
        NodeRole::System,
        "System note".to_owned(),
        None,
    )?;
    Ok((thread.id, tool, summary))
}

#[test]
fn mask_supports_tool_nodes_preserving_call_id_and_reports_rejected()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("mask.sqlite"))?;
    let (thread_id, tool, summary) = seed_tool_mask_thread(&storage)?;
    let out = dispatch(
        &storage,
        &thread_id,
        &json!({ "action": "mask", "node_ids": [tool.id, "missing-node", summary.id] }),
    )?;
    assert!(out.ok);
    let payload: Value = serde_json::from_str(&out.output_text)?;
    assert_eq!(payload.pointer("/masked_ids/0"), Some(&json!(tool.id)));
    assert_eq!(payload.get("reversible"), Some(&json!(true)));
    let rejected = payload
        .get("rejected")
        .and_then(Value::as_array)
        .ok_or("missing rejected")?;
    assert_eq!(rejected.len(), 2);
    assert!(rejected.iter().any(|r| {
        r.get("id") == Some(&json!("missing-node")) && r.get("reason") == Some(&json!("not_found"))
    }));
    assert!(rejected.iter().any(|r| {
        r.get("id") == Some(&json!(summary.id))
            && r.get("reason") == Some(&json!("unsupported_role"))
    }));
    let stored_nodes = storage.list_nodes(&thread_id)?;
    let stored_tool = stored_nodes
        .iter()
        .find(|n| n.id == tool.id)
        .ok_or("stored tool")?;
    assert!(stored_tool.content.starts_with("large file body"));
    let masked_set = load_masked_tools(&storage, &thread_id)?;
    let no_hint = apply_masked_tools(stored_nodes.clone(), &masked_set, false);
    let masked_no_hint = no_hint
        .iter()
        .find(|n| n.id == tool.id)
        .ok_or("masked tool")?;
    assert!(masked_no_hint.content.contains(&tool.id));
    assert!(!masked_no_hint.content.contains("history_open"));
    let parsed_meta =
        crate::replay_policy::parse_turn_wire_meta(masked_no_hint.provider_meta_json.as_deref());
    let tr = parsed_meta.tool_result.ok_or("preserved tool_result")?;
    assert_eq!(tr.call_id, "call-read-1");
    assert_eq!(tr.name, "read");
    assert_eq!(tr.media_attachments.len(), 0);
    let with_hint = apply_masked_tools(stored_nodes, &masked_set, true);
    let masked_with_hint = with_hint
        .iter()
        .find(|n| n.id == tool.id)
        .ok_or("masked hint")?;
    assert!(masked_with_hint.content.contains("history_open"));
    Ok(())
}

fn append_tool_turn(
    storage: &StorageHandle,
    tid: &str,
    parent: Option<String>,
    idx: u32,
    tool_repeat: usize,
) -> Result<(NodeRecord, NodeRecord), Box<dyn std::error::Error>> {
    let u = storage.append_node(
        tid.to_owned(),
        parent,
        NodeRole::User,
        format!("Inspect file {idx}"),
        None,
    )?;
    let call_id = format!("call-{idx}");
    let a = storage.append_node(
        tid.to_owned(),
        Some(u.id),
        NodeRole::Assistant,
        String::new(),
        Some(
            json!({
                "tool_calls": [{ "call_id": call_id, "name": "read", "arguments_json": "{}" }]
            })
            .to_string(),
        ),
    )?;
    let tool = storage.append_node(
        tid.to_owned(),
        Some(a.id),
        NodeRole::Tool,
        format!("chunk-{idx} ").repeat(tool_repeat),
        Some(
            json!({
                "tool_result": { "call_id": call_id, "name": "read", "is_error": false }
            })
            .to_string(),
        ),
    )?;
    let reply = storage.append_node(
        tid.to_owned(),
        Some(tool.id.clone()),
        NodeRole::Assistant,
        format!("Finished turn {idx}"),
        None,
    )?;
    Ok((tool, reply))
}

#[test]
fn single_shot_prune_preserves_tool_pairing_and_stops_at_target_budget()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prune_budget.sqlite"))?;
    let thread = storage.create_thread(None, "Long chat", ThreadMode::Act, None, None)?;
    let (tool1, r1) = append_tool_turn(&storage, &thread.id, None, 1, 250)?;
    let (tool2, r2) = append_tool_turn(&storage, &thread.id, Some(r1.id), 2, 250)?;
    let (tool3, r3) = append_tool_turn(&storage, &thread.id, Some(r2.id), 3, 250)?;

    let before = crate::context_breakdown::branch_context_breakdown(
        &storage,
        None,
        &thread.id,
        &r3.id,
        "",
        &|_| None,
    )?;
    // Target budget allows masking only tool1 (not tool2), keeping turn 3 intact.
    let target = before.total_sent().saturating_sub(200);
    let res = prune_thread_context(&storage, None, &thread.id, 1, Some(target), &|_| None)?;

    assert!(res.pruned);
    assert!(res.reached_target);
    assert!(res.tokens_after <= target);
    assert_eq!(res.masked_tool_count, 1);
    assert_eq!(res.excluded_node_count, 0);
    assert_eq!(res.handoff_summary, None);

    let masked = load_masked_tools(&storage, &thread.id)?;
    assert_eq!(masked, vec![tool1.id.clone()]);
    assert!(!masked.contains(&tool2.id));
    assert!(!masked.contains(&tool3.id));

    // Immutable SQLite DAG history stays 100% intact.
    let raw_tool1 = storage
        .get_node(&thread.id, &tool1.id)?
        .ok_or("raw tool1")?;
    assert!(raw_tool1.content.starts_with("chunk-1 "));

    // Projected history preserves tool_result call_id/name/is_error pairing.
    let projected = crate::turn_context::project_turn_history(&storage, &thread.id, &r3.id, true)?;
    let proj_tool1 = projected
        .iter()
        .find(|n| n.id == tool1.id)
        .ok_or("projected tool1")?;
    let meta = crate::replay_policy::parse_turn_wire_meta(proj_tool1.provider_meta_json.as_deref());
    let tr = meta.tool_result.ok_or("tool_result preserved")?;
    assert_eq!(tr.call_id, "call-1");
    assert_eq!(tr.name, "read");
    assert!(!tr.is_error);
    Ok(())
}

#[test]
fn single_shot_prune_excludes_older_turns_and_returns_handoff_when_over_budget()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prune_handoff.sqlite"))?;
    let thread = storage.create_thread(None, "Deep dive", ThreadMode::Act, None, None)?;
    let u1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "older context ".repeat(180),
        None,
    )?;
    let a1 = storage.append_node(
        thread.id.clone(),
        Some(u1.id.clone()),
        NodeRole::Assistant,
        "older answer ".repeat(180),
        None,
    )?;
    let u2 = storage.append_node(
        thread.id.clone(),
        Some(a1.id.clone()),
        NodeRole::User,
        "recent question ".repeat(120),
        None,
    )?;
    let _a2 = storage.append_node(
        thread.id.clone(),
        Some(u2.id),
        NodeRole::Assistant,
        "recent answer ".repeat(120),
        None,
    )?;

    // Impossibly tight budget forces turn exclusion AND handoff summary fallback.
    let res = prune_thread_context(&storage, None, &thread.id, 1, Some(10), &|_| None)?;

    assert!(res.pruned);
    assert!(!res.reached_target);
    assert!(res.tokens_after < res.tokens_before);
    assert_eq!(res.excluded_node_count, 2);
    let excluded = crate::context_exclusion::load(&storage, &thread.id)?;
    assert!(excluded.contains(&u1.id));
    assert!(excluded.contains(&a1.id));
    let summary = res.handoff_summary.ok_or("handoff summary")?;
    assert!(summary.contains("Deep dive"));
    assert!(summary.contains("recent question"));
    Ok(())
}

#[test]
fn prune_pass2_avoids_double_subtracting_masked_tools_and_ignores_failed_assistant_exclusions()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("prune_pass2_accounting.sqlite"))?;
    let thread = storage.create_thread(None, "Accounting", ThreadMode::Act, None, None)?;
    let (tool1, r1) = append_tool_turn(&storage, &thread.id, None, 1, 220)?;
    let (tool2, r2) = append_tool_turn(&storage, &thread.id, Some(r1.id), 2, 220)?;
    let (_tool3, r3) = append_tool_turn(&storage, &thread.id, Some(r2.id), 3, 40)?;

    let before = crate::context_breakdown::build_invariant_breakdown(
        &storage,
        None,
        &thread.id,
        &r3.id,
        &|_| None,
    )?;
    let full_history =
        crate::turn_context::project_turn_history(&storage, &thread.id, &r3.id, true)?;
    let eligible_tokens: u64 = full_history
        .iter()
        .take(full_history.len().saturating_sub(4))
        .map(|n| crate::compaction::estimate_node_tokens_for_model(n, None))
        .sum();
    // Target equals the remaining overhead + turn 3 plus a small buffer, forcing pass 1 to mask
    // tool1+tool2 AND pass 2 to exclude both turn 1 and turn 2 without double-subtracting tool1.
    let target = before
        .base
        .total_sent()
        .saturating_sub(eligible_tokens)
        .saturating_add(25);
    assert!(before.base.total_sent() > target);

    let res = prune_thread_context(&storage, None, &thread.id, 1, Some(target), &|_| None)?;
    assert!(res.pruned);
    assert!(
        res.reached_target,
        "expected tokens_after <= target: {res:?}"
    );
    assert!(res.tokens_after <= target);
    assert_eq!(res.masked_tool_count, 2);
    assert!(res.excluded_node_count >= 4);
    let masked = load_masked_tools(&storage, &thread.id)?;
    assert!(masked.contains(&tool1.id) && masked.contains(&tool2.id));

    // When assistant exclusion fails, paired tool tokens must not be subtracted from estimated.
    let fail_thread = storage.create_thread(None, "FailExclude", ThreadMode::Act, None, None)?;
    let (_t, r) = append_tool_turn(&storage, &fail_thread.id, None, 1, 80)?;
    let mut history =
        crate::turn_context::project_turn_history(&storage, &fail_thread.id, &r.id, true)?;
    for node in &mut history {
        node.id = format!("missing-{}", node.id);
    }
    let node_tokens: Vec<u64> = history
        .iter()
        .map(|n| crate::compaction::estimate_node_tokens_for_model(n, None))
        .collect();
    let initial: u64 = node_tokens.iter().sum();
    let mut estimated = initial;
    let excluded = recovery::exclude_older_turns(
        &storage,
        &fail_thread.id,
        &history,
        &node_tokens,
        1,
        &mut estimated,
    );
    assert_eq!(excluded, 0);
    assert_eq!(estimated, initial);
    Ok(())
}

#[test]
fn resolve_target_tokens_keeps_internal_headroom_without_user_setting() {
    assert_eq!(
        recovery::resolve_target_tokens(95_000, Some(100_000), None),
        85_000
    );
    assert_eq!(
        recovery::resolve_target_tokens(50_000, Some(100_000), None),
        35_000
    );
    assert_eq!(recovery::resolve_target_tokens(50_000, None, None), 35_000);
    assert_eq!(
        recovery::resolve_target_tokens(95_000, Some(100_000), Some(42_000)),
        42_000
    );
}
