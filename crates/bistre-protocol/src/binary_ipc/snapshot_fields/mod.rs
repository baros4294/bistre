//! Field-level compact little-endian binary encoders and decoders shared by
//! `boot_snapshot` and `load_thread_snapshot`, split into primitives/enum tags,
//! workspace records, and thread records.

mod agent_run;
mod thread_records;
mod workspace_records;

use crate::{
    BackgroundTaskStatus, BistreResult, GoalStatus, ProviderDialect, SteeringLane, TodoProofKind,
    TodoStatus, TrustPreset, UnattendedPolicy, VaultState,
};

use super::{BinReader, BinWriter, decode_err};

pub use agent_run::{
    AGENT_RUN_PARTIAL_TEXT_MAX_CHARS, AGENT_RUN_PARTIAL_THINKING_MAX_CHARS, clip_chars,
    truncate_chars_in_place,
};
pub(crate) use agent_run::{
    read_projected_agent_run, read_projected_agent_runs, write_projected_agent_run,
    write_projected_agent_runs,
};
pub use thread_records::write_background_task;
pub use workspace_records::ProjectedProviderProfile;
pub(crate) use workspace_records::{
    read_assistant, read_assistants, read_default_models, read_health, read_projected_provider,
    read_projected_providers, read_settings, write_assistant, write_assistants,
    write_default_models, write_health, write_projected_provider, write_projected_providers,
    write_settings,
};

pub(crate) use thread_records::{
    read_background_tasks, read_chat_files, read_checkpoints, read_grounding,
    read_opt_background_task, read_opt_goal, read_opt_search_hits, read_opt_steering_message,
    read_opt_thread_summary, read_steering_message, read_steering_messages,
    read_thread_node_summary, read_todos, write_background_tasks, write_chat_files,
    write_checkpoints, write_grounding, write_opt_background_task, write_opt_goal,
    write_opt_search_hits, write_opt_steering_message, write_opt_thread_summary,
    write_steering_message, write_steering_messages, write_thread_node_summary, write_todos,
};

pub(super) const fn canonical_dialect(dialect: ProviderDialect) -> ProviderDialect {
    match dialect {
        ProviderDialect::OpenAi => ProviderDialect::OpenAi,
        ProviderDialect::GoogleGemini => ProviderDialect::GoogleGemini,
        ProviderDialect::Anthropic => ProviderDialect::Anthropic,
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => ProviderDialect::CustomOpenAi,
    }
}

pub(crate) fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    w.write_len(len)
}

pub(crate) fn write_opt_i32(w: &mut BinWriter<'_>, opt: Option<i32>) {
    w.write_opt_i32(opt);
}

pub(crate) fn read_opt_i32(r: &mut BinReader<'_>) -> BistreResult<Option<i32>> {
    r.read_opt_i32()
}

pub(crate) fn write_opt_i64(w: &mut BinWriter<'_>, opt: Option<i64>) {
    w.write_opt_i64(opt);
}

pub(crate) fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    r.read_opt_i64()
}

pub(crate) fn write_opt_bool(w: &mut BinWriter<'_>, opt: Option<bool>) {
    w.write_opt_bool(opt);
}

pub(crate) fn read_opt_bool(r: &mut BinReader<'_>) -> BistreResult<Option<bool>> {
    r.read_opt_bool()
}

pub(crate) fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    w.write_strings(items)
}

pub(crate) fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    r.read_strings()
}

pub(super) const fn encode_vault_state(state: VaultState) -> u8 {
    match state {
        VaultState::Unlocked => 0,
        VaultState::KeyMismatch => 1,
        VaultState::Corrupt => 2,
        VaultState::Locked => 3,
    }
}

pub(super) fn decode_vault_state(raw: u8) -> BistreResult<VaultState> {
    match raw {
        0 => Ok(VaultState::Unlocked),
        1 => Ok(VaultState::KeyMismatch),
        2 => Ok(VaultState::Corrupt),
        3 => Ok(VaultState::Locked),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_trust_preset(preset: TrustPreset) -> u8 {
    match preset {
        TrustPreset::Off => 0,
        TrustPreset::Strict => 1,
        TrustPreset::GuidedCraft => 2,
        TrustPreset::UnchainedSandbox => 3,
    }
}

pub(super) fn decode_trust_preset(raw: u8) -> BistreResult<TrustPreset> {
    match raw {
        0 => Ok(TrustPreset::Off),
        1 => Ok(TrustPreset::Strict),
        2 => Ok(TrustPreset::GuidedCraft),
        3 => Ok(TrustPreset::UnchainedSandbox),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_unattended_policy(policy: UnattendedPolicy) -> u8 {
    match policy {
        UnattendedPolicy::PauseAndNotify => 0,
        UnattendedPolicy::DenyTier2AndContinue => 1,
        UnattendedPolicy::SandboxWorktreeAuto => 2,
    }
}

pub(super) fn decode_unattended_policy(raw: u8) -> BistreResult<UnattendedPolicy> {
    match raw {
        0 => Ok(UnattendedPolicy::PauseAndNotify),
        1 => Ok(UnattendedPolicy::DenyTier2AndContinue),
        2 => Ok(UnattendedPolicy::SandboxWorktreeAuto),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_dialect(dialect: ProviderDialect) -> u8 {
    match canonical_dialect(dialect) {
        ProviderDialect::OpenAi => 0,
        ProviderDialect::GoogleGemini => 1,
        ProviderDialect::Anthropic => 2,
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => 3,
    }
}

pub(super) fn decode_dialect(raw: u8) -> BistreResult<ProviderDialect> {
    match raw {
        0 => Ok(ProviderDialect::OpenAi),
        1 => Ok(ProviderDialect::GoogleGemini),
        2 => Ok(ProviderDialect::Anthropic),
        3 => Ok(ProviderDialect::CustomOpenAi),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_steering_lane(lane: SteeringLane) -> u8 {
    match lane {
        SteeringLane::FollowUp => 0,
        SteeringLane::Steer => 1,
    }
}

pub(super) fn decode_steering_lane(raw: u8) -> BistreResult<SteeringLane> {
    match raw {
        0 => Ok(SteeringLane::FollowUp),
        1 => Ok(SteeringLane::Steer),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_todo_status(status: TodoStatus) -> u8 {
    match status {
        TodoStatus::Pending => 0,
        TodoStatus::InProgress => 1,
        TodoStatus::Completed => 2,
        TodoStatus::Cancelled => 3,
        TodoStatus::Unknown => 4,
    }
}

pub(super) fn decode_todo_status(raw: u8) -> BistreResult<TodoStatus> {
    match raw {
        0 => Ok(TodoStatus::Pending),
        1 => Ok(TodoStatus::InProgress),
        2 => Ok(TodoStatus::Completed),
        3 => Ok(TodoStatus::Cancelled),
        4 => Ok(TodoStatus::Unknown),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_todo_proof_kind(kind: TodoProofKind) -> u8 {
    match kind {
        TodoProofKind::Node => 0,
        TodoProofKind::File => 1,
        TodoProofKind::Command => 2,
        TodoProofKind::Url => 3,
        TodoProofKind::Note => 4,
        TodoProofKind::Unknown => 5,
    }
}

pub(super) fn decode_todo_proof_kind(raw: u8) -> BistreResult<TodoProofKind> {
    match raw {
        0 => Ok(TodoProofKind::Node),
        1 => Ok(TodoProofKind::File),
        2 => Ok(TodoProofKind::Command),
        3 => Ok(TodoProofKind::Url),
        4 => Ok(TodoProofKind::Note),
        5 => Ok(TodoProofKind::Unknown),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_background_task_status(status: BackgroundTaskStatus) -> u8 {
    match status {
        BackgroundTaskStatus::Running => 0,
        BackgroundTaskStatus::Completed => 1,
        BackgroundTaskStatus::Failed => 2,
        BackgroundTaskStatus::Killed => 3,
        BackgroundTaskStatus::Interrupted => 4,
    }
}

pub(super) fn decode_background_task_status(raw: u8) -> BistreResult<BackgroundTaskStatus> {
    match raw {
        0 => Ok(BackgroundTaskStatus::Running),
        1 => Ok(BackgroundTaskStatus::Completed),
        2 => Ok(BackgroundTaskStatus::Failed),
        3 => Ok(BackgroundTaskStatus::Killed),
        4 => Ok(BackgroundTaskStatus::Interrupted),
        _ => Err(decode_err()),
    }
}

pub(super) const fn encode_goal_status(status: GoalStatus) -> u8 {
    match status {
        GoalStatus::Active => 0,
        GoalStatus::WaitingTasks => 1,
        GoalStatus::Checking => 2,
        GoalStatus::Completed => 3,
        GoalStatus::Stopped => 4,
    }
}

pub(super) fn decode_goal_status(raw: u8) -> BistreResult<GoalStatus> {
    match raw {
        0 => Ok(GoalStatus::Active),
        1 => Ok(GoalStatus::WaitingTasks),
        2 => Ok(GoalStatus::Checking),
        3 => Ok(GoalStatus::Completed),
        4 => Ok(GoalStatus::Stopped),
        _ => Err(decode_err()),
    }
}
