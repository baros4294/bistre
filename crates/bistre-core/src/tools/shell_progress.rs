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
    pub(crate) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) call_id: &'a str,
    pub(crate) arguments_json: &'a str,
    pub(crate) summary: String,
    pub(crate) risk: ToolRiskTier,
}

fn append_progress_tail(tail: &mut Vec<u8>, piece: &[u8]) {
    if piece.len() >= SHELL_PROGRESS_TAIL {
        tail.clear();
        let start = piece.len() - SHELL_PROGRESS_TAIL;
        if let Some(slice) = piece.get(start..) {
            tail.extend_from_slice(slice);
        }
    } else {
        let total = tail.len().saturating_add(piece.len());
        if total > SHELL_PROGRESS_TAIL {
            tail.drain(..(total - SHELL_PROGRESS_TAIL));
        }
        tail.extend_from_slice(piece);
    }
    if tail.capacity() > SHELL_PROGRESS_TAIL.saturating_mul(2) {
        tail.shrink_to(SHELL_PROGRESS_TAIL);
    }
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
        append_progress_tail(&mut tail, &piece);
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
    tool_shell_with_progress_and_env(
        workspace_root,
        command_str,
        timeout_secs,
        progress,
        &[],
        None,
    )
    .await
}

/// Runs a bounded workspace shell command with optional extra environment variables
/// (e.g. `CARGO_BUILD_JOBS`, `CARGO_TARGET_DIR` for isolated subagent workers) and
/// cooperative cancellation.
pub(crate) async fn tool_shell_with_progress_and_env(
    workspace_root: &std::path::Path,
    command_str: &str,
    timeout_secs: u64,
    progress: Option<mpsc::Sender<Vec<u8>>>,
    extra_env: &[(&str, &std::ffi::OsStr)],
    cancel: Option<&crate::mcp::mcp_cancel::CancellationToken>,
) -> bistre_protocol::BistreResult<crate::tools::ToolExecutionOutput> {
    if crate::tools::secret_paths::shell_command_targets_secret_path(command_str) {
        return Err(crate::tool_spill::err_tier("tier3_shell_blocked"));
    }

    #[cfg(not(feature = "desktop-host"))]
    {
        drop((workspace_root, timeout_secs, progress, extra_env, cancel));
        std::future::ready(Err(crate::tool_spill::err_invalid("desktop_host_required"))).await
    }

    #[cfg(feature = "desktop-host")]
    {
        let started = Instant::now();
        let clamped_timeout = Duration::from_secs(timeout_secs.clamp(1, 3_600));
        let (mut cmd, shell_kind) =
            crate::agent::shell_exec::build_shell_or_direct_command(command_str, workspace_root);
        for (k, v) in extra_env {
            cmd.env(k, v);
        }
        let output = bistre_platform::process_util::run_bounded_cancellable_progress(
            cmd,
            clamped_timeout,
            progress,
            cancel,
        )
        .await
        .map_err(|err| match err.detail_code.as_deref() {
            Some("process_timeout") => crate::tool_spill::err_provider("shell_timeout"),
            Some("cancelled") => err,
            _ => crate::tool_spill::err_internal("shell_spawn"),
        })?;

        let ok = output.status.success();
        let code = output.status.code().unwrap_or(-1);
        let est_cap = output
            .stdout
            .len()
            .saturating_add(output.stderr.len())
            .min(MAX_SHELL_CAPTURE_BYTES);
        let mut combined = String::with_capacity(est_cap);
        {
            let raw_stdout = String::from_utf8_lossy(&output.stdout);
            sanitize_terminal_into(&raw_stdout, &mut combined);
        }
        {
            let raw_stderr = String::from_utf8_lossy(&output.stderr);
            let decoded_stderr = if shell_kind
                .is_some_and(bistre_platform::process_util::ShellKind::is_powershell)
            {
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
                sanitize_terminal_into(&decoded_stderr, &mut combined);
                if combined.len() == after_prefix {
                    combined.truncate(before_len);
                }
            }
        }
        drop(output);
        if !ok || combined.trim().is_empty() {
            if !combined.is_empty() {
                combined.push('\n');
            }
            match std::fmt::Write::write_fmt(&mut combined, format_args!("[exit_code: {code}]")) {
                Ok(()) | Err(_) => {}
            }
        }
        if combined.len() > MAX_SHELL_CAPTURE_BYTES {
            combined =
                crate::web_tools::truncate_head_tail(combined, MAX_SHELL_CAPTURE_BYTES, false);
        }
        let wrapped = crate::tools::untrusted::wrap_untrusted("shell", &combined);
        Ok(crate::tools::ToolExecutionOutput::simple(
            "shell",
            ToolRiskTier::Tier2ExternalSideEffect,
            ok,
            format!(
                "shell (exit {code}) {}",
                first_line_preview(command_str, 120)
            ),
            wrapped,
        )
        .with_duration(started))
    }
}

#[cfg(feature = "desktop-host")]
const MAX_SHELL_CAPTURE_BYTES: usize = 4 * 1024 * 1024;

/// Appends `raw` to `out` in a single pass, stripping ANSI CSI/OSC escape sequences and
/// collapsing carriage-return (`\r`) progress bars.
#[cfg(feature = "desktop-host")]
pub(crate) fn sanitize_terminal_into(raw: &str, out: &mut String) {
    let bytes = raw.as_bytes();
    if !bytes.contains(&0x1b) && !bytes.contains(&b'\r') {
        out.push_str(raw);
        return;
    }
    let mut line_start = out.len();
    let mut pending_cr = false;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == 0x1b
            && let Some(next_i) = skip_ansi_escape(bytes, i)
        {
            i = next_i;
            continue;
        }
        if b == b'\r' {
            if pending_cr {
                out.truncate(line_start);
            }
            pending_cr = true;
            i += 1;
            continue;
        }
        if b == b'\n' {
            pending_cr = false;
            out.push('\n');
            line_start = out.len();
            i += 1;
            continue;
        }
        if pending_cr {
            out.truncate(line_start);
            pending_cr = false;
        }
        if let Some(ch) = raw.get(i..).and_then(|s| s.chars().next()) {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
}

#[cfg(feature = "desktop-host")]
fn skip_ansi_escape(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start + 2;
    if bytes.get(start + 1) == Some(&b'[') {
        while let Some(&c) = bytes.get(i) {
            i += 1;
            if (0x40..=0x7e).contains(&c) {
                break;
            }
        }
        return Some(i);
    }
    if bytes.get(start + 1) == Some(&b']') {
        while let Some(&c) = bytes.get(i) {
            if c == 0x07 {
                i += 1;
                break;
            }
            if c == 0x1b && bytes.get(i + 1) == Some(&b'\\') {
                i += 2;
                break;
            }
            i += 1;
        }
        return Some(i);
    }
    None
}

/// Strips ANSI CSI/OSC escape sequences and collapses carriage-return (`\r`) progress bars.
#[cfg(all(test, feature = "desktop-host"))]
pub(crate) fn sanitize_terminal_output(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    sanitize_terminal_into(raw, &mut out);
    out
}

#[cfg(feature = "desktop-host")]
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
    async fn progress_coalesced_bounded() -> Result<(), Box<dyn std::error::Error>> {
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
            events.push(ev.into_event());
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

    #[test]
    fn append_progress_tail_caps_capacity_after_oversized_burst() {
        let mut tail = Vec::new();
        let mut burst = vec![b'a'; SHELL_PROGRESS_TAIL * 8];
        if let Some(last) = burst.last_mut() {
            *last = b'z';
        }
        append_progress_tail(&mut tail, &burst);
        assert_eq!(tail.len(), SHELL_PROGRESS_TAIL);
        assert_eq!(tail.last().copied(), Some(b'z'));
        assert!(
            tail.capacity() <= SHELL_PROGRESS_TAIL.saturating_mul(2),
            "tail retained oversized capacity: {}",
            tail.capacity()
        );
    }

    #[cfg(feature = "desktop-host")]
    #[test]
    fn sanitize_terminal_output_strips_ansi_collapses_carriage_returns() {
        assert_eq!(sanitize_terminal_output("plain line\n"), "plain line\n");
        assert_eq!(
            sanitize_terminal_output("\x1b[31mred\x1b[0m\r\nnext\r"),
            "red\nnext"
        );
        assert_eq!(
            sanitize_terminal_output("step 1\rstep 2\r\x1b]0;title\x07done\r\n"),
            "done\n"
        );
        assert_eq!(sanitize_terminal_output("abc\r\r\n"), "\n");
    }
}
