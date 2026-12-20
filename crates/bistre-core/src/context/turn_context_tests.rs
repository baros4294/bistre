use super::*;
use bistre_protocol::{GoalStatus, ProviderDialect, TrustPreset};
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// A daily or per-chat limit, or one that cannot be read, holds back the provider's
/// tools.
#[test]
fn any_spending_limit_counts_and_an_unreadable_one_counts_too() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("cap.sqlite"))?;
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

#[test]
fn tool_history_uncompacted_below_context_threshold() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("tool_hist.sqlite"))?;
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
        let a = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::Assistant,
            String::new(),
            Some(
                json!({
                    "tool_calls": [{
                        "call_id": call_id,
                        "name": "read",
                        "arguments_json": format!("{{\"path\":\"src/file_{i}.rs\"}}")
                    }]
                })
                .to_string(),
            ),
        )?;
        let t = storage.append_node(
            thread.id.clone(),
            Some(a.id),
            NodeRole::Tool,
            format!("step {i}: {payload}"),
            Some(
                json!({ "tool_result": { "call_id": call_id, "name": "read", "is_error": false } })
                    .to_string(),
            ),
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

    let under_half = project_turn_history_with_options(
        &storage,
        &thread.id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(200_000),
            is_continuing: false,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    let tools_under: Vec<&NodeRecord> = under_half
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(tools_under.len(), 20);
    assert!(
        tools_under
            .iter()
            .all(|n| !n.content.contains("[tool output compacted"))
    );
    assert!(
        tools_under
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );

    let mid_continue = project_turn_history_with_options(
        &storage,
        &thread.id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(8_000),
            is_continuing: true,
            cache_ratio_permille: 500,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    assert!(
        mid_continue
            .iter()
            .filter(|n| n.role == NodeRole::Tool)
            .all(|n| !n.content.contains("[tool output compacted"))
    );

    let above_60 = project_turn_history_with_options(
        &storage,
        &thread.id,
        &leaf,
        TurnHistoryOptions {
            ctx_window: Some(8_000),
            is_continuing: false,
            cache_ratio_permille: 500,
            history_open_available: Some(false),
            ..TurnHistoryOptions::default()
        },
    )?;
    let compacted_tools: Vec<&NodeRecord> = above_60
        .iter()
        .filter(|n| n.role == NodeRole::Tool && n.content.contains("[tool output compacted"))
        .collect();
    assert!(!compacted_tools.is_empty());
    assert!(
        compacted_tools
            .iter()
            .all(|n| !n.content.contains("history_open"))
    );
    Ok(())
}

#[test]
fn context_prune_mask_in_turn_projection_preserves_tool_call_id() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("mask_proj.sqlite"))?;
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

#[test]
fn goal_check_respects_plan_mode_trust_off_and_bg_wakeups() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("goal_gate.sqlite"))?;
    let wire_openai = vec![json!({ "type": "function", "name": crate::goal::GOAL_COMPLETE })];
    let wire_custom =
        vec![json!({ "type": "function", "function": { "name": crate::goal::GOAL_COMPLETE } })];
    let wire_without = vec![json!({ "type": "function", "name": "read" })];
    assert!(crate::goal::tools_wire_has_goal_complete(&wire_openai));
    assert!(crate::goal::tools_wire_has_goal_complete(&wire_custom));
    assert!(!crate::goal::tools_wire_has_goal_complete(&wire_without));

    let plan_thread = storage.create_thread(None, "Plan", ThreadMode::Plan, None, None)?;
    crate::goal::set_objective(&storage, &plan_thread.id, "Ship plan")?;
    let p_u = storage.append_node(
        plan_thread.id.clone(),
        None,
        NodeRole::User,
        "Go".to_owned(),
        Some(crate::goal::human_turn_meta()),
    )?;
    let p_a = storage.append_node(
        plan_thread.id.clone(),
        Some(p_u.id),
        NodeRole::Assistant,
        "Plan".to_owned(),
        None,
    )?;
    let mut plan_cat = crate::agent_tools::ActiveToolCatalog {
        trust_preset: TrustPreset::GuidedCraft,
        ..Default::default()
    };
    crate::goal::offer(&mut plan_cat, &storage, &plan_thread.id, ThreadMode::Plan);
    assert!(plan_cat.canonical_schemas.is_empty());
    let mut buf = String::new();
    assert!(!crate::goal::append_prompt(
        &storage,
        &plan_thread.id,
        ThreadMode::Plan,
        TrustPreset::GuidedCraft,
        &wire_openai,
        &mut buf
    ));
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &plan_thread.id, &p_a.id, true, false, false)?,
        None
    );

    let act = storage.create_thread(None, "Act", ThreadMode::Act, None, None)?;
    crate::goal::set_objective(&storage, &act.id, "--checks 2 Finish")?;
    assert!(!crate::goal::append_prompt(
        &storage,
        &act.id,
        ThreadMode::Act,
        TrustPreset::Off,
        &wire_openai,
        &mut buf
    ));
    assert!(!crate::goal::append_prompt(
        &storage,
        &act.id,
        ThreadMode::Act,
        TrustPreset::GuidedCraft,
        &wire_without,
        &mut buf
    ));
    let mut leaf = storage
        .append_node(
            act.id.clone(),
            None,
            NodeRole::User,
            "Go".to_owned(),
            Some(crate::goal::human_turn_meta()),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A1".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, false, false, false)?,
        None
    );

    let mut settings = storage.load_settings()?;
    settings.trust_preset = TrustPreset::Off;
    storage.save_settings(settings.clone())?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        None
    );
    settings.trust_preset = TrustPreset::GuidedCraft;
    storage.save_settings(settings)?;

    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::User,
            crate::goal::GOAL_CHECK_PROMPT.to_owned(),
            Some(crate::goal::check_meta("r1")),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A2".to_owned(),
            None,
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::User,
            "[Background task done]".to_owned(),
            Some(json!({ "bg_task_wakeup": true, "origin": "bg_task_wakeup" }).to_string()),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A3".to_owned(),
            None,
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::User,
            "Steer note".to_owned(),
            Some(json!({ "steered_mid_run": true, "origin": "steering" }).to_string()),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A4".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        Some(2)
    );
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::User,
            crate::goal::GOAL_CHECK_PROMPT.to_owned(),
            Some(crate::goal::check_meta("r1")),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A5".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        None
    );

    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::User,
            "New human ask".to_owned(),
            Some(crate::goal::human_turn_meta()),
        )?
        .id;
    leaf = storage
        .append_node(
            act.id.clone(),
            Some(leaf),
            NodeRole::Assistant,
            "A6".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        Some(1)
    );

    let (tx, _rx) = broadcast::channel::<EngineEvent>(8);
    storage.set_kv_meta(
        format!("{}{}", crate::goal::PERSISTENT_KEY_PREFIX, act.id),
        "0".to_owned(),
    )?;
    let mut step_idx = 0_u32;
    let st = take_steering(
        &storage,
        &tx,
        &act.id,
        "r1",
        leaf,
        &mut step_idx,
        MoneyMicros::ZERO,
        crate::goal::GoalCheckPolicy {
            goal_complete_offered: true,
            abnormal_stop: false,
            has_active_tasks: false,
            persistent_mode: true,
        },
    );
    assert!(matches!(st, Steering::Done));
    assert_eq!(
        crate::goal::load(&storage, &act.id)?.map(|g| g.status),
        Some(GoalStatus::Stopped)
    );
    Ok(())
}

#[test]
fn goal_reminder_keeps_system_hash_immutable_and_never_mutates_user_turn() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("goal_hash.sqlite"))?;
    let thread = storage.create_thread(None, "Hash", ThreadMode::Act, None, None)?;
    let u = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Build parser".to_owned(),
        Some(crate::goal::human_turn_meta()),
    )?;
    let (_, _, prompt_none) = load_turn_context(&storage, &thread.id, &u.id, "Frozen base")?;
    let hash_none = crate::replay_policy::ReplayContext::new(
        ProviderDialect::OpenAi,
        "p1",
        "test-chat-model",
        &prompt_none,
        "",
        Some(&thread.id),
    )
    .system_hash;

    crate::goal::set_objective(&storage, &thread.id, "Goal A")?;
    let (mut history, mode, prompt_a) =
        load_turn_context(&storage, &thread.id, &u.id, "Frozen base")?;
    assert!(!prompt_a.contains("[Goal for this chat]"));
    let hash_a = crate::replay_policy::ReplayContext::new(
        ProviderDialect::OpenAi,
        "p1",
        "test-chat-model",
        &prompt_a,
        "",
        Some(&thread.id),
    )
    .system_hash;
    assert_eq!(hash_none, hash_a);

    let wire = vec![json!({ "type": "function", "name": crate::goal::GOAL_COMPLETE })];
    assert!(crate::goal::inject_goal_reminder(
        &storage,
        &thread.id,
        mode,
        TrustPreset::GuidedCraft,
        &wire,
        &mut history
    ));
    assert_eq!(history.len(), 2);
    assert_eq!(
        history.first().map(|n| n.content.as_str()),
        Some("Build parser")
    );
    assert!(history.last().is_some_and(crate::goal::is_goal_reminder));
    let alt = compaction::enforce_role_alternation_with(history, false);
    assert_eq!(alt.len(), 2);
    assert_eq!(
        alt.first().map(|n| n.content.as_str()),
        Some("Build parser")
    );

    let target = crate::replay_policy::ReplayContext::new(
        ProviderDialect::OpenAi,
        "p1",
        "test-chat-model",
        &prompt_a,
        "",
        Some(&thread.id),
    );
    let a_meta = json!({
        "origin": {
            "dialect": "openai", "provider_id": "p1", "model_id": "test-chat-model",
            "system_hash": target.system_hash, "tools_hash": target.tools_hash
        },
        "server_state": { "response_id": "resp-1", "store_enabled": true }
    });
    let a = storage.append_node(
        thread.id.clone(),
        Some(u.id),
        NodeRole::Assistant,
        "Started".to_owned(),
        Some(a_meta.to_string()),
    )?;
    let u2 = storage.append_node(
        thread.id.clone(),
        Some(a.id),
        NodeRole::User,
        "Continue".to_owned(),
        Some(crate::goal::human_turn_meta()),
    )?;
    let (mut chain_hist, _, _) = load_turn_context(&storage, &thread.id, &u2.id, "Frozen base")?;
    assert!(crate::goal::inject_goal_reminder(
        &storage,
        &thread.id,
        ThreadMode::Act,
        TrustPreset::GuidedCraft,
        &wire,
        &mut chain_hist
    ));
    let plan = crate::replay_policy::chain_plan_guarded(&chain_hist, &target, true, false)
        .ok_or("chain plan")?;
    let sent_tail = chain_hist.get(plan.first_new_index..).unwrap_or_default();
    assert!(sent_tail.iter().any(crate::goal::is_goal_reminder));
    assert!(crate::goal::has_goal_chain_drift(&storage, &thread.id, 0));
    Ok(())
}

#[test]
fn a_goal_opens_closes_with_its_summary_and_clears() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("goal_life.sqlite"))?;
    let set = crate::goal::set_objective(&storage, "t1", "  Ship the\u{7} parser \n")?;
    assert_eq!(set.map(|g| g.objective), Some("Ship the parser".to_owned()));
    assert!(crate::goal::dispatch(&storage, "t1", &json!({ "summary": "done" })).is_err());
    let out = crate::goal::dispatch(
        &storage,
        "t1",
        &json!({ "summary": "Parser shipped", "verification": "Tests pass" }),
    )?;
    assert!(out.ok);
    let goal = crate::goal::load(&storage, "t1")?.ok_or("goal kept")?;
    assert!(goal.completed);
    assert_eq!(goal.summary, "Parser shipped\n\nTests pass");
    assert!(
        crate::goal::dispatch(
            &storage,
            "t1",
            &json!({ "summary": "a", "verification": "b" })
        )
        .is_err()
    );
    assert_eq!(crate::goal::set_objective(&storage, "t1", " \n ")?, None);
    assert_eq!(crate::goal::load(&storage, "t1")?, None);
    let long = "x".repeat(crate::goal::MAX_GOAL_CHARS + 1);
    assert!(crate::goal::set_objective(&storage, "t1", &long).is_err());
    Ok(())
}

#[test]
fn only_an_open_goal_reaches_the_prompt() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("goal_prompt.sqlite"))?;
    let wire = vec![json!({ "type": "function", "name": crate::goal::GOAL_COMPLETE })];
    crate::goal::set_objective(&storage, "t1", "Port the tests")?;
    let mut prompt = "Base".to_owned();
    assert!(crate::goal::append_prompt(
        &storage,
        "t1",
        ThreadMode::Act,
        TrustPreset::GuidedCraft,
        &wire,
        &mut prompt
    ));
    assert!(prompt.starts_with("Base\n\n[Goal for this chat]\nPort the tests\n"));
    crate::goal::dispatch(
        &storage,
        "t1",
        &json!({ "summary": "a", "verification": "b" }),
    )?;
    let mut closed = String::new();
    assert!(!crate::goal::append_prompt(
        &storage,
        "t1",
        ThreadMode::Act,
        TrustPreset::GuidedCraft,
        &wire,
        &mut closed
    ));
    assert_eq!(closed, "");
    assert_eq!(
        crate::test_support::prompt_rule_breaks(crate::goal::GOAL_CHECK_PROMPT),
        Vec::<String>::new()
    );
    Ok(())
}

#[test]
fn work_checks_are_bounded_per_user_message() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("goal_bound.sqlite"))?;
    let thread = storage.create_thread(None, "Goal", ThreadMode::Act, None, None)?;
    let tid = thread.id.as_str();
    let mut leaf = storage
        .append_node(tid.to_owned(), None, NodeRole::User, "Go".to_owned(), None)?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        None
    );
    crate::goal::set_objective(&storage, tid, "Finish")?;
    for step in 1..=u32::try_from(crate::goal::MAX_GOAL_CHECKS).unwrap_or(3) {
        leaf = storage
            .append_node(
                tid.to_owned(),
                Some(leaf),
                NodeRole::Assistant,
                "Step".to_owned(),
                None,
            )?
            .id;
        assert_eq!(
            crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
            Some(step)
        );
        leaf = storage
            .append_node(
                tid.to_owned(),
                Some(leaf),
                NodeRole::User,
                crate::goal::GOAL_CHECK_PROMPT.to_owned(),
                Some(crate::goal::check_meta("r1")),
            )?
            .id;
    }
    leaf = storage
        .append_node(
            tid.to_owned(),
            Some(leaf),
            NodeRole::Assistant,
            "Step".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        None
    );
    leaf = storage
        .append_node(
            tid.to_owned(),
            Some(leaf),
            NodeRole::User,
            "More".to_owned(),
            None,
        )?
        .id;
    leaf = storage
        .append_node(
            tid.to_owned(),
            Some(leaf),
            NodeRole::Assistant,
            "Step".to_owned(),
            None,
        )?
        .id;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        Some(1)
    );
    Ok(())
}

#[test]
fn export_thread_round_trips_multi_branch_dag_with_continuation_segments() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dag_io.sqlite"))?;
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
        Some(root.id.clone()),
        NodeRole::Assistant,
        "A2".to_owned(),
        None,
    )?;
    let leaf = storage.append_node(
        thread.id.clone(),
        Some(b2.id.clone()),
        NodeRole::User,
        "Follow".to_owned(),
        None,
    )?;
    let single_json = storage.export_thread(&thread.id, "json")?;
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
        .find(|t| t.id != thread.id)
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
    assert_ne!(b1.id, leaf.id);
    let cyclic = json!({
        "title": "Cycle", "mode": "act", "nodes": [
            { "id": "a", "parent_id": "b", "role": "user", "content": "1" },
            { "id": "b", "parent_id": "a", "role": "assistant", "content": "2" }
        ]
    });
    assert!(crate::storage_files::import_threads_json(&storage, &cyclic.to_string()).is_err());
    Ok(())
}
