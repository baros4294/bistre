//! Unit tests for `agent::runner` recovery transitions, backoff policy, and SLOC budgets.

use super::*;
use bistre_protocol::{
    AppSettings, DiagnosticKey, MoneyMicros, RunStatus, SystemPowerEvent, ThreadMode,
    UnattendedPolicy,
};
use bistre_storage::{
    AgentRunUpdate, CreateAgentRunParams, StorageHandle, ToolExecutionIntent, ToolIntentState,
};
use std::collections::HashSet;
use std::path::Path;
use tokio::sync::broadcast;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn compute_backoff_wait_ms_respects_budget_retry_after_bounds() {
    assert_eq!(compute_backoff_wait_ms(0, None, 0, 0, 7), None);
    assert_eq!(compute_backoff_wait_ms(0, None, 60, 60, 7), None);
    assert_eq!(compute_backoff_wait_ms(0, Some(61), 0, 60, 7), None);

    let zero_hint = compute_backoff_wait_ms(0, Some(0), 0, 60, 42);
    assert!(zero_hint.is_some_and(|ms| (1_000..=1_500).contains(&ms)));

    let huge_hint = compute_backoff_wait_ms(0, Some(300), 0, 600, 42);
    assert!(huge_hint.is_some_and(|ms| (120_000..=144_000).contains(&ms)));

    let capped_to_remaining = compute_backoff_wait_ms(6, None, 595, 600, 99);
    assert!(capped_to_remaining.is_some_and(|ms| ms <= 5_000));

    assert_ne!(jitter_seed("run-a"), jitter_seed("run-b"));
}

#[test]
fn wallet_shield_block_clears_retry_after_settles_executing_intents() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("runner-wallet.db"))?;
    let (events_tx, _) = broadcast::channel(32);

    let thread = storage.create_thread(None, "Wallet settle", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(9_999_999_999)),
            ..AgentRunUpdate::default()
        },
    )?;

    storage.upsert_tool_execution_intent(ToolExecutionIntent {
        run_id: run.id.clone(),
        tool_call_id: "call_read".to_owned(),
        idempotency_key: "k-read".to_owned(),
        replay_safe: true,
        state: ToolIntentState::Executing,
        updated_at_ms: 1_000,
    })?;
    storage.upsert_tool_execution_intent(ToolExecutionIntent {
        run_id: run.id.clone(),
        tool_call_id: "call_shell".to_owned(),
        idempotency_key: "k-shell".to_owned(),
        replay_safe: false,
        state: ToolIntentState::Executing,
        updated_at_ms: 1_000,
    })?;

    let settings = AppSettings {
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(100)),
        ..AppSettings::default()
    };
    let actions = handle_power_event_at(
        &storage,
        &settings,
        &events_tx,
        SystemPowerEvent::DidResume,
        MoneyMicros::from_micros(100),
        &HashSet::new(),
        2_000,
    )?;
    assert_eq!(
        actions,
        vec![RecoveryAction::BlockedByWalletShield {
            run_id: run.id.clone(),
        }]
    );

    let updated = storage.get_agent_run(&run.id)?.ok_or("run missing")?;
    assert_eq!(updated.status, RunStatus::Failed);
    assert_eq!(updated.retry_after_ms, None);
    assert_eq!(
        updated.error_key.as_deref(),
        Some(DiagnosticKey::WalletCeilingExceeded.as_key())
    );

    let intents = storage.list_tool_execution_intents(&run.id)?;
    let read_state = intents
        .iter()
        .find(|i| i.tool_call_id == "call_read")
        .map(|i| i.state);
    let shell_state = intents
        .iter()
        .find(|i| i.tool_call_id == "call_shell")
        .map(|i| i.state);
    assert_eq!(read_state, Some(ToolIntentState::Failed));
    assert_eq!(shell_state, Some(ToolIntentState::Indeterminate));
    storage.shutdown()?;
    Ok(())
}

#[test]
fn cancelled_run_is_not_reconciled_or_resumed_after_wake() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("runner-cancel.db"))?;
    let (events_tx, _) = broadcast::channel(16);

    let thread = storage.create_thread(None, "Cancelled", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Cancelled),
            ..AgentRunUpdate::default()
        },
    )?;

    let actions = handle_power_event_at(
        &storage,
        &AppSettings::default(),
        &events_tx,
        SystemPowerEvent::DidResume,
        MoneyMicros::ZERO,
        &HashSet::new(),
        2_000,
    )?;
    assert_eq!(actions, [] as [RecoveryAction; 0]);
    let loaded = storage.get_agent_run(&run.id)?.ok_or("run missing")?;
    assert_eq!(loaded.status, RunStatus::Cancelled);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn cold_boot_settles_orphaned_waiting_approval_keeps_live_worker() -> TestResult {
    use crate::agent::cron::{CronRunOutcome, classify_run_for_cron};
    use bistre_protocol::CronJobStatus;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("runner-approval.db"))?;
    let (events_tx, _) = broadcast::channel(32);

    let orphan_thread =
        storage.create_thread(None, "OrphanApproval", ThreadMode::Act, None, None)?;
    let live_thread = storage.create_thread(None, "LiveApproval", ThreadMode::Act, None, None)?;
    let make_approval_run =
        |tid: String, call_id: &str| -> Result<String, Box<dyn std::error::Error>> {
            let run = storage.create_agent_run(CreateAgentRunParams {
                thread_id: tid,
                parent_run_id: None,
                root_node_id: None,
                mode: ThreadMode::Act,
                max_steps: 4,
                unattended_policy: UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
            storage.update_agent_run(
                run.id.clone(),
                AgentRunUpdate {
                    status: Some(RunStatus::WaitingApproval),
                    ..AgentRunUpdate::default()
                },
            )?;
            storage.upsert_tool_execution_intent(ToolExecutionIntent {
                run_id: run.id.clone(),
                tool_call_id: call_id.to_owned(),
                idempotency_key: format!("idem-{call_id}"),
                replay_safe: false,
                state: ToolIntentState::Pending,
                updated_at_ms: 1_000,
            })?;
            Ok(run.id)
        };
    let orphan_id = make_approval_run(orphan_thread.id, "call-orphan")?;
    let live_id = make_approval_run(live_thread.id.clone(), "call-live")?;

    let mut live_workers = HashSet::new();
    live_workers.insert(live_thread.id);
    let live_actions = handle_power_event_at(
        &storage,
        &AppSettings::default(),
        &events_tx,
        SystemPowerEvent::DidResume,
        MoneyMicros::ZERO,
        &live_workers,
        2_000,
    )?;
    assert_eq!(live_actions, [] as [RecoveryAction; 0]);

    let live_after_wake = storage.get_agent_run(&live_id)?.ok_or("missing live run")?;
    assert_eq!(live_after_wake.status, RunStatus::WaitingApproval);
    assert_eq!(
        classify_run_for_cron(&live_after_wake),
        CronRunOutcome::Active
    );
    let live_intents = storage.list_tool_execution_intents(&live_id)?;
    assert_eq!(
        live_intents.first().map(|i| i.state),
        Some(ToolIntentState::Pending)
    );

    let orphan_after_wake = storage.get_agent_run(&orphan_id)?.ok_or("missing orphan")?;
    assert_eq!(orphan_after_wake.status, RunStatus::Interrupted);
    assert_eq!(
        orphan_after_wake.error_key.as_deref(),
        Some(DiagnosticKey::ToolApprovalRequired.as_key())
    );
    assert_eq!(
        classify_run_for_cron(&orphan_after_wake),
        CronRunOutcome::Settled(CronJobStatus::Interrupted(Some(
            DiagnosticKey::ToolApprovalRequired.as_key().to_owned()
        )))
    );
    let orphan_intents = storage.list_tool_execution_intents(&orphan_id)?;
    assert_eq!(
        orphan_intents.first().map(|i| i.state),
        Some(ToolIntentState::Failed)
    );

    // Cold boot with empty live workers settles the previously live WaitingApproval run too.
    let cold_batch = storage.reconcile_cold_boot_atomic(3_000)?;
    assert_eq!(cold_batch.actions, [] as [RecoveryAction; 0]);
    let live_after_boot = storage.get_agent_run(&live_id)?.ok_or("missing live run")?;
    assert_eq!(live_after_boot.status, RunStatus::Interrupted);
    assert_eq!(
        live_after_boot.error_key.as_deref(),
        Some(DiagnosticKey::ToolApprovalRequired.as_key())
    );
    let cold_intents = storage.list_tool_execution_intents(&live_id)?;
    assert_eq!(
        cold_intents.first().map(|i| i.state),
        Some(ToolIntentState::Failed)
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn wallet_shield_precedes_orphaned_waiting_approval_reconciliation() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("runner-approval-wallet.db"))?;

    let thread = storage.create_thread(None, "WalletApproval", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingApproval),
            ..AgentRunUpdate::default()
        },
    )?;

    let settings = AppSettings {
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(50)),
        ..AppSettings::default()
    };
    storage.save_settings(settings)?;
    storage.record_wallet_entry_with_usage(
        Some(thread.id),
        "p".to_owned(),
        "test-chat-model".to_owned(),
        MoneyMicros::from_micros(50),
        10,
        10,
        bistre_protocol::WalletLedgerStatus::Settled,
        bistre_protocol::SpendPurpose::Chat,
    )?;
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let batch = storage.reconcile_cold_boot_atomic(now_ms)?;
    assert_eq!(
        batch.actions,
        vec![RecoveryAction::BlockedByWalletShield {
            run_id: run.id.clone(),
        }]
    );
    let updated = storage.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(updated.status, RunStatus::Failed);
    assert_eq!(
        updated.error_key.as_deref(),
        Some(DiagnosticKey::WalletCeilingExceeded.as_key())
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn runner_prod_files_stay_within_450_sloc_budget() -> TestResult {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    for rel in ["src/agent/runner.rs", "src/agent/runner/policy.rs"] {
        let src = bistre_protocol::read_bounded_to_string(&manifest.join(rel), 16 * 1024 * 1024)?;
        let sloc = count_prod_sloc(&src);
        assert!(
            (30..=450).contains(&sloc),
            "{rel}: {sloc} prod SLOC (expected 30..=450)"
        );
    }
    Ok(())
}
