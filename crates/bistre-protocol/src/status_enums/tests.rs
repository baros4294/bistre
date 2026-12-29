use super::*;
use crate::{
    BackgroundTaskStatus, MemoryScopeKind, NodeRole, RunStatus, RunStepKind, SteeringLane,
    ThreadMode,
};

#[test]
fn existing_protocol_enums_fail_closed_on_unknown_strings() {
    assert_eq!(
        MemoryScopeKind::try_parse("global"),
        Some(MemoryScopeKind::Global)
    );
    assert!(MemoryScopeKind::try_parse("project").is_none());
    assert!(MemoryScopeKind::try_from("bogus").is_err());

    assert_eq!(ThreadMode::try_parse("act"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("chat"), Some(ThreadMode::Act));
    assert_eq!(ThreadMode::try_parse("plan"), Some(ThreadMode::Plan));
    assert!(ThreadMode::try_parse("unknown").is_none());
    assert!(ThreadMode::try_from("unknown").is_err());

    assert_eq!(NodeRole::try_parse("user"), Some(NodeRole::User));
    assert!(NodeRole::try_parse("moderator").is_none());
    assert!(NodeRole::try_from("").is_err());

    assert_eq!(RunStatus::try_parse("failed"), Some(RunStatus::Failed));
    assert_eq!(
        RunStatus::try_parse("awaiting_approval"),
        Some(RunStatus::WaitingApproval)
    );
    assert!(RunStatus::try_parse("unknown_status").is_none());
    assert!(RunStatus::try_from("bogus").is_err());

    assert_eq!(
        RunStepKind::try_parse("llm_call"),
        Some(RunStepKind::LlmCall)
    );
    assert!(RunStepKind::try_parse("bogus_step").is_none());

    assert_eq!(
        SteeringLane::try_parse("follow_up"),
        Some(SteeringLane::FollowUp)
    );
    assert!(SteeringLane::try_parse("priority").is_none());

    assert_eq!(
        BackgroundTaskStatus::try_parse("failed"),
        Some(BackgroundTaskStatus::Failed)
    );
    assert!(BackgroundTaskStatus::try_parse("stuck").is_none());
}

#[test]
fn closed_status_enums_roundtrip_and_fail_closed() {
    assert_eq!(
        RunStepStatus::try_parse(RunStepStatus::RetryAuthorized.as_str()),
        Some(RunStepStatus::RetryAuthorized)
    );
    assert!(RunStepStatus::try_parse("unknown").is_none());
    assert!(RunStepStatus::try_from("").is_err());

    let failed = CronJobStatus::failed_with_detail("  diag.provider.request_failed  ");
    assert_eq!(
        CronJobStatus::try_parse(&failed.to_storage_string()),
        Some(CronJobStatus::Failed(Some(
            "diag.provider.request_failed".to_owned()
        )))
    );
    assert!(CronJobStatus::try_parse("failed:").is_none());
    assert!(CronJobStatus::try_parse("failed:   ").is_none());
    assert!(CronJobStatus::try_parse("bogus").is_none());
    assert!(CronJobStatus::try_from("").is_err());

    assert_eq!(
        SubagentMailboxSender::try_parse("parent"),
        Some(SubagentMailboxSender::Parent)
    );
    assert_eq!(SubagentMailboxSender::Parent.to_string(), "parent");
    assert!(SubagentMailboxSender::try_parse("system").is_none());

    assert_eq!(
        SubagentMailboxDeliveryMode::try_parse("next_step"),
        Some(SubagentMailboxDeliveryMode::NextStep)
    );
    assert_eq!(
        SubagentMailboxDeliveryMode::NextStep.to_string(),
        "next_step"
    );
    assert!(SubagentMailboxDeliveryMode::try_parse("queued").is_none());

    assert_eq!(
        WalletLedgerStatus::try_parse("reconciled"),
        Some(WalletLedgerStatus::Reconciled)
    );
    assert!(WalletLedgerStatus::try_parse("pending").is_none());
}
