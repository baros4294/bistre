//! Binary wire codec and buffer-clipping helpers for UI-projected [`AgentRunRecord`] payloads.

use crate::{AgentRunRecord, MoneyMicros, RunStatus};

use super::super::history::{decode_thread_mode, encode_thread_mode};
use super::super::{BinReader, BinWriter, WireErr, WireResult};
use super::{decode_unattended_policy, encode_unattended_policy};

/// Maximum Unicode scalar values preserved in `AgentRunRecord::partial_text_buffer` for UI projection.
pub const AGENT_RUN_PARTIAL_TEXT_MAX_CHARS: usize = 240;

/// Maximum Unicode scalar values preserved in `AgentRunRecord::partial_thinking_buffer` for UI projection.
pub const AGENT_RUN_PARTIAL_THINKING_MAX_CHARS: usize = 160;

/// Returns a UTF-8 prefix of `s` containing at most `max_chars` Unicode scalar values without allocating.
#[must_use]
pub fn clip_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => s.get(..idx).unwrap_or(s),
        None => s,
    }
}

/// Truncates `s` in place to at most `max_chars` Unicode scalar values without reallocating.
pub fn truncate_chars_in_place(s: &mut String, max_chars: usize) {
    if let Some((idx, _)) = s.char_indices().nth(max_chars) {
        s.truncate(idx);
    }
}

const fn encode_run_status(status: RunStatus) -> u8 {
    match status {
        RunStatus::Running => 0,
        RunStatus::WaitingApproval => 1,
        RunStatus::WaitingForTasks => 2,
        RunStatus::BackoffWait => 3,
        RunStatus::SleepPaused => 4,
        RunStatus::IndeterminateHalt => 5,
        RunStatus::Completed => 6,
        RunStatus::Incomplete => 7,
        RunStatus::Cancelled => 8,
        RunStatus::Stopped => 9,
        RunStatus::Interrupted => 10,
        RunStatus::ReviewPending => 11,
        RunStatus::ConflictPreserved => 12,
        RunStatus::Failed => 13,
    }
}

const fn decode_run_status(raw: u8) -> WireResult<RunStatus> {
    match raw {
        0 => Ok(RunStatus::Running),
        1 => Ok(RunStatus::WaitingApproval),
        2 => Ok(RunStatus::WaitingForTasks),
        3 => Ok(RunStatus::BackoffWait),
        4 => Ok(RunStatus::SleepPaused),
        5 => Ok(RunStatus::IndeterminateHalt),
        6 => Ok(RunStatus::Completed),
        7 => Ok(RunStatus::Incomplete),
        8 => Ok(RunStatus::Cancelled),
        9 => Ok(RunStatus::Stopped),
        10 => Ok(RunStatus::Interrupted),
        11 => Ok(RunStatus::ReviewPending),
        12 => Ok(RunStatus::ConflictPreserved),
        13 => Ok(RunStatus::Failed),
        _ => Err(WireErr),
    }
}

pub(crate) fn write_projected_agent_run(
    w: &mut BinWriter<'_>,
    run: &AgentRunRecord,
) -> WireResult<()> {
    w.str(&run.id)?;
    w.str(&run.thread_id)?;
    w.opt_str(run.parent_run_id.as_deref())?;
    w.opt_str(run.root_node_id.as_deref())?;
    w.write_u8(encode_thread_mode(run.mode));
    w.write_u8(encode_run_status(run.status));
    w.write_u32(run.step_index);
    w.write_u32(run.max_steps);
    w.write_u8(encode_unattended_policy(run.unattended_policy));
    w.opt_str(run.worktree_path.as_deref())?;
    w.write_opt_i64(run.retry_after_ms);
    w.write_i64(run.last_heartbeat_ms);
    w.str(clip_chars(
        &run.partial_text_buffer,
        AGENT_RUN_PARTIAL_TEXT_MAX_CHARS,
    ))?;
    w.str(clip_chars(
        &run.partial_thinking_buffer,
        AGENT_RUN_PARTIAL_THINKING_MAX_CHARS,
    ))?;
    w.write_i64(run.cost_micros.as_micros());
    w.opt_str(run.error_key.as_deref())?;
    w.write_i64(run.created_at_ms);
    w.write_i64(run.updated_at_ms);
    w.write_u32(run.spawn_depth);
    w.opt_str(run.sub_run_id.as_deref())?;
    w.opt_str(run.worktree_owner.as_deref())?;
    w.opt_str(run.held_by.as_deref())?;
    w.opt_str(run.stop_reason.as_deref())?;
    w.opt_str(run.base_commit_sha.as_deref())?;
    w.opt_str(run.conflict_diff.as_deref())?;
    w.opt_str(run.profile_name.as_deref())
}

pub(crate) fn read_projected_agent_run(r: &mut BinReader<'_>) -> WireResult<AgentRunRecord> {
    Ok(AgentRunRecord {
        id: r.string()?,
        thread_id: r.string()?,
        parent_run_id: r.opt_string()?,
        root_node_id: r.opt_string()?,
        mode: decode_thread_mode(r.u8()?),
        status: decode_run_status(r.u8()?)?,
        step_index: r.u32()?,
        max_steps: r.u32()?,
        unattended_policy: decode_unattended_policy(r.u8()?)?,
        worktree_path: r.opt_string()?,
        retry_after_ms: r.opt_i64()?,
        last_heartbeat_ms: r.i64()?,
        partial_text_buffer: r.string()?,
        partial_thinking_buffer: r.string()?,
        cost_micros: MoneyMicros::from_micros(r.i64()?),
        error_key: r.opt_string()?,
        created_at_ms: r.i64()?,
        updated_at_ms: r.i64()?,
        spawn_depth: r.u32()?,
        sub_run_id: r.opt_string()?,
        worktree_owner: r.opt_string()?,
        held_by: r.opt_string()?,
        stop_reason: r.opt_string()?,
        base_commit_sha: r.opt_string()?,
        conflict_diff: r.opt_string()?,
        profile_name: r.opt_string()?,
    })
}

pub(crate) fn write_projected_agent_runs(
    w: &mut BinWriter<'_>,
    items: &[AgentRunRecord],
) -> WireResult<()> {
    w.slice(items, write_projected_agent_run)
}

pub(crate) fn read_projected_agent_runs(r: &mut BinReader<'_>) -> WireResult<Vec<AgentRunRecord>> {
    r.vec_capped(256, read_projected_agent_run)
}
