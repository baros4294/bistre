//! Tool outputs larger than `TOOL_OUTPUT_SPILL_BYTES` (`32 KiB`) spill to
//! `<data_dir>/tool_blobs/` (atomic write, off the async workers) and the model gets a
//! metadata-first 50/50 head + tail preview (`8 KiB` + `8 KiB`) plus a thread-scoped
//! `blob:<filename>` handle readable via `read`.

use std::io::{BufRead as _, BufReader, Read as _};
use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use uuid::Uuid;

use crate::agent_tools::TOOL_OUTPUT_SPILL_BYTES;
use crate::tools::ToolExecutionOutput;

const SPILL_HALF_PREVIEW_BYTES: usize = 2 * 1024;
const MAX_BLOB_READ_BYTES: usize = 32 * 1024;
/// Upper bound on bytes streamed when scanning one spilled tool blob (`64 MiB`, `A-124`).
const MAX_BLOB_SCAN_BYTES: u64 = 64 * 1024 * 1024;
const MAX_SINGLE_LINE_BYTES: usize = 64 * 1024;
const DEFAULT_BLOB_GREP_MATCHES: usize = 50;
const MAX_BLOB_GREP_MATCHES: usize = 200;

/// Deterministic 8-hex-char thread prefix so each thread can read only its own spilled blobs.
pub(crate) fn thread_blob_prefix(thread_id: &str) -> String {
    let hex = blake3::hash(thread_id.as_bytes()).to_hex();
    let s = hex.as_str();
    format!("t{}-", s.get(..8).unwrap_or(s))
}

/// [`spill_large_output`] on the blocking pool. Small outputs return inline at once.
pub(crate) async fn spill_off_worker(
    data_dir: &Path,
    thread_id: &str,
    call_id: &str,
    text: &str,
) -> String {
    if text.len() <= TOOL_OUTPUT_SPILL_BYTES {
        return text.to_owned();
    }
    let (dir, tid, id, body) = (
        data_dir.to_path_buf(),
        thread_id.to_owned(),
        call_id.to_owned(),
        text.to_owned(),
    );
    match crate::off_worker::blocking(move || Ok(spill_large_output(&dir, &tid, &id, &body))).await
    {
        Ok(spilled) => spilled,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "tool output spill task failed");
            spill_preview(text, None)
        }
    }
}

/// Writes `bytes` to `dir/filename` atomically with private `0o600` permissions (`A-049`):
/// unique temp file, `sync_all`, then rename, so a reader never sees a partial blob.
pub(crate) fn write_blob_atomically(
    dir: &Path,
    filename: &str,
    bytes: &[u8],
) -> std::io::Result<()> {
    bistre_protocol::atomic_write_bytes_private(&dir.join(filename), bytes)
}

/// Spills outputs larger than `TOOL_OUTPUT_SPILL_BYTES` (`32 KiB`) to `<data_dir>/tool_blobs/`
/// and returns a metadata-first head + tail preview referencing `blob:<filename>`.
fn spill_large_output(data_dir: &Path, thread_id: &str, call_id: &str, text: &str) -> String {
    if text.len() <= TOOL_OUTPUT_SPILL_BYTES {
        return text.to_owned();
    }
    let dir = data_dir.join("tool_blobs");
    let safe_id: String = call_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .take(32)
        .collect();
    let prefix = thread_blob_prefix(thread_id);
    let filename = format!("{prefix}{safe_id}-{}.txt", Uuid::now_v7().simple());
    let wrote = match write_blob_atomically(&dir, &filename, text.as_bytes()) {
        Ok(()) => true,
        Err(err) => {
            tracing::warn!(error = %err, "tool output blob not saved; keeping a truncated preview");
            false
        }
    };
    spill_preview(text, wrote.then_some(filename.as_str()))
}

/// Metadata-first 50/50 head + tail preview (`8 KiB` head + `8 KiB` tail) so exit diagnostics and
/// errors at the end of long build/test logs are preserved.
fn spill_preview(text: &str, saved_as: Option<&str>) -> String {
    let head_cut = text.floor_char_boundary(SPILL_HALF_PREVIEW_BYTES);
    let tail_start = text.ceil_char_boundary(text.len().saturating_sub(SPILL_HALF_PREVIEW_BYTES));
    let head = text.get(..head_cut).unwrap_or(text);
    let tail = if tail_start > head_cut {
        text.get(tail_start..).unwrap_or("")
    } else {
        ""
    };
    let omitted = text
        .len()
        .saturating_sub(head.len().saturating_add(tail.len()));
    let header = match saved_as {
        Some(filename) => format!(
            "[tool output spilled: {} bytes saved; open pages with read(path=\"blob:{filename}\")]",
            text.len()
        ),
        None => format!(
            "[tool output truncated: {} bytes total, {omitted} bytes omitted]",
            text.len()
        ),
    };
    if tail.is_empty() {
        format!("{header}\n{head}")
    } else {
        format!("{header}\n{head}\n\n[... {omitted} bytes omitted ...]\n\n{tail}")
    }
}

/// Reads a line-ranged page from a spilled tool blob belonging strictly to `thread_id`.
pub(crate) fn read_thread_blob(
    data_dir: &Path,
    thread_id: &str,
    blob_name: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> BistreResult<ToolExecutionOutput> {
    let (name, file) = open_thread_blob(data_dir, thread_id, blob_name, false)?;
    let from = start_line.unwrap_or(1).max(1);
    let requested_to = end_line.unwrap_or_else(|| from.saturating_add(399));
    let (body, actual_to, reached_eof, stopped_at) =
        stream_blob_line_window(file, from, requested_to)?;
    let header = if reached_eof {
        format!("# blob:{name} (lines {from}..={actual_to} of {actual_to})\n")
    } else {
        format!("# blob:{name} (lines {from}..={actual_to}+)\n")
    };
    let mut out = String::with_capacity(header.len().saturating_add(body.len()));
    out.push_str(&header);
    out.push_str(&body);
    if let Some(stop_line) = stopped_at {
        out.push_str("[stopped at line ");
        out.push_str(&stop_line.to_string());
        out.push_str("]\n");
    }
    Ok(ToolExecutionOutput::readonly(
        "read",
        format!("read blob:{name} L{from}-{actual_to}"),
        out,
    ))
}

impl ToolExecutionOutput {
    pub(crate) fn simple(
        tool_name: impl Into<String>,
        risk_tier: ToolRiskTier,
        ok: bool,
        summary: impl Into<String>,
        output_text: impl Into<String>,
    ) -> Self {
        Self {
            tool_name: tool_name.into(),
            risk_tier,
            ok,
            summary: summary.into(),
            output_text: output_text.into(),
            diff_text: None,
            checkpoint_id: None,
            duration_ms: 0,
            media_attachments: Vec::new(),
        }
    }

    pub(crate) fn readonly(
        tool_name: impl Into<String>,
        summary: impl Into<String>,
        output_text: impl Into<String>,
    ) -> Self {
        Self::simple(
            tool_name,
            ToolRiskTier::Tier0ReadOnly,
            true,
            summary,
            output_text,
        )
    }

    pub(crate) fn with_duration(mut self, started: std::time::Instant) -> Self {
        self.duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
        self
    }
}

pub(crate) fn err_invalid(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

pub(crate) fn err_tier(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ToolTierBlocked, detail)
}

pub(crate) fn err_provider(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, detail)
}

pub(crate) fn err_internal(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, detail)
}

pub(crate) fn err_mcp(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::McpRequestFailed, detail)
}

pub(crate) fn err_not_found(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageNotFound, detail)
}

pub(crate) fn err_stream(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, detail)
}

pub(crate) fn err_io(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, detail)
}

pub(crate) fn err_sync(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::SyncFailed, detail)
}

pub(crate) fn err_path_denied(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ToolPathDenied, detail)
}

pub(crate) fn err_ota_check(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::OtaCheckFailed, detail)
}

pub(crate) fn err_ota_integrity(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, detail)
}

pub(crate) fn err_wallet(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::WalletCheckUnavailable, detail)
}

pub(crate) fn err_auth(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, detail)
}

pub(crate) fn err_running(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::RuntimeAlreadyRunning, detail)
}

pub(crate) fn err_net_blocked(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::NetworkDestinationBlocked, detail)
}

/// Streams a bounded line window from a spilled tool blob using a fixed 64 KiB `BufReader`
/// without buffering the entire file in RAM (`A-124`).
fn stream_blob_line_window(
    file: cap_std::fs::File,
    from: usize,
    requested_to: usize,
) -> BistreResult<(String, usize, bool, Option<usize>)> {
    let mut reader = BufReader::with_capacity(64 * 1024, file.take(MAX_BLOB_SCAN_BYTES));
    let mut line_buf = Vec::with_capacity(1024);
    let mut body = String::new();
    let mut line_no = 0_usize;
    let mut last_emitted = 0_usize;
    let mut reached_eof = false;
    let mut stopped_at = None;

    loop {
        line_buf.clear();
        let read = (&mut reader)
            .take(u64::try_from(MAX_SINGLE_LINE_BYTES).unwrap_or(u64::MAX))
            .read_until(b'\n', &mut line_buf)
            .map_err(|_| err_io("blob_read_failed"))?;
        if read == 0 {
            reached_eof = true;
            break;
        }
        line_no = line_no.saturating_add(1);
        if line_no < from {
            continue;
        }
        if line_no > requested_to {
            break;
        }
        while matches!(line_buf.last(), Some(b'\n' | b'\r')) {
            line_buf.pop();
        }
        let line_text = String::from_utf8_lossy(&line_buf);
        body.push_str(&line_no.to_string());
        body.push_str(": ");
        body.push_str(&line_text);
        body.push('\n');
        last_emitted = line_no;
        if body.len() >= MAX_BLOB_READ_BYTES {
            stopped_at = Some(line_no);
            break;
        }
    }
    let display_to = if last_emitted > 0 {
        last_emitted
    } else {
        line_no
    };
    Ok((body, display_to, reached_eof, stopped_at))
}

/// JSON schema for linear-time `blob_grep` over a thread-owned spilled tool blob.
pub(crate) fn blob_grep_schema() -> serde_json::Value {
    serde_json::from_str(r#"{"name":"blob_grep","description":"Search a thread-owned spilled tool output blob (blob:<filename>) using a linear-time regular expression.","parameters":{"type":"object","properties":{"blob_id":{"type":"string","description":"Spilled blob filename (with or without leading 'blob:')."},"pattern":{"type":"string","description":"Regular expression pattern to search for."},"max_matches":{"type":"integer","minimum":1,"maximum":200}},"required":["blob_id","pattern"]}}"#).unwrap_or(serde_json::Value::Null)
}

fn open_thread_blob(
    data_dir: &Path,
    thread_id: &str,
    raw_blob_id: &str,
    strip_blob_prefix: bool,
) -> BistreResult<(String, cap_std::fs::File)> {
    let trimmed = raw_blob_id.trim();
    let name = if strip_blob_prefix {
        trimmed.strip_prefix("blob:").unwrap_or(trimmed)
    } else {
        trimmed
    };
    let expected_prefix = thread_blob_prefix(thread_id);
    let valid_name = !name.is_empty()
        && name.len() <= 128
        && name.starts_with(&expected_prefix)
        && Path::new(name)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("txt"))
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'));
    if !valid_name {
        return Err(err_path_denied("blob_access_denied"));
    }
    let dir = Dir::open_ambient_dir(data_dir.join("tool_blobs"), ambient_authority())
        .map_err(|_| err_not_found("blob_not_found"))?;
    let file = dir
        .open(name)
        .map_err(|_| err_not_found("blob_not_found"))?;
    Ok((name.to_owned(), file))
}

/// Linear-time regex search over a thread-owned spilled tool blob with strict byte caps
/// checked before pushing each match (`4B-3`).
pub(crate) fn grep_thread_blob(
    data_dir: &Path,
    thread_id: &str,
    raw_blob_id: &str,
    pattern: &str,
    max_matches: Option<usize>,
) -> BistreResult<ToolExecutionOutput> {
    if pattern.is_empty() || pattern.len() > 256 {
        return Err(err_invalid("invalid_regex"));
    }
    let regex: regex::Regex = pattern.parse().map_err(|_| err_invalid("invalid_regex"))?;
    let (name, file) = open_thread_blob(data_dir, thread_id, raw_blob_id, true)?;

    let limit = max_matches
        .unwrap_or(DEFAULT_BLOB_GREP_MATCHES)
        .clamp(1, MAX_BLOB_GREP_MATCHES);
    let mut reader = BufReader::with_capacity(64 * 1024, file.take(MAX_BLOB_SCAN_BYTES));
    let mut line_buf = Vec::with_capacity(1024);
    let mut out = format!("# blob_grep blob:{name} /{pattern}/\n");
    let mut line_no = 0_usize;
    let mut matched = 0_usize;
    let mut truncated = false;

    loop {
        line_buf.clear();
        let read = (&mut reader)
            .take(u64::try_from(MAX_SINGLE_LINE_BYTES).unwrap_or(u64::MAX))
            .read_until(b'\n', &mut line_buf)
            .map_err(|_| err_io("blob_read_failed"))?;
        if read == 0 {
            break;
        }
        line_no = line_no.saturating_add(1);
        while matches!(line_buf.last(), Some(b'\n' | b'\r')) {
            line_buf.pop();
        }
        let line_text = String::from_utf8_lossy(&line_buf);
        if !regex.is_match(&line_text) {
            continue;
        }
        let formatted = format!("{line_no}: {line_text}\n");
        if out.len().saturating_add(formatted.len()) > MAX_BLOB_READ_BYTES {
            truncated = true;
            break;
        }
        out.push_str(&formatted);
        matched = matched.saturating_add(1);
        if matched >= limit {
            truncated = true;
            break;
        }
    }
    if matched == 0 {
        out.push_str("(no matches)\n");
    } else if truncated {
        out.push_str("[truncated]\n");
    }
    Ok(ToolExecutionOutput::readonly(
        "blob_grep",
        format!("blob_grep {name}: {matched} match(es)"),
        out,
    ))
}

/// Removes all spilled tool blobs owned by `thread_id` (invoked on thread delete/wipe).
pub(crate) fn gc_thread_blobs(data_dir: &Path, thread_id: &str) -> u32 {
    let dir_path = data_dir.join("tool_blobs");
    let Ok(entries) = std::fs::read_dir(&dir_path) else {
        return 0;
    };
    let prefix = thread_blob_prefix(thread_id);
    let mut removed = 0_u32;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str.starts_with(&prefix) {
            match std::fs::remove_file(entry.path()) {
                Ok(()) => removed = removed.saturating_add(1),
                Err(err) => tracing::warn!(%err, file = %name_str, "failed to remove thread blob"),
            }
        }
    }
    removed
}

/// Copies spilled tool blobs from `source_thread_id` to `target_thread_id` prefix on branch fork
/// so forked threads retain readable `blob:` handles (`A-058`).
pub(crate) fn copy_thread_blobs_for_fork(
    data_dir: &Path,
    source_thread_id: &str,
    target_thread_id: &str,
) -> u32 {
    let dir_path = data_dir.join("tool_blobs");
    let Ok(entries) = std::fs::read_dir(&dir_path) else {
        return 0;
    };
    let src_prefix = thread_blob_prefix(source_thread_id);
    let dst_prefix = thread_blob_prefix(target_thread_id);
    let mut copied = 0_u32;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        let Some(suffix) = name_str.strip_prefix(&src_prefix) else {
            continue;
        };
        let dst = dir_path.join(format!("{dst_prefix}{suffix}"));
        if std::fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        match std::fs::copy(entry.path(), &dst) {
            Ok(_) => copied = copied.saturating_add(1),
            Err(err) => tracing::warn!(%err, file = %name_str, "failed to copy fork tool blob"),
        }
    }
    copied
}

#[cfg(test)]
#[path = "tool_spill_tests.rs"]
mod tests;
