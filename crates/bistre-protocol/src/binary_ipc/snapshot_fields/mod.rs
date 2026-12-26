//! Field-level compact little-endian binary encoders and decoders shared by
//! `boot_snapshot` and `load_thread_snapshot`, split into primitives/enum tags,
//! workspace records, and thread records.

mod thread_records;
mod workspace_records;

use crate::{
    BackgroundTaskStatus, BistreResult, GoalStatus, ProviderDialect, SteeringLane, TodoProofKind,
    TodoStatus, TrustPreset, UnattendedPolicy, VaultState,
};

use super::{BinReader, BinWriter, decode_err};

pub use workspace_records::ProjectedProviderProfile;
pub(crate) use workspace_records::{
    read_assistants, read_default_models, read_health, read_projected_providers, read_settings,
    write_assistants, write_default_models, write_health, write_projected_providers,
    write_settings,
};

pub(crate) use thread_records::{
    read_background_tasks, read_chat_files, read_checkpoints, read_grounding, read_opt_goal,
    read_opt_search_hits, read_opt_thread_summary, read_steering_messages, read_todos,
    write_background_tasks, write_chat_files, write_checkpoints, write_grounding, write_opt_goal,
    write_opt_search_hits, write_opt_thread_summary, write_steering_messages, write_todos,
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
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

pub(crate) fn write_opt_i32(w: &mut BinWriter<'_>, opt: Option<i32>) {
    match opt {
        Some(v) => {
            w.write_u8(1);
            w.write_i32(v);
        }
        None => w.write_u8(0),
    }
}

pub(crate) fn read_opt_i32(r: &mut BinReader<'_>) -> BistreResult<Option<i32>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => r.read_i32().map(Some),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_i64(w: &mut BinWriter<'_>, opt: Option<i64>) {
    match opt {
        Some(v) => {
            w.write_u8(1);
            w.write_i64(v);
        }
        None => w.write_u8(0),
    }
}

pub(crate) fn read_opt_i64(r: &mut BinReader<'_>) -> BistreResult<Option<i64>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => r.read_i64().map(Some),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_opt_bool(w: &mut BinWriter<'_>, opt: Option<bool>) {
    match opt {
        None => w.write_u8(0),
        Some(false) => w.write_u8(1),
        Some(true) => w.write_u8(2),
    }
}

pub(crate) fn read_opt_bool(r: &mut BinReader<'_>) -> BistreResult<Option<bool>> {
    match r.read_u8()? {
        0 => Ok(None),
        1 => Ok(Some(false)),
        2 => Ok(Some(true)),
        _ => Err(decode_err()),
    }
}

pub(crate) fn write_strings(w: &mut BinWriter<'_>, items: &[String]) -> BistreResult<()> {
    write_len(w, items.len())?;
    for s in items {
        w.write_str(s)?;
    }
    Ok(())
}

pub(crate) fn read_strings(r: &mut BinReader<'_>) -> BistreResult<Vec<String>> {
    let count = r.read_count()?;
    let mut out = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        out.push(r.read_string()?);
    }
    Ok(out)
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
