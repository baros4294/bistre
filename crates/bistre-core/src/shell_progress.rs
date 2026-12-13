//! Live shell output for the tool timeline: while a `shell` call runs, its output so far
//! reaches the app as `ToolExecutionUpdated { status: "running" }`, coalesced to at most one
//! event per [`SHELL_PROGRESS_INTERVAL`] and holding only the last [`SHELL_PROGRESS_TAIL`]
//! bytes. The finished call's own event replaces it.

use std::time::{Duration, Instant};

use bistre_protocol::{EngineEvent, ToolRiskTier};
use tokio::sync::{broadcast, mpsc};

use crate::events::emit;

/// Shortest time between two progress events of one call.
pub(crate) const SHELL_PROGRESS_INTERVAL: Duration = Duration::from_millis(250);
/// Most output a progress event carries (the end of what was printed so far).
pub(crate) const SHELL_PROGRESS_TAIL: usize = 16 * 1024;
/// Pieces of output buffered between the command and the forwarder.
pub(crate) const SHELL_PROGRESS_QUEUE: usize = 32;

/// Which call the progress belongs to.
pub(crate) struct ShellProgressTarget<'a> {
    pub(crate) events_tx: &'a broadcast::Sender<EngineEvent>,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) call_id: &'a str,
    pub(crate) arguments_json: &'a str,
    pub(crate) summary: String,
    pub(crate) risk: ToolRiskTier,
}

/// Forwards output pieces until the command ends (the sender is dropped).
pub(crate) async fn forward_shell_progress(
    mut rx: mpsc::Receiver<Vec<u8>>,
    target: ShellProgressTarget<'_>,
) {
    let started = Instant::now();
    let mut tail: Vec<u8> = Vec::new();
    let mut last_emit: Option<Instant> = None;
    while let Some(piece) = rx.recv().await {
        tail.extend_from_slice(&piece);
        if tail.len() > SHELL_PROGRESS_TAIL {
            let cut = tail.len() - SHELL_PROGRESS_TAIL;
            tail.drain(..cut);
        }
        if last_emit.is_some_and(|t| t.elapsed() < SHELL_PROGRESS_INTERVAL) {
            continue;
        }
        last_emit = Some(Instant::now());
        emit(
            target.events_tx,
            EngineEvent::ToolExecutionUpdated {
                thread_id: target.thread_id.to_owned(),
                run_id: target.run_id.to_owned(),
                call_id: target.call_id.to_owned(),
                tool_name: "shell".to_owned(),
                arguments_json: target.arguments_json.to_owned(),
                risk_tier: target.risk,
                status: "running".to_owned(),
                summary: target.summary.clone(),
                output_text: String::from_utf8_lossy(&tail).into_owned(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
            },
        );
    }
}

/// Runs a bounded workspace shell command (no console window, whole-tree kill on timeout),
/// sending output pieces to `progress` while the command runs.
pub(crate) async fn tool_shell_with_progress(
    workspace_root: &std::path::Path,
    command_str: &str,
    timeout_secs: u64,
    progress: Option<mpsc::Sender<Vec<u8>>>,
) -> bistre_protocol::BistreResult<crate::tools::ToolExecutionOutput> {
    let started = Instant::now();
    if crate::tools::classify_tool_risk("shell", &serde_json::json!({ "command": command_str }))
        == ToolRiskTier::Tier3Blocked
    {
        return Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::ToolTierBlocked,
            "tier3_shell_blocked",
        ));
    }

    let clamped_timeout = Duration::from_secs(timeout_secs.clamp(1, 3_600));
    let shell = crate::process_util::preferred_shell();
    let output = crate::process_util::run_bounded_with_progress(
        crate::process_util::shell_command(shell, command_str, workspace_root),
        clamped_timeout,
        progress,
    )
    .await
    .map_err(|err| {
        if err.detail_code.as_deref() == Some("process_timeout") {
            bistre_protocol::BistreError::with_detail(
                bistre_protocol::DiagnosticKey::ProviderRequestFailed,
                "shell_timeout",
            )
        } else {
            bistre_protocol::BistreError::with_detail(
                bistre_protocol::DiagnosticKey::InternalError,
                "shell_spawn",
            )
        }
    })?;

    let mut combined = String::new();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let raw_stderr = String::from_utf8_lossy(&output.stderr);
    let stderr = if shell.is_powershell() {
        crate::process_util::decode_clixml(&raw_stderr)
    } else {
        raw_stderr.into_owned()
    };
    if !stdout.is_empty() {
        combined.push_str(&stdout);
    }
    if !stderr.is_empty() {
        if !combined.is_empty() {
            combined.push('\n');
        }
        combined.push_str("[stderr]\n");
        combined.push_str(&stderr);
    }
    if combined.len() > crate::tools::MAX_TOOL_OUTPUT_BYTES {
        crate::web_tools::truncate_utf8_in_place(
            &mut combined,
            crate::tools::MAX_TOOL_OUTPUT_BYTES,
        );
        combined.push_str("\n...[truncated]");
    }

    let ok = output.status.success();
    let code = output.status.code().unwrap_or(-1);
    Ok(crate::tools::ToolExecutionOutput {
        tool_name: "shell".to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        ok,
        summary: format!(
            "shell (exit {code}) {}",
            first_line_preview(command_str, 120)
        ),
        output_text: combined,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    })
}

fn first_line_preview(raw: &str, max_chars: usize) -> String {
    let flat = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= max_chars {
        return flat;
    }
    let keep = max_chars.saturating_sub(3);
    let cut: String = flat.chars().take(keep).collect();
    format!("{cut}...")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Output reaches the timeline while the command runs, coalesced and bounded.
    #[tokio::test]
    async fn progress_is_coalesced_and_bounded() -> Result<(), Box<dyn std::error::Error>> {
        let (events_tx, mut events_rx) = broadcast::channel(64);
        let (tx, rx) = mpsc::channel(SHELL_PROGRESS_QUEUE);
        let forward = forward_shell_progress(
            rx,
            ShellProgressTarget {
                events_tx: &events_tx,
                thread_id: "t",
                run_id: "r",
                call_id: "c",
                arguments_json: r#"{"command":"echo hi"}"#,
                summary: "shell echo hi".to_owned(),
                risk: ToolRiskTier::Tier2ExternalSideEffect,
            },
        );
        let producer = async move {
            for _ in 0..5 {
                tx.send(vec![b'x'; 8 * 1024]).await?;
            }
            Ok::<(), mpsc::error::SendError<Vec<u8>>>(())
        };
        let ((), fed) = tokio::join!(forward, producer);
        fed?;
        let mut events = Vec::new();
        while let Ok(ev) = events_rx.try_recv() {
            events.push(ev);
        }
        assert_eq!(events.len(), 1, "five quick pieces make one event");
        if let Some(EngineEvent::ToolExecutionUpdated {
            status,
            output_text,
            ..
        }) = events.first()
        {
            assert_eq!(status, "running");
            assert!(output_text.len() <= SHELL_PROGRESS_TAIL);
        }
        Ok(())
    }
}
