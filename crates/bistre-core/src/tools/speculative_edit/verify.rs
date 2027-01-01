//! Explicit verification command execution and bounded output sanitization
//! for speculative edit batches.

use std::path::Path;
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreResult, MAX_VERIFICATION_OUTPUT_BYTES, RollbackTrigger, VerificationCheckResult,
    VerificationCheckStatus, VerificationCommand, bound_verification_output,
    classify_verification_outcome,
};

use super::session::SpeculativeEditSession;
use crate::mcp::mcp_cancel::CancellationToken;

pub(super) async fn run_verification_checks(
    workspace_root: &Path,
    checks: &[VerificationCommand],
    cancel: &CancellationToken,
    session: &mut SpeculativeEditSession,
) -> BistreResult<Option<RollbackTrigger>> {
    session.begin_verify()?;
    for (idx, check) in checks.iter().enumerate() {
        if cancel.is_cancelled() {
            return Ok(Some(RollbackTrigger::Cancelled));
        }
        let res = run_verification_check(workspace_root, check, cancel).await;
        let failed_status = (!res.status.is_passed()).then(|| res.status.clone());
        let passed = session.record_check_result(res)?;
        if !passed {
            let status = failed_status.unwrap_or(VerificationCheckStatus::Cancelled);
            let trigger = if status == VerificationCheckStatus::Cancelled {
                RollbackTrigger::Cancelled
            } else {
                RollbackTrigger::VerificationFailed {
                    check_index: idx,
                    command: check.command.clone(),
                    status,
                }
            };
            return Ok(Some(trigger));
        }
    }
    Ok(None)
}

async fn run_verification_check(
    workspace_root: &Path,
    check: &VerificationCommand,
    cancel: &CancellationToken,
) -> VerificationCheckResult {
    let started = Instant::now();
    let timeout = Duration::from_secs(check.effective_timeout_secs());
    let (cmd, shell_kind) =
        crate::agent::shell_exec::build_shell_or_direct_command(&check.command, workspace_root);
    let exec_res = bistre_platform::process_util::run_bounded_cancellable_progress(
        cmd,
        timeout,
        None,
        Some(cancel),
    )
    .await;
    let duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);

    let (status, raw_output) = match exec_res {
        Ok(output) => {
            let code = output.status.code();
            let status = classify_verification_outcome(code, false, false, None);
            let combined = combine_verification_output(&output, shell_kind);
            (status, combined)
        }
        Err(err) => {
            let detail = err.detail_code.as_deref().unwrap_or(err.key.as_key());
            let timed_out = detail == "process_timeout";
            let cancelled = detail == "cancelled";
            let spawn_err = (!timed_out && !cancelled).then_some(detail);
            let status = classify_verification_outcome(None, timed_out, cancelled, spawn_err);
            (status, format!("[verification error: {detail}]"))
        }
    };
    let (bounded_output, truncated) =
        bound_verification_output(&raw_output, MAX_VERIFICATION_OUTPUT_BYTES);
    VerificationCheckResult {
        label: check.display_label().to_owned(),
        command: check.command.clone(),
        status,
        duration_ms,
        bounded_output,
        truncated,
    }
}

fn combine_verification_output(
    output: &std::process::Output,
    shell_kind: Option<bistre_platform::process_util::ShellKind>,
) -> String {
    let mut combined = String::with_capacity(
        output
            .stdout
            .len()
            .saturating_add(output.stderr.len())
            .min(MAX_VERIFICATION_OUTPUT_BYTES),
    );
    let raw_stdout = String::from_utf8_lossy(&output.stdout);
    crate::shell_progress::sanitize_terminal_into(&raw_stdout, &mut combined);
    let raw_stderr = String::from_utf8_lossy(&output.stderr);
    let decoded_stderr =
        if shell_kind.is_some_and(bistre_platform::process_util::ShellKind::is_powershell) {
            std::borrow::Cow::Owned(bistre_platform::process_util::decode_clixml(&raw_stderr))
        } else {
            raw_stderr
        };
    if !decoded_stderr.is_empty() {
        let before_len = combined.len();
        let prefix = if before_len == 0 {
            "[stderr]\n"
        } else {
            "\n[stderr]\n"
        };
        combined.push_str(prefix);
        let after_prefix = combined.len();
        crate::shell_progress::sanitize_terminal_into(&decoded_stderr, &mut combined);
        if combined.len() == after_prefix {
            combined.truncate(before_len);
        }
    }
    combined
}
