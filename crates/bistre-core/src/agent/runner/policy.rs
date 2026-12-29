//! Rate-limit backoff calculation and fail-closed unattended tool approval policy for agent runs.

use bistre_protocol::{DiagnosticKey, UnattendedPolicy};
use bistre_storage::StorageHandle;

/// Maximum total seconds to wait across 429/5xx rate-limit backoffs before stopping a run.
pub(crate) const RETRY_WATCHDOG_MAX_WAIT_SECS: u32 = 1800;
/// Maximum seconds honored from a single provider `Retry-After` header hint.
const MAX_RETRY_AFTER_HINT_SECS: u64 = 120;

/// Computes jittered exponential backoff (in milliseconds) honoring `Retry-After` within the
/// `RETRY_WATCHDOG_MAX_WAIT_SECS` budget. `None` means give up: the budget is spent, or
/// the provider asked for longer than what is left (an early retry hits the same limit).
/// `jitter_seed` differs per run, so runs that failed together do not retry together.
pub(crate) fn compute_backoff_wait_ms(
    attempt: u32,
    retry_after_header_secs: Option<u64>,
    elapsed_wait_secs: u64,
    max_total_wait_secs: u32,
    jitter_seed: u64,
) -> Option<u64> {
    let budget = u64::from(max_total_wait_secs);
    if elapsed_wait_secs >= budget {
        return None;
    }
    let remaining_secs = budget.saturating_sub(elapsed_wait_secs);
    if retry_after_header_secs.is_some_and(|hint| hint > remaining_secs) {
        return None;
    }
    let exp_secs = 2_u64
        .saturating_pow(attempt.min(6))
        .saturating_mul(2)
        .min(180);
    let base_secs =
        retry_after_header_secs.map_or(exp_secs, |hdr| hdr.clamp(1, MAX_RETRY_AFTER_HINT_SECS));
    // Sub-second jitter from a per-run seed (splitmix64; no RNG crate needed).
    let mut z = jitter_seed
        .wrapping_add(u64::from(attempt).wrapping_mul(0x9E37_79B9_7F4A_7C15))
        .wrapping_add(0x9E37_79B9_7F4A_7C15);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    let clamped_secs = base_secs.min(remaining_secs);
    let base_ms = clamped_secs.saturating_mul(1000);
    let spread = (base_ms / 5).max(500);
    let jitter_ms = (z ^ (z >> 31)) % spread;
    Some(
        base_ms
            .saturating_add(jitter_ms)
            .min(remaining_secs.saturating_mul(1000)),
    )
}

/// A stable per-run jitter seed (FNV-1a of the run id).
pub(crate) fn jitter_seed(run_id: &str) -> u64 {
    run_id.bytes().fold(0xCBF2_9CE4_8422_2325, |h, b| {
        (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01B3)
    })
}

/// What a run does with a tool call that needs approval. An interactive run records
/// `PauseAndNotify`, so it waits for the user; a scheduled run follows its job's policy.
/// `SandboxWorktreeAuto` runs the call only when `contained_in_sandbox` (the run works in its
/// own worktree and the tool's effects stay inside it); any other call waits.
pub(crate) const fn unattended_approval(
    policy: UnattendedPolicy,
    contained_in_sandbox: bool,
) -> UnattendedApproval {
    match policy {
        UnattendedPolicy::PauseAndNotify => UnattendedApproval::Wait,
        UnattendedPolicy::DenyTier2AndContinue => UnattendedApproval::Skip,
        UnattendedPolicy::SandboxWorktreeAuto => {
            if contained_in_sandbox {
                UnattendedApproval::RunInSandbox
            } else {
                UnattendedApproval::Wait
            }
        }
    }
}

/// [`unattended_approval`]'s answer for one tool call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum UnattendedApproval {
    /// Wait in the chat for the user's decision.
    Wait,
    /// Refuse the call and let the run go on.
    Skip,
    /// Run the call in the run's worktree.
    RunInSandbox,
}

/// A run's approval policy and worktree, read once from its run record. An unreadable or
/// missing record, or a worktree folder that is gone, waits for the user (fail closed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RunApprovalPolicy {
    pub policy: UnattendedPolicy,
    pub sandbox: Option<std::path::PathBuf>,
}

impl RunApprovalPolicy {
    /// Waits for the user on every call that needs approval, with no worktree.
    pub(crate) const INTERACTIVE: Self = Self {
        policy: UnattendedPolicy::PauseAndNotify,
        sandbox: None,
    };

    pub(crate) fn load(storage: &StorageHandle, run_id: &str) -> Self {
        let run = match storage.get_agent_run(run_id) {
            Ok(Some(run)) => run,
            Ok(None) => {
                tracing::warn!(
                    key = DiagnosticKey::StorageNotFound.as_key(),
                    "run record missing; approvals wait for the user"
                );
                return Self::INTERACTIVE;
            }
            Err(err) => {
                crate::events::warn_err(&err, "run record unreadable; approvals wait for the user");
                return Self::INTERACTIVE;
            }
        };
        let sandbox = run
            .worktree_path
            .map(std::path::PathBuf::from)
            .filter(|p| std::fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()));
        Self {
            policy: run.unattended_policy,
            sandbox,
        }
    }

    /// The decision for `tool_name`. Only the workspace file and shell tools work in the
    /// worktree; MCP, web, paid tools, and computer use act outside it, so they wait.
    pub(crate) fn decide(&self, tool_name: &str) -> UnattendedApproval {
        unattended_approval(
            self.policy,
            self.sandbox.is_some() && crate::tools::works_in_workspace(tool_name),
        )
    }
}
