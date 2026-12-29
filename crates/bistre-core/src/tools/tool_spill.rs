//! Tool outputs larger than `TOOL_OUTPUT_SPILL_BYTES` (`32 KiB`) spill to
//! `<data_dir>/tool_blobs/` (atomic write, off the async workers) and the model gets a
//! metadata-first 50/50 head + tail preview (`2 KiB` + `2 KiB`) plus a thread-scoped
//! `blob:<filename>` handle readable via `read`.

mod blob_read;

use std::io::Read as _;
use std::path::Path;

use bistre_crypto::fs_confinement::{ConfinedOpen, open_confined};
use bistre_protocol::{BistreError, DiagnosticKey, ToolRiskTier};
use uuid::Uuid;

use crate::{
    agent_tools::TOOL_OUTPUT_SPILL_BYTES,
    tools::{OutputTrustPolicy, ToolExecutionOutput},
};
use blob_read::ValidatedBlobName;

pub(crate) use blob_read::{blob_grep_schema, grep_thread_blob, read_thread_blob};

const SPILL_HALF_PREVIEW_BYTES: usize = 2 * 1024;
const MAX_SPILL_FILE_BYTES: usize = 64 * 1024 * 1024;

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

/// Writes `bytes` to `dir/filename` atomically with private `0o600` permissions, strict filename
/// confinement, symlink rejection, size cap, and RAII temp-file cleanup on error/drop.
pub(crate) fn write_blob_atomically(
    dir: &Path,
    filename: &str,
    bytes: &[u8],
) -> std::io::Result<()> {
    let valid = ValidatedBlobName::parse_any(filename).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid_blob_filename")
    })?;
    if bytes.len() > MAX_SPILL_FILE_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "blob_exceeds_spill_cap",
        ));
    }
    if let Ok(meta) = std::fs::symlink_metadata(dir)
        && meta.file_type().is_symlink()
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "blob_dir_is_symlink",
        ));
    }
    let dest = dir.join(valid.as_str());
    if let Ok(meta) = std::fs::symlink_metadata(&dest)
        && meta.file_type().is_symlink()
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "blob_dest_is_symlink",
        ));
    }
    bistre_protocol::atomic_write_bytes_private(&dest, bytes)
}

/// Spills outputs larger than `TOOL_OUTPUT_SPILL_BYTES` (`32 KiB`) to `<data_dir>/tool_blobs/`
/// and returns a metadata-first head + tail preview referencing `blob:<filename>`.
fn spill_large_output(data_dir: &Path, thread_id: &str, call_id: &str, text: &str) -> String {
    spill_large_output_with_cap(data_dir, thread_id, call_id, text, MAX_SPILL_FILE_BYTES)
}

fn spill_large_output_with_cap(
    data_dir: &Path,
    thread_id: &str,
    call_id: &str,
    text: &str,
    max_file_bytes: usize,
) -> String {
    let dir = data_dir.join("tool_blobs");
    let safe_id: String = call_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .take(32)
        .collect();
    let label = if safe_id.is_empty() { "call" } else { &safe_id };
    let prefix = thread_blob_prefix(thread_id);
    let filename = format!("{prefix}{label}-{}.txt", Uuid::now_v7().simple());
    let cap = max_file_bytes.min(MAX_SPILL_FILE_BYTES);
    let bounded = text.get(..text.floor_char_boundary(cap)).unwrap_or(text);
    let wrote = match write_blob_atomically(&dir, &filename, bounded.as_bytes()) {
        Ok(()) => true,
        Err(err) => {
            tracing::warn!(error = %err, "tool output blob not saved; keeping a truncated preview");
            false
        }
    };
    spill_preview(text, wrote.then_some(filename.as_str()))
}

fn head_tail_slice(body: &str) -> (String, usize) {
    let head_cut = body.floor_char_boundary(SPILL_HALF_PREVIEW_BYTES);
    let tail_start = body.ceil_char_boundary(body.len().saturating_sub(SPILL_HALF_PREVIEW_BYTES));
    let head = body.get(..head_cut).unwrap_or(body);
    let tail = if tail_start > head_cut {
        body.get(tail_start..).unwrap_or("")
    } else {
        ""
    };
    let omitted = body
        .len()
        .saturating_sub(head.len().saturating_add(tail.len()));
    let preview = if tail.is_empty() {
        head.to_owned()
    } else {
        format!("{head}\n\n[... {omitted} bytes omitted ...]\n\n{tail}")
    };
    (preview, omitted)
}

/// Metadata-first 50/50 head + tail preview (`2 KiB` head + `2 KiB` tail) so exit diagnostics and
/// errors at the end of long build/test logs are preserved without slicing untrusted envelopes.
fn spill_preview(text: &str, saved_as: Option<&str>) -> String {
    let unwrapped =
        crate::tools::untrusted::unwrap_untrusted_envelopes(text, "spilled_tool_output");
    let (preview_body, omitted) = match &unwrapped {
        Some((_, plain)) => head_tail_slice(plain),
        None => head_tail_slice(text),
    };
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
    let final_body = match unwrapped {
        Some((source, _)) => crate::tools::untrusted::wrap_untrusted(&source, &preview_body),
        None => preview_body,
    };
    format!("{header}\n{final_body}")
}

impl ToolExecutionOutput {
    fn simple_owned(
        tool_name: String,
        risk_tier: ToolRiskTier,
        ok: bool,
        summary: String,
        output_text: String,
    ) -> Self {
        Self {
            tool_name,
            risk_tier,
            ok,
            summary,
            output_text,
            diff_text: None,
            checkpoint_id: None,
            duration_ms: 0,
            media_attachments: Vec::new(),
            trust_policy: OutputTrustPolicy::TrustedControl,
        }
    }

    #[inline]
    pub(crate) fn simple(
        tool_name: impl Into<String>,
        risk_tier: ToolRiskTier,
        ok: bool,
        summary: impl Into<String>,
        output_text: impl Into<String>,
    ) -> Self {
        Self::simple_owned(
            tool_name.into(),
            risk_tier,
            ok,
            summary.into(),
            output_text.into(),
        )
    }

    #[inline]
    pub(crate) fn readonly(
        tool_name: impl Into<String>,
        summary: impl Into<String>,
        output_text: impl Into<String>,
    ) -> Self {
        Self::simple_owned(
            tool_name.into(),
            ToolRiskTier::Tier0ReadOnly,
            true,
            summary.into(),
            output_text.into(),
        )
    }

    pub(crate) fn already_framed(mut self) -> Self {
        self.trust_policy = OutputTrustPolicy::AlreadyFramed;
        self
    }

    fn untrusted_source_owned(mut self, source: String, max_bytes: Option<usize>) -> Self {
        self.trust_policy = OutputTrustPolicy::Untrusted { source, max_bytes };
        self
    }

    #[inline]
    pub(crate) fn untrusted_source(
        self,
        source: impl Into<String>,
        max_bytes: Option<usize>,
    ) -> Self {
        self.untrusted_source_owned(source.into(), max_bytes)
    }

    /// Enforces truncate-before-wrap framing on unframed untrusted outputs once, transitioning
    /// to [`OutputTrustPolicy::AlreadyFramed`] so repeated calls never double-wrap.
    pub(crate) fn ensure_framed(&mut self) {
        if let OutputTrustPolicy::Untrusted { source, max_bytes } = &self.trust_policy {
            let cap = max_bytes
                .unwrap_or(crate::tools::MAX_TOOL_OUTPUT_BYTES)
                .min(crate::tools::MAX_TOOL_OUTPUT_BYTES);
            self.output_text =
                crate::tools::untrusted::wrap_untrusted_bounded(source, &self.output_text, cap);
            self.trust_policy = OutputTrustPolicy::AlreadyFramed;
        }
    }

    pub(crate) fn with_duration(mut self, started: std::time::Instant) -> Self {
        self.duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
        self
    }
}

fn err_with_detail_owned(key: DiagnosticKey, detail: String) -> BistreError {
    BistreError::with_detail(key, detail)
}

macro_rules! def_err {
    ($($name:ident => $key:ident),+ $(,)?) => {
        $(#[inline]
        pub(crate) fn $name(detail: impl Into<String>) -> BistreError {
            err_with_detail_owned(DiagnosticKey::$key, detail.into())
        })+
    };
}
def_err!(
    err_invalid => InvalidInput,
    err_tier => ToolTierBlocked,
    err_provider => ProviderRequestFailed,
    err_internal => InternalError,
    err_mcp => McpRequestFailed,
    err_not_found => StorageNotFound,
    err_stream => ProviderStreamInterrupted,
    err_running => RuntimeAlreadyRunning,
    err_path_denied => ToolPathDenied,
    err_blocked => NetworkDestinationBlocked,
    err_approval => ToolApprovalRequired,
    err_wallet => WalletCheckUnavailable,
    err_io => StorageIoError,
    err_price_unknown => WalletPriceUnknown,
    err_export => ExportFailed,
);

#[cfg(feature = "desktop-host")]
def_err!(
    err_ota_check => OtaCheckFailed,
    err_ota_integrity => OtaIntegrityFailed,
    err_stale_read => ToolStaleRead,
);

/// Copies spilled tool blobs from `source_thread_id` to `target_thread_id` prefix on branch fork
/// so forked threads retain readable `blob:` handles without following symlinks or leaking partials.
pub(crate) fn copy_thread_blobs_for_fork(
    data_dir: &Path,
    source_thread_id: &str,
    target_thread_id: &str,
) -> u32 {
    let dir_path = data_dir.join("tool_blobs");
    if std::fs::symlink_metadata(&dir_path).is_ok_and(|meta| meta.file_type().is_symlink()) {
        return 0;
    }
    let Ok(entries) = std::fs::read_dir(&dir_path) else {
        return 0;
    };
    let src_prefix = thread_blob_prefix(source_thread_id);
    let dst_prefix = thread_blob_prefix(target_thread_id);
    let mut copied = 0_u32;
    for entry in entries.flatten() {
        if !entry
            .file_type()
            .is_ok_and(|ft| !ft.is_symlink() && !ft.is_dir())
        {
            continue;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        let Ok(src_name) = ValidatedBlobName::parse_any(&name_str) else {
            continue;
        };
        let Some(suffix) = src_name.as_str().strip_prefix(&src_prefix) else {
            continue;
        };
        let dst_name = format!("{dst_prefix}{suffix}");
        let dst = dir_path.join(&dst_name);
        if std::fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        if copy_single_blob_confined(&dir_path, src_name.as_str(), &dst_name) {
            copied = copied.saturating_add(1);
        }
    }
    copied
}

fn copy_single_blob_confined(dir_path: &Path, src_name: &str, dst_name: &str) -> bool {
    let Ok((file, _)) = open_confined(dir_path, Path::new(src_name), ConfinedOpen::Read) else {
        return false;
    };
    let cap = u64::try_from(MAX_SPILL_FILE_BYTES).unwrap_or(u64::MAX);
    let mut bytes = Vec::new();
    if let Err(err) = file.take(cap.saturating_add(1)).read_to_end(&mut bytes) {
        tracing::warn!(%err, file = %src_name, "failed to read fork tool blob");
        return false;
    }
    if bytes.len() > MAX_SPILL_FILE_BYTES {
        tracing::warn!(file = %src_name, "skipped oversized fork tool blob");
        return false;
    }
    match write_blob_atomically(dir_path, dst_name, &bytes) {
        Ok(()) => true,
        Err(err) => {
            tracing::warn!(%err, file = %src_name, "failed to write fork tool blob");
            false
        }
    }
}

#[cfg(test)]
#[path = "tool_spill_tests.rs"]
mod tests;
