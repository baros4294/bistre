//! Thread-confined spilled tool blob validation, line-window reading, and linear-time grep.

use std::io::{BufRead as _, BufReader, Read as _};
use std::ops::ControlFlow;
use std::path::Path;
use std::sync::LazyLock;

use bistre_crypto::fs_confinement::{ConfinedOpen, open_confined};
use bistre_protocol::BistreResult;

use super::{err_invalid, err_io, err_not_found, err_path_denied, thread_blob_prefix};
use crate::agent_tools::WireFunctionDef;
use crate::tools::ToolExecutionOutput;

const MAX_BLOB_READ_BYTES: usize = 32 * 1024;
/// Upper bound on bytes streamed when scanning one spilled tool blob (`64 MiB`).
pub(super) const MAX_BLOB_SCAN_BYTES: u64 = 64 * 1024 * 1024;
const MAX_SINGLE_LINE_BYTES: usize = 64 * 1024;
const DEFAULT_BLOB_GREP_MATCHES: usize = 50;
const MAX_BLOB_GREP_MATCHES: usize = 200;
const MAX_BLOB_NAME_BYTES: usize = 128;

/// Validated flat `.txt` blob filename confined to `tool_blobs/`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ValidatedBlobName(String);

impl ValidatedBlobName {
    /// Validates any flat `.txt` blob filename without path separators or traversal segments.
    pub(super) fn parse_any(raw: &str) -> BistreResult<Self> {
        let name = raw.trim();
        let valid = !name.is_empty()
            && name.len() <= MAX_BLOB_NAME_BYTES
            && !name.contains("..")
            && Path::new(name)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("txt"))
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'));
        if !valid {
            return Err(err_path_denied("blob_access_denied"));
        }
        Ok(Self(name.to_owned()))
    }

    /// Validates a blob filename and enforces ownership by `thread_id`.
    pub(super) fn parse_for_thread(
        thread_id: &str,
        raw_blob_id: &str,
        strip_blob_prefix: bool,
    ) -> BistreResult<Self> {
        let trimmed = raw_blob_id.trim();
        let candidate = if strip_blob_prefix {
            trimmed.strip_prefix("blob:").unwrap_or(trimmed)
        } else {
            trimmed
        };
        let parsed = Self::parse_any(candidate)?;
        let expected_prefix = thread_blob_prefix(thread_id);
        if !parsed.0.starts_with(&expected_prefix) {
            return Err(err_path_denied("blob_access_denied"));
        }
        Ok(parsed)
    }

    pub(super) fn as_str(&self) -> &str {
        &self.0
    }
}

static BLOB_GREP_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "blob_grep",
        "Search a thread-owned spilled tool output blob (blob:<filename>) using a linear-time regular expression.",
        r#"{"type":"object","properties":{"blob_id":{"type":"string","description":"Spilled blob filename (with or without leading 'blob:')."},"pattern":{"type":"string","description":"Regular expression pattern to search for."},"max_matches":{"type":"integer","minimum":1,"maximum":200}},"required":["blob_id","pattern"]}"#,
    )
});

/// Tool definition for linear-time `blob_grep` over a thread-owned spilled tool blob.
pub(crate) fn blob_grep_schema() -> WireFunctionDef {
    BLOB_GREP_SCHEMA.clone()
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
    let suffix = if reached_eof {
        format!(" of {actual_to}")
    } else {
        "+".to_owned()
    };
    let mut out = format!("# blob:{name} (lines {from}..={actual_to}{suffix})\n{body}");
    if let Some(stop_line) = stopped_at {
        match std::fmt::Write::write_fmt(&mut out, format_args!("[stopped at line {stop_line}]\n"))
        {
            Ok(()) | Err(_) => {}
        }
    }
    let wrapped = crate::tools::untrusted::wrap_untrusted_bounded(
        &format!("blob:{name}"),
        &out,
        MAX_BLOB_READ_BYTES,
    );
    Ok(ToolExecutionOutput::readonly(
        "read",
        format!("read blob:{name} L{from}-{actual_to}"),
        wrapped,
    )
    .already_framed())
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
    let regex = crate::tools::mini_regex::MiniRegex::new(pattern)
        .map_err(|()| err_invalid("invalid_regex"))?;
    let (name, file) = open_thread_blob(data_dir, thread_id, raw_blob_id, true)?;

    let limit = max_matches
        .unwrap_or(DEFAULT_BLOB_GREP_MATCHES)
        .clamp(1, MAX_BLOB_GREP_MATCHES);
    let mut out = format!("# blob_grep blob:{name} /{pattern}/\n");
    let mut matched = 0_usize;
    let mut truncated = false;
    let mut scratch = crate::tools::mini_regex::MiniRegexScratch::new();
    scan_blob_lines(file, |line_no, line_text| {
        if !regex.is_match_with(line_text, &mut scratch) {
            return ControlFlow::Continue(());
        }
        let before_len = out.len();
        match std::fmt::Write::write_fmt(&mut out, format_args!("{line_no}: {line_text}\n")) {
            Ok(()) | Err(_) => {}
        }
        if out.len() > MAX_BLOB_READ_BYTES {
            out.truncate(before_len);
            truncated = true;
            return ControlFlow::Break(());
        }
        matched = matched.saturating_add(1);
        if matched >= limit {
            truncated = true;
            return ControlFlow::Break(());
        }
        ControlFlow::Continue(())
    })?;
    if matched == 0 {
        out.push_str("(no matches)\n");
    } else if truncated {
        out.push_str("[truncated]\n");
    }
    let wrapped = crate::tools::untrusted::wrap_untrusted_bounded(
        &format!("blob_grep:{name}"),
        &out,
        MAX_BLOB_READ_BYTES,
    );
    Ok(ToolExecutionOutput::readonly(
        "blob_grep",
        format!("blob_grep {name}: {matched} match(es)"),
        wrapped,
    )
    .already_framed())
}

fn open_thread_blob(
    data_dir: &Path,
    thread_id: &str,
    raw_blob_id: &str,
    strip_blob_prefix: bool,
) -> BistreResult<(String, std::fs::File)> {
    let valid = ValidatedBlobName::parse_for_thread(thread_id, raw_blob_id, strip_blob_prefix)?;
    let (file, _) = open_confined(
        &data_dir.join("tool_blobs"),
        Path::new(valid.as_str()),
        ConfinedOpen::Read,
    )
    .map_err(|_| err_not_found("blob_not_found"))?;
    Ok((valid.as_str().to_owned(), file))
}

fn scan_blob_lines(
    file: std::fs::File,
    mut on_line: impl FnMut(usize, &str) -> ControlFlow<()>,
) -> BistreResult<(usize, bool)> {
    let mut reader = BufReader::with_capacity(64 * 1024, file.take(MAX_BLOB_SCAN_BYTES));
    let mut line_buf = Vec::with_capacity(1024);
    let mut line_no = 0_usize;
    loop {
        line_buf.clear();
        let read = (&mut reader)
            .take(u64::try_from(MAX_SINGLE_LINE_BYTES).unwrap_or(u64::MAX))
            .read_until(b'\n', &mut line_buf)
            .map_err(|_| err_io("blob_read_failed"))?;
        if read == 0 {
            return Ok((line_no, true));
        }
        line_no = line_no.saturating_add(1);
        while matches!(line_buf.last(), Some(b'\n' | b'\r')) {
            line_buf.pop();
        }
        let line_text = String::from_utf8_lossy(&line_buf);
        if on_line(line_no, &line_text).is_break() {
            return Ok((line_no, false));
        }
    }
}

/// Streams a bounded line window from a spilled tool blob using a fixed 64 KiB `BufReader`
/// without buffering the entire file in RAM.
fn stream_blob_line_window(
    file: std::fs::File,
    from: usize,
    requested_to: usize,
) -> BistreResult<(String, usize, bool, Option<usize>)> {
    let mut body = String::new();
    let mut last_emitted = 0_usize;
    let mut stopped_at = None;
    let (line_no, reached_eof) = scan_blob_lines(file, |line_no, line_text| {
        if line_no < from {
            return ControlFlow::Continue(());
        }
        if line_no > requested_to {
            return ControlFlow::Break(());
        }
        match std::fmt::Write::write_fmt(&mut body, format_args!("{line_no}: {line_text}\n")) {
            Ok(()) | Err(_) => {}
        }
        last_emitted = line_no;
        if body.len() >= MAX_BLOB_READ_BYTES {
            stopped_at = Some(line_no);
            return ControlFlow::Break(());
        }
        ControlFlow::Continue(())
    })?;
    let display_to = if last_emitted > 0 {
        last_emitted
    } else {
        line_no
    };
    Ok((body, display_to, reached_eof, stopped_at))
}
