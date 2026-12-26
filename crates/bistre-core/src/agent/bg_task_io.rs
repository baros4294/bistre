//! Stream capture, bounded ring-buffer accumulation, overflow-log spilling, and confined log
//! reads for background shell tasks.

use std::{path::Path, time::Duration};
#[cfg(feature = "desktop-host")]
use std::{
    sync::atomic::{AtomicBool, Ordering},
    sync::{Arc, Mutex},
    time::Instant,
};

use bistre_crypto::fs_confinement::{ConfinedOpen, normalize_windows_verbatim, open_confined};
use bistre_protocol::BackgroundTaskRecord;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{
    BackgroundTaskStatus, BistreError, DiagnosticKey, EngineEvent, ToolRiskTier, lock_or_recover,
};
#[cfg(feature = "desktop-host")]
use bistre_storage::StorageHandle;
#[cfg(feature = "desktop-host")]
use tokio::{
    io::AsyncReadExt as _,
    sync::{broadcast, mpsc},
};

#[cfg(feature = "desktop-host")]
use crate::{
    events::{emit, note_write},
    tools::ToolExecutionOutput,
};

/// Maximum UTF-8 bytes kept in the live `output_tail` column and event payload.
pub(crate) const MAX_TAIL_BYTES: usize = 16 * 1024;
/// Maximum total bytes captured to the task's overflow log file on disk.
pub(crate) const MAX_LOG_FILE_BYTES: usize = 2 * 1024 * 1024;
/// Minimum interval between progress broadcasts while a background task streams output.
#[cfg(feature = "desktop-host")]
const PROGRESS_THROTTLE: Duration = Duration::from_millis(500);

#[cfg(feature = "desktop-host")]
pub(crate) struct OutputAccumulator {
    pub(crate) full_log: Vec<u8>,
    pub(crate) ring: String,
    last_broadcast: Instant,
}

#[cfg(feature = "desktop-host")]
impl OutputAccumulator {
    pub(crate) fn new() -> Self {
        Self {
            full_log: Vec::new(),
            ring: String::new(),
            last_broadcast: Instant::now(),
        }
    }

    pub(crate) fn ingest(
        &mut self,
        bytes: &[u8],
        snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
        promoted: &Arc<AtomicBool>,
        storage: &Arc<StorageHandle>,
        events_tx: &broadcast::Sender<EngineEvent>,
    ) {
        if self.full_log.len() < MAX_LOG_FILE_BYTES {
            let avail = MAX_LOG_FILE_BYTES.saturating_sub(self.full_log.len());
            let take = bytes.len().min(avail);
            if let Some(chunk) = bytes.get(..take) {
                self.full_log.extend_from_slice(chunk);
            }
        }
        self.ring.push_str(&String::from_utf8_lossy(bytes));
        if self.ring.len() > MAX_TAIL_BYTES {
            self.ring = tail_utf8(&self.ring, MAX_TAIL_BYTES);
        }
        if promoted.load(Ordering::Relaxed) && self.last_broadcast.elapsed() >= PROGRESS_THROTTLE {
            self.last_broadcast = Instant::now();
            let updated = {
                let mut rec = lock_or_recover(snapshot, "bg_task_progress");
                rec.output_tail.clone_from(&self.ring);
                rec.clone()
            };
            note_write(
                "bg_task_progress",
                storage.upsert_background_task(updated.clone()),
            );
            emit(
                events_tx,
                EngineEvent::BackgroundTaskUpdated { task: updated },
            );
        }
    }
}

#[cfg(feature = "desktop-host")]
pub(crate) async fn spill_overflow_log(
    full_log: Vec<u8>,
    promoted: bool,
    log_path: &Path,
) -> Option<String> {
    if full_log.len() <= MAX_TAIL_BYTES || !promoted {
        return None;
    }
    let path_owned = log_path.to_path_buf();
    let written = crate::off_worker::blocking(move || {
        bistre_protocol::atomic_write_bytes_private(&path_owned, &full_log)
            .map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
        Ok(path_owned.to_string_lossy().into_owned())
    })
    .await;
    crate::events::ok_or_debug(written, "overflow log spill skipped")
}

/// Captures up to [`MAX_LOG_FILE_BYTES`] from a child pipe and then drains remaining output to
/// sink without closing the pipe so chatty children never die from spurious `SIGPIPE`.
#[cfg(feature = "desktop-host")]
pub(crate) async fn pump_pipe<R: tokio::io::AsyncRead + Unpin>(
    mut reader: Option<R>,
    tx: mpsc::Sender<Vec<u8>>,
) {
    let Some(ref mut pipe) = reader else {
        return;
    };
    let mut buf = [0_u8; 4096];
    let mut total = 0_usize;
    let mut hit_eof = false;
    while total < MAX_LOG_FILE_BYTES {
        match pipe.read(&mut buf).await {
            Ok(0) | Err(_) => {
                hit_eof = true;
                break;
            }
            Ok(n) => {
                total = total.saturating_add(n);
                let Some(slice) = buf.get(..n) else {
                    break;
                };
                if tx.send(slice.to_vec()).await.is_err() {
                    break;
                }
            }
        }
    }
    drop(tx);
    if !hit_eof && tokio::io::copy(pipe, &mut tokio::io::sink()).await.is_err() {
        tracing::debug!("background task pipe sink drain ended early");
    }
}

/// Reads a task overflow log strictly confined to `<data_dir>/task_logs` with `O_NOFOLLOW` and a
/// bounded `Read::take` cap.
pub(crate) fn read_confined_task_log(data_dir: &Path, raw_path: &str) -> Option<Vec<u8>> {
    let log_dir = data_dir.join("task_logs");
    let Ok(canon_dir) = std::fs::canonicalize(&log_dir).map(normalize_windows_verbatim) else {
        return None;
    };
    let Ok(canon_target) = std::fs::canonicalize(raw_path).map(normalize_windows_verbatim) else {
        return None;
    };
    let Ok(rel) = canon_target.strip_prefix(&canon_dir) else {
        tracing::warn!("rejected out-of-root background task overflow log path");
        return None;
    };
    let Ok((file, _)) = open_confined(&canon_dir, rel, ConfinedOpen::Read) else {
        return None;
    };
    crate::events::ok_or_log(
        crate::tools::secret_paths::read_open_file_bounded(file, MAX_LOG_FILE_BYTES as u64),
        |err| tracing::debug!(%err, "skipped oversized or unreadable background task log"),
    )
}

pub(crate) fn tail_utf8(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_owned();
    }
    let start = text.ceil_char_boundary(text.len().saturating_sub(max_bytes));
    text.get(start..).unwrap_or_default().to_owned()
}

#[cfg(feature = "desktop-host")]
pub(crate) fn compact_label(command: &str) -> String {
    let single = command.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut label: String = single.chars().take(64).collect();
    if single.chars().count() > 64 {
        label.push_str("...");
    }
    label
}

pub(crate) fn format_task_list(tasks: &[BackgroundTaskRecord]) -> String {
    if tasks.is_empty() {
        return "No background tasks in this chat.".to_owned();
    }
    tasks
        .iter()
        .map(|t| {
            let suffix = if t.is_daemon { " (daemon)" } else { "" };
            format!("- {} [{}] {}{suffix}", t.id, t.status.as_str(), t.label)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub(crate) fn format_task_status(rec: &BackgroundTaskRecord) -> String {
    let code = rec
        .exit_code
        .map_or_else(|| "-".to_owned(), |c| c.to_string());
    let wrapped_tail = crate::tools::untrusted::wrap_untrusted("shell", &rec.output_tail);
    format!(
        "Task {} ({})\nStatus: {}\nExit code: {code}\n\n{wrapped_tail}",
        rec.id,
        rec.label,
        rec.status.as_str(),
    )
}

#[cfg(feature = "desktop-host")]
fn shell_output(
    ok: bool,
    summary: String,
    output_text: String,
    started: Instant,
) -> ToolExecutionOutput {
    ToolExecutionOutput::simple(
        "shell",
        ToolRiskTier::Tier2ExternalSideEffect,
        ok,
        summary,
        output_text,
    )
    .with_duration(started)
}

#[cfg(feature = "desktop-host")]
pub(crate) fn format_background_handle_output(
    task_id: &str,
    clean_label: &str,
    is_daemon: bool,
    live_tail: &str,
    started: Instant,
) -> ToolExecutionOutput {
    let mode_note = if is_daemon {
        "Daemon task is running in background (will stay alive until stopped)."
    } else {
        "Command is running in background. End your turn now without polling; Bistre will wake you automatically with the exit code and output when it finishes."
    };
    let mut msg =
        format!("Background task started: {task_id} ({clean_label})\nStatus: running\n{mode_note}");
    if !live_tail.trim().is_empty() {
        msg.push_str("\n\nInitial output:\n");
        msg.push_str(&crate::tools::untrusted::wrap_untrusted(
            "shell",
            live_tail.trim(),
        ));
    }
    shell_output(true, format!("background: {clean_label}"), msg, started)
}

#[cfg(feature = "desktop-host")]
pub(crate) fn format_sync_shell_output(
    rec: BackgroundTaskRecord,
    clean_label: &str,
    started: Instant,
) -> ToolExecutionOutput {
    let ok = rec.status == BackgroundTaskStatus::Completed;
    let code = rec.exit_code.unwrap_or(-1);
    let raw_out = if rec.output_tail.trim().is_empty() {
        format!("(exit code {code})")
    } else {
        rec.output_tail
    };
    let wrapped = crate::tools::untrusted::wrap_untrusted("shell", &raw_out);
    shell_output(
        ok,
        format!("shell ({code}): {clean_label}"),
        wrapped,
        started,
    )
}

/// Drains `set` up to `timeout`, aborting and briefly awaiting stragglers on expiry.
pub(crate) async fn drain_join_set(
    set: &mut tokio::task::JoinSet<()>,
    timeout: Duration,
    label: &'static str,
) -> bool {
    let drain = async { while set.join_next().await.is_some() {} };
    if tokio::time::timeout(timeout, drain).await.is_ok() {
        return true;
    }
    tracing::warn!(
        remaining = set.len(),
        "{label} did not stop in time; aborting"
    );
    if tokio::time::timeout(Duration::from_millis(100), set.shutdown())
        .await
        .is_err()
    {
        tracing::debug!("aborted {label} did not yield promptly");
    }
    false
}
