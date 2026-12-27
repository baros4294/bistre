//! Capability-scoped workspace file read and hash-anchored edit tools.

use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::time::Instant;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::tool_spill::{err_invalid, err_not_found, err_tier};
use crate::tools::diff::compute_unified_diff;
use crate::tools::dispatch::{
    MAX_READ_FILE_BYTES, MAX_TOOL_OUTPUT_BYTES, ReadLedger, ToolExecutionOutput, bytes_blake3,
    line_range_blake3, push_line,
};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, is_forbidden_secret_path, open_workspace_file_confined,
    read_workspace_file_confined,
};

const MAX_READ_LINE_BYTES: usize = 4 * 1024;

/// Footer appended whenever a read is cut short, so models never rewrite a file from a partial view.
pub(crate) const TRUNCATED_READ_FOOTER: &str = "[truncated read: never rewrite or overwrite this whole file from this view; read the remaining lines first]";

/// 1-based line of the closest match for the first non-empty line of `target`
/// (whitespace-insensitive), used as a near-miss hint when an edit target is not found.
pub(crate) fn near_miss_line(haystack: &str, target: &str) -> Option<usize> {
    let needle: String = target
        .lines()
        .find(|l| !l.trim().is_empty())?
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if needle.is_empty() {
        return None;
    }
    haystack
        .lines()
        .position(|line| {
            let squashed = line.split_whitespace().collect::<Vec<_>>().join(" ");
            squashed == needle || (needle.len() >= 8 && squashed.contains(&needle))
        })
        .map(|idx| idx + 1)
}

/// Capability-scoped line-ranged UTF-8 reader (`LINE: content`), directory lister,
/// and bounded workspace image reader (when `data_dir` is supplied).
#[cfg(test)]
pub(crate) fn tool_read(
    workspace_root: &Path,
    rel_path: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> BistreResult<ToolExecutionOutput> {
    tool_read_with_media(workspace_root, rel_path, start_line, end_line, None)
}

/// Same as [`tool_read`], also ingesting workspace images (PNG, JPEG, WebP, GIF) into
/// `data_dir/attachments/` as content-addressed [`bistre_protocol::StoredAttachment`]s.
pub fn tool_read_with_media(
    workspace_root: &Path,
    rel_path: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
    data_dir: Option<&Path>,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let trimmed = rel_path.trim();
    if trimmed.is_empty() || trimmed == "." {
        return crate::fs_tools::list_dir_at(workspace_root, "");
    }
    if crate::fs_tools::open_root(workspace_root)
        .and_then(|dir| {
            dir.symlink_metadata(trimmed)
                .map_err(|_| err_not_found("read_not_found"))
        })
        .is_ok_and(|meta| meta.is_dir() && !meta.is_symlink())
    {
        return crate::fs_tools::list_dir_at(workspace_root, trimmed);
    }
    let raw = match read_confined_or_image(workspace_root, trimmed, data_dir, started)? {
        ReadTarget::Image(out) => return Ok(out),
        ReadTarget::Bytes(bytes) => bytes,
    };
    if raw.contains(&0) {
        return Err(err_invalid("binary_file_rejected"));
    }
    let text = String::from_utf8(raw).map_err(|_| err_invalid("invalid_utf8"))?;
    let (out, from, to, total) = format_numbered_read(trimmed, &text, start_line, end_line);
    let wrapped = crate::tools::untrusted::wrap_untrusted(&format!("read:{trimmed}"), &out);
    let summary = format!("read {trimmed} L{from}-{to} ({total} lines)");
    Ok(ToolExecutionOutput::readonly("read", summary, wrapped).with_duration(started))
}

enum ReadTarget {
    Image(ToolExecutionOutput),
    Bytes(Vec<u8>),
}

fn read_confined_or_image(
    workspace_root: &Path,
    trimmed: &str,
    data_dir: Option<&Path>,
    started: Instant,
) -> BistreResult<ReadTarget> {
    let mut file = open_workspace_file_confined(workspace_root, trimmed, "read_not_found")?;
    let mut raw = Vec::new();
    file.by_ref()
        .take(MAX_READ_FILE_BYTES.saturating_add(1))
        .read_to_end(&mut raw)
        .map_err(|_| err_not_found("read_io"))?;
    let image_target = data_dir.and_then(|dir| {
        crate::mime_sniff::sniff(&raw)
            .filter(|m| m.starts_with("image/"))
            .map(|mime| (dir, mime))
    });
    if let Some((store_dir, mime)) = image_target {
        let len = u64::try_from(raw.len()).unwrap_or(u64::MAX);
        if len > MAX_READ_FILE_BYTES {
            let rem = crate::attachments::MAX_ATTACHMENT_BYTES.saturating_sub(len);
            file.take(rem.saturating_add(1))
                .read_to_end(&mut raw)
                .map_err(|_| err_not_found("read_io"))?;
            if u64::try_from(raw.len()).unwrap_or(u64::MAX)
                > crate::attachments::MAX_ATTACHMENT_BYTES
            {
                return Err(err_invalid("file_too_large"));
            }
        }
        let file_name = Path::new(trimmed)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(trimmed)
            .to_owned();
        let att = crate::attachments::store_attachment_bytes(
            store_dir,
            file_name,
            mime.to_owned(),
            &raw,
        )?;
        let len = raw.len();
        let summary = format!("read {trimmed} ({mime}, {len} bytes)");
        let text = format!("# {trimmed} ({mime}, {len} bytes)\nImage loaded for inspection.");
        let mut out = ToolExecutionOutput::readonly("read", summary, text).with_duration(started);
        out.media_attachments = vec![att];
        return Ok(ReadTarget::Image(out));
    }
    if u64::try_from(raw.len()).unwrap_or(u64::MAX) > MAX_READ_FILE_BYTES {
        return Err(err_invalid("file_too_large"));
    }
    Ok(ReadTarget::Bytes(raw))
}

fn format_numbered_read(
    trimmed: &str,
    text: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> (String, usize, usize, usize) {
    let lines: Vec<&str> = text.lines().collect();
    let total = lines.len();
    let from = start_line.unwrap_or(1).max(1);
    let cap = total.min(from.saturating_add(399));
    let to = end_line.unwrap_or(cap).min(total);
    let mut out = String::new();
    push_line(
        &mut out,
        format_args!("# {trimmed} (lines {from}..={to} of {total})"),
    );
    if from <= to
        && let Some(window) = lines.get((from - 1)..to)
    {
        for (offset, line) in window.iter().enumerate() {
            let line_no = from + offset;
            if line.len() > MAX_READ_LINE_BYTES {
                let cut = line.floor_char_boundary(MAX_READ_LINE_BYTES);
                push_line(
                    &mut out,
                    format_args!(
                        "{line_no}: {} [...line truncated: {} bytes total]",
                        line.get(..cut).unwrap_or(line),
                        line.len()
                    ),
                );
            } else {
                push_line(&mut out, format_args!("{line_no}: {line}"));
            }
            if out.len() >= MAX_TOOL_OUTPUT_BYTES {
                push_line(
                    &mut out,
                    format_args!("{TRUNCATED_READ_FOOTER} (stopped at line {line_no} of {total})"),
                );
                break;
            }
        }
        if to < total && out.len() < MAX_TOOL_OUTPUT_BYTES {
            push_line(
                &mut out,
                format_args!(
                    "{TRUNCATED_READ_FOOTER} (lines {}..={total} not shown; read with start_line={})",
                    to + 1,
                    to + 1
                ),
            );
        }
    }
    (out, from, to, total)
}

struct EditRequest<'a> {
    storage: &'a StorageHandle,
    workspace_root: &'a Path,
    thread_id: &'a str,
    run_id: Option<&'a str>,
    node_id: Option<&'a str>,
    rel_path: &'a str,
    checkpoint_path: &'a str,
    target_text: &'a str,
    replacement_text: &'a str,
    expected_hash: Option<&'a str>,
    replace_all: bool,
    freshness: Option<(&'a ReadLedger, &'a str)>,
}

/// Single-read, single-hash confined workspace edit returning the output and post-edit digest.
fn edit_file_confined(req: &EditRequest<'_>) -> BistreResult<(ToolExecutionOutput, String)> {
    let started = Instant::now();
    if is_forbidden_secret_path(req.rel_path) {
        return Err(err_tier("tier3_secret_path_blocked"));
    }

    let dir = crate::fs_tools::open_root(req.workspace_root)?;
    let pre_bytes = read_workspace_file_confined(
        req.workspace_root,
        req.rel_path,
        MAX_READ_FILE_BYTES,
        "edit_not_found",
    )?;
    let before_digest = bytes_blake3(&pre_bytes);
    if let Some((ledger, raw_rel)) = req.freshness {
        ledger.check_fresh(req.thread_id, raw_rel, &before_digest)?;
    }

    let before_text = std::str::from_utf8(&pre_bytes).map_err(|_| err_invalid("invalid_utf8"))?;
    if let Some(exp) = req.expected_hash.map(str::trim).filter(|s| !s.is_empty()) {
        let target_hash = line_range_blake3(req.target_text);
        if !before_digest.starts_with(exp) && target_hash != exp {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolEditHashMismatch,
                format!("expected={exp},actual_target={target_hash}"),
            ));
        }
    }

    let after_text = apply_replacement_with_mode(
        before_text,
        req.target_text,
        req.replacement_text,
        req.replace_all,
    )?;
    let after_digest = bytes_blake3(after_text.as_bytes());
    let unified = compute_unified_diff(before_text, &after_text);

    // Persist pre-image snapshot BEFORE mutating disk so 1-click Rewind is guaranteed crash-safe.
    let cp = req.storage.save_workspace_checkpoint(
        req.thread_id.to_owned(),
        req.run_id.map(str::to_owned),
        req.node_id.map(str::to_owned),
        req.checkpoint_path.to_owned(),
        before_digest,
        after_digest.clone(),
        pre_bytes,
    )?;

    atomic_write_in_workspace(
        req.workspace_root,
        &dir,
        req.rel_path,
        after_text.as_bytes(),
    )?;

    let mut out = ToolExecutionOutput::simple(
        "edit",
        ToolRiskTier::Tier1ReversibleEdit,
        true,
        format!("edited {}", req.rel_path),
        format!("Edited {} (checkpoint {})", req.rel_path, cp.id),
    )
    .with_duration(started);
    out.diff_text = Some(unified);
    out.checkpoint_id = Some(cp.id);
    Ok((out, after_digest))
}

/// Capability-scoped hash-anchored workspace file edit with pre-image SQLite checkpoint & unified diff.
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters for capability-scoped edit, hash check, and checkpoint persistence."
)]
pub(crate) fn tool_edit(
    storage: &StorageHandle,
    workspace_root: &Path,
    thread_id: &str,
    run_id: Option<&str>,
    rel_path: &str,
    target_text: &str,
    replacement_text: &str,
    expected_hash: Option<&str>,
) -> BistreResult<ToolExecutionOutput> {
    tool_edit_with_mode(
        storage,
        workspace_root,
        thread_id,
        run_id,
        None,
        rel_path,
        target_text,
        replacement_text,
        expected_hash,
        false,
    )
}

/// [`tool_edit`] with optional `replace_all` flag.
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters for capability-scoped edit, hash check, and replace mode."
)]
pub(crate) fn tool_edit_with_mode(
    storage: &StorageHandle,
    workspace_root: &Path,
    thread_id: &str,
    run_id: Option<&str>,
    node_id: Option<&str>,
    rel_path: &str,
    target_text: &str,
    replacement_text: &str,
    expected_hash: Option<&str>,
    replace_all: bool,
) -> BistreResult<ToolExecutionOutput> {
    let checkpoint_path = crate::agent_context::root_qualified_path(&[], workspace_root, rel_path);
    let (out, _) = edit_file_confined(&EditRequest {
        storage,
        workspace_root,
        thread_id,
        run_id,
        node_id,
        rel_path,
        checkpoint_path: &checkpoint_path,
        target_text,
        replacement_text,
        expected_hash,
        replace_all,
        freshness: None,
    })?;
    Ok(out)
}

/// Parses arguments and runs a single-target workspace edit with read-ledger freshness checks.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace tool context matching run_workspace_file_tool."
)]
pub(crate) fn run_workspace_edit(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    root: &Path,
    thread_id: &str,
    run_id: Option<&str>,
    node_id: Option<&str>,
    raw_rel: &str,
    rel: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let req = |k| {
        args.get(k)
            .and_then(Value::as_str)
            .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))
    };
    let (target, replacement) = (req("target")?, req("replacement")?);
    let replace_all = args
        .get("replace_all")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let expected_hash = args.get("expected_hash").and_then(Value::as_str);
    let checkpoint_path = crate::agent_context::root_qualified_path(roots, root, rel);
    let (out, after_digest) = edit_file_confined(&EditRequest {
        storage,
        workspace_root: root,
        thread_id,
        run_id,
        node_id,
        rel_path: rel,
        checkpoint_path: &checkpoint_path,
        target_text: target,
        replacement_text: replacement,
        expected_hash,
        replace_all,
        freshness: Some((read_ledger, raw_rel)),
    })?;
    read_ledger.record(thread_id, raw_rel, &after_digest);
    Ok(out)
}

/// Replaces the first (or all, when `replace_all`) `target_text` in `before_text`, keeping a
/// CRLF file CRLF. A missing target names the nearest line.
pub(crate) fn apply_replacement_with_mode(
    before_text: &str,
    target_text: &str,
    replacement_text: &str,
    replace_all: bool,
) -> BistreResult<String> {
    let crlf_file = before_text.contains("\r\n");
    let (target_owned, replacement_owned);
    let (target_text, replacement_text) = if crlf_file && !target_text.contains('\r') {
        target_owned = target_text.replace('\n', "\r\n");
        replacement_owned = replacement_text.replace("\r\n", "\n").replace('\n', "\r\n");
        (target_owned.as_str(), replacement_owned.as_str())
    } else {
        (target_text, replacement_text)
    };
    if target_text.is_empty() || !before_text.contains(target_text) {
        let detail = near_miss_line(before_text, target_text).map_or_else(
            || "target_not_found".to_owned(),
            |line| format!("target_not_found;near_line={line}"),
        );
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolEditHashMismatch,
            detail,
        ));
    }
    if replace_all {
        Ok(before_text.replace(target_text, replacement_text))
    } else {
        Ok(before_text.replacen(target_text, replacement_text, 1))
    }
}
