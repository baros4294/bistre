use super::super::*;
use crate::{MoneyMicros, compaction};
use bistre_protocol::{GoalStatus, ProviderDialect, TrustPreset};
use serde_json::json;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn append_turn(
    storage: &StorageHandle,
    thread_id: &str,
    parent: Option<String>,
    role: NodeRole,
    content: &str,
    meta: Option<String>,
) -> Result<String, Box<dyn std::error::Error>> {
    Ok(storage
        .append_node(thread_id.to_owned(), parent, role, content.to_owned(), meta)?
        .id)
}

fn openai_replay_ctx(thread_id: &str, prompt: &str) -> crate::replay_policy::ReplayContext {
    crate::replay_policy::ReplayContext::new(
        ProviderDialect::OpenAi,
        "p1",
        "test-chat-model",
        prompt,
        "",
        Some(thread_id),
    )
}

fn append_exchange(
    storage: &StorageHandle,
    thread_id: &str,
    parent: Option<String>,
    user_text: &str,
    user_meta: Option<String>,
    reply_text: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    let u = append_turn(
        storage,
        thread_id,
        parent,
        NodeRole::User,
        user_text,
        user_meta,
    )?;
    append_turn(
        storage,
        thread_id,
        Some(u),
        NodeRole::Assistant,
        reply_text,
        None,
    )
}

#[test]
fn goal_check_respects_plan_mode_trust_off_and_bg_wakeups() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_gate.sqlite"))?;
    let wire = vec![crate::WireTool::openai(
        crate::goal::GOAL_COMPLETE,
        "",
        crate::WireSchema::default_object(),
    )];

    let plan = storage.create_thread(None, "Plan", ThreadMode::Plan, None, None)?;
    crate::goal::set_objective(&storage, &plan.id, "Ship plan")?;
    let p_a = append_exchange(
        &storage,
        &plan.id,
        None,
        "Go",
        Some(crate::goal::human_turn_meta()),
        "Plan",
    )?;
    let mut plan_cat = crate::agent_tools::ActiveToolCatalog {
        trust_preset: TrustPreset::GuidedCraft,
        ..Default::default()
    };
    crate::goal::offer(&mut plan_cat, &storage, &plan.id, ThreadMode::Plan);
    assert_eq!(plan_cat.canonical_schemas.len(), 0);
    let mut buf = String::new();
    assert!(!crate::goal::append_prompt(
        &storage,
        &plan.id,
        ThreadMode::Plan,
        TrustPreset::GuidedCraft,
        &wire,
        &mut buf
    ));
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &plan.id, &p_a, true, false, false)?,
        None
    );

    let act = storage.create_thread(None, "Act", ThreadMode::Act, None, None)?;
    crate::goal::set_objective(&storage, &act.id, "--checks 2 Finish")?;
    assert!(!crate::goal::append_prompt(
        &storage,
        &act.id,
        ThreadMode::Act,
        TrustPreset::Off,
        &wire,
        &mut buf
    ));
    let mut leaf = append_exchange(
        &storage,
        &act.id,
        None,
        "Go",
        Some(crate::goal::human_turn_meta()),
        "A1",
    )?;
    let mut settings = storage.load_settings()?;
    settings.trust_preset = TrustPreset::Off;
    storage.save_settings(settings.clone())?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        None
    );
    settings.trust_preset = TrustPreset::GuidedCraft;
    storage.save_settings(settings)?;

    let bg = json!({ "bg_task_wakeup": true, "origin": "bg_task_wakeup" }).to_string();
    let steer = json!({ "steered_mid_run": true, "origin": "steering" }).to_string();
    for (msg, meta, reply) in [
        (
            crate::goal::GOAL_CHECK_PROMPT,
            Some(crate::goal::check_meta("r1")),
            "A2",
        ),
        ("[Background task done]", Some(bg), "A3"),
        ("Steer note", Some(steer), "A4"),
    ] {
        leaf = append_exchange(&storage, &act.id, Some(leaf), msg, meta, reply)?;
    }
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        Some(2)
    );
    Ok(())
}

#[test]
fn goal_check_requires_goal_complete_wire_tool_and_resets_on_human_turn() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_wire.sqlite"))?;
    let wire_openai = vec![crate::WireTool::openai(
        crate::goal::GOAL_COMPLETE,
        "",
        crate::WireSchema::default_object(),
    )];
    let wire_custom = vec![crate::WireTool::custom_openai(
        crate::goal::GOAL_COMPLETE,
        "",
        crate::WireSchema::default_object(),
    )];
    let wire_without = vec![crate::WireTool::openai(
        "read",
        "",
        crate::WireSchema::default_object(),
    )];
    assert!(crate::goal::tools_wire_has_goal_complete(&wire_openai));
    assert!(crate::goal::tools_wire_has_goal_complete(&wire_custom));
    assert!(!crate::goal::tools_wire_has_goal_complete(&wire_without));

    let act = storage.create_thread(None, "Act", ThreadMode::Act, None, None)?;
    crate::goal::set_objective(&storage, &act.id, "--checks 2 Finish")?;
    let mut buf = String::new();
    assert!(!crate::goal::append_prompt(
        &storage,
        &act.id,
        ThreadMode::Act,
        TrustPreset::GuidedCraft,
        &wire_without,
        &mut buf
    ));
    let mut leaf = append_exchange(
        &storage,
        &act.id,
        None,
        "Go",
        Some(crate::goal::human_turn_meta()),
        "A1",
    )?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, false, false, false)?,
        None
    );
    for reply in ["A2", "A3"] {
        leaf = append_exchange(
            &storage,
            &act.id,
            Some(leaf),
            crate::goal::GOAL_CHECK_PROMPT,
            Some(crate::goal::check_meta("r1")),
            reply,
        )?;
    }
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        None
    );
    leaf = append_exchange(
        &storage,
        &act.id,
        Some(leaf),
        "New human ask",
        Some(crate::goal::human_turn_meta()),
        "A4",
    )?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, &act.id, &leaf, true, false, false)?,
        Some(1)
    );
    Ok(())
}

#[test]
fn goal_live_toggle_off_stops_goal_cleanly() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_toggle.sqlite"))?;
    let act = storage.create_thread(None, "Act", ThreadMode::Act, None, None)?;
    crate::goal::set_objective(&storage, &act.id, "--checks 2 Finish")?;
    let u = append_turn(
        &storage,
        &act.id,
        None,
        NodeRole::User,
        "Go",
        Some(crate::goal::human_turn_meta()),
    )?;
    let leaf = append_turn(&storage, &act.id, Some(u), NodeRole::Assistant, "A1", None)?;
    let (tx, _rx) = broadcast::channel::<crate::BroadcastEvent>(8);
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
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_hash.sqlite"))?;
    let thread = storage.create_thread(None, "Hash", ThreadMode::Act, None, None)?;
    let u_id = append_turn(
        &storage,
        &thread.id,
        None,
        NodeRole::User,
        "Build parser",
        Some(crate::goal::human_turn_meta()),
    )?;
    let (_, _, prompt_none) = load_turn_context(&storage, &thread.id, &u_id, "Frozen base")?;
    let hash_none = openai_replay_ctx(&thread.id, &prompt_none).system_hash;

    crate::goal::set_objective(&storage, &thread.id, "Goal A")?;
    let (mut history, mode, prompt_a) =
        load_turn_context(&storage, &thread.id, &u_id, "Frozen base")?;
    assert!(!prompt_a.contains("[Goal for this chat]"));
    let target = openai_replay_ctx(&thread.id, &prompt_a);
    assert_eq!(hash_none, target.system_hash);

    let wire = vec![crate::WireTool::openai(
        crate::goal::GOAL_COMPLETE,
        "",
        crate::WireSchema::default_object(),
    )];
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

    let a_meta = json!({
        "origin": {
            "dialect": "openai", "provider_id": "p1", "model_id": "test-chat-model",
            "system_hash": target.system_hash, "tools_hash": target.tools_hash
        },
        "server_state": { "response_id": "resp-1", "store_enabled": true }
    });
    let a_id = append_turn(
        &storage,
        &thread.id,
        Some(u_id),
        NodeRole::Assistant,
        "Started",
        Some(a_meta.to_string()),
    )?;
    let next_user_id = append_turn(
        &storage,
        &thread.id,
        Some(a_id),
        NodeRole::User,
        "Continue",
        Some(crate::goal::human_turn_meta()),
    )?;
    let (mut chain_hist, _, _) =
        load_turn_context(&storage, &thread.id, &next_user_id, "Frozen base")?;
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
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_life.sqlite"))?;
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
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_prompt.sqlite"))?;
    let wire = vec![crate::WireTool::openai(
        crate::goal::GOAL_COMPLETE,
        "",
        crate::WireSchema::default_object(),
    )];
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
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("goal_bound.sqlite"))?;
    let thread = storage.create_thread(None, "Goal", ThreadMode::Act, None, None)?;
    let tid = thread.id.as_str();
    let mut leaf = append_turn(&storage, tid, None, NodeRole::User, "Go", None)?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        None
    );
    crate::goal::set_objective(&storage, tid, "Finish")?;
    for step in 1..=u32::try_from(crate::goal::MAX_GOAL_CHECKS).unwrap_or(3) {
        leaf = append_turn(&storage, tid, Some(leaf), NodeRole::Assistant, "Step", None)?;
        assert_eq!(
            crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
            Some(step)
        );
        leaf = append_turn(
            &storage,
            tid,
            Some(leaf),
            NodeRole::User,
            crate::goal::GOAL_CHECK_PROMPT,
            Some(crate::goal::check_meta("r1")),
        )?;
    }
    leaf = append_turn(&storage, tid, Some(leaf), NodeRole::Assistant, "Step", None)?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        None
    );
    leaf = append_turn(&storage, tid, Some(leaf), NodeRole::User, "More", None)?;
    leaf = append_turn(&storage, tid, Some(leaf), NodeRole::Assistant, "Step", None)?;
    assert_eq!(
        crate::goal::check_due_with_policy(&storage, tid, &leaf, true, false, false)?,
        Some(1)
    );
    Ok(())
}
