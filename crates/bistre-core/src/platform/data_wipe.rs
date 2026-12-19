//! Erasing everything Bistre keeps in its data folder (chats, files, settings, keys, caches).
//! The request is a marker file; the erase runs at the next engine start, under the folder's
//! single-writer lock and before the database opens, since an open database cannot be erased.

use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::{BoxFuture, InProcessEngine};

/// The marker that asks the next engine start to erase the data folder.
const WIPE_MARKER: &str = "erase-on-start";
/// The single-writer lock this process holds while it erases (`daemon_launch`).
const KEPT_LOCK: &str = "daemon.lock";
/// Minimal staged remote-deletion queue preserved until drained (`A-026`).
const REMOTE_DELETION_QUEUE: &str = "pending_remote_deletions.json";

fn io_err(detail: &'static str) -> impl Fn(std::io::Error) -> BistreError {
    move |err| {
        tracing::warn!(error = %err, detail, "data erase step failed");
        BistreError::with_detail(DiagnosticKey::InternalError, detail)
    }
}

/// Erases every file in the data folder when a request is pending (no silent entry cap), removes
/// any Linux Secret Service keyring entry (`A-069`), and deletes the `erase-on-start` marker ONLY
/// after verified completion (`A-026`). Returns whether an erase ran.
pub(crate) fn run_pending(data_dir: &Path) -> BistreResult<bool> {
    let marker = data_dir.join(WIPE_MARKER);
    match std::fs::symlink_metadata(&marker) {
        Ok(_) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(io_err("erase_marker")(err)),
    }
    crate::forensic_cleanup::purge_in_memory_and_caches_on_wipe(data_dir);
    let entries = std::fs::read_dir(data_dir).map_err(io_err("erase_list"))?;
    let mut left = 0_usize;
    for entry in entries {
        let entry = entry.map_err(io_err("erase_list"))?;
        let name = entry.file_name();
        if name == KEPT_LOCK || name == WIPE_MARKER || name == REMOTE_DELETION_QUEUE {
            continue;
        }
        let path = entry.path();
        let removed = match entry.file_type() {
            Ok(kind) if kind.is_dir() => std::fs::remove_dir_all(&path),
            Ok(_) => std::fs::remove_file(&path),
            Err(err) => Err(err),
        };
        if let Err(err) = removed {
            left = left.saturating_add(1);
            tracing::warn!(error = %err, "a data folder entry could not be erased");
        }
    }
    crate::vault_key::delete_vault_key_blocking(data_dir);
    if left > 0 {
        tracing::error!(
            left,
            "data erase incomplete; keeping erase-on-start marker for retry"
        );
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            "erase_incomplete",
        ));
    }
    match std::fs::remove_file(&marker) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(io_err("erase_marker")(err)),
    }
    tracing::info!("data folder erased cleanly");
    Ok(true)
}

impl InProcessEngine {
    /// Asks the next start to erase everything Bistre keeps on this device.
    pub fn request_data_wipe(&self) -> BoxFuture<'_, BistreResult<()>> {
        let dir = self.data_dir.clone();
        let marker = self.data_dir.join(WIPE_MARKER);
        Box::pin(crate::off_worker::blocking(move || {
            crate::forensic_cleanup::purge_in_memory_and_caches_on_wipe(&dir);
            bistre_protocol::atomic_write_bytes(&marker, b"").map_err(io_err("erase_request"))
        }))
    }

    /// Withdraws a pending erase; returns whether one was pending.
    pub fn cancel_data_wipe(&self) -> BoxFuture<'_, BistreResult<bool>> {
        let marker = self.data_dir.join(WIPE_MARKER);
        Box::pin(crate::off_worker::blocking(
            move || match std::fs::remove_file(marker) {
                Ok(()) => Ok(true),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
                Err(err) => Err(io_err("erase_cancel")(err)),
            },
        ))
    }

    /// Whether an erase waits for the next start.
    pub fn data_wipe_pending(&self) -> BoxFuture<'_, BistreResult<bool>> {
        let marker = self.data_dir.join(WIPE_MARKER);
        Box::pin(crate::off_worker::blocking(
            move || match std::fs::symlink_metadata(&marker) {
                Ok(_) => Ok(true),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
                Err(err) => Err(io_err("erase_pending")(err)),
            },
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// A pending erase removes the folder's contents once and keeps the writer lock; with no
    /// request nothing is touched.
    #[test]
    fn an_erase_runs_once_and_keeps_the_writer_lock() -> TestResult {
        let dir = tempdir()?;
        bistre_protocol::atomic_write_bytes(&dir.path().join("bistre.sqlite"), b"db")?;
        std::fs::create_dir_all(dir.path().join("attachments"))?;
        bistre_protocol::atomic_write_bytes(&dir.path().join("attachments").join("a.png"), b"x")?;
        bistre_protocol::atomic_write_bytes(&dir.path().join(KEPT_LOCK), b"")?;
        assert!(!run_pending(dir.path())?);
        assert!(std::fs::symlink_metadata(dir.path().join("bistre.sqlite")).is_ok());

        bistre_protocol::atomic_write_bytes(&dir.path().join(WIPE_MARKER), b"")?;
        assert!(run_pending(dir.path())?);
        let left: Vec<_> = std::fs::read_dir(dir.path())?
            .flatten()
            .map(|e| e.file_name())
            .collect();
        assert_eq!(left, [std::ffi::OsString::from(KEPT_LOCK)]);
        assert!(!run_pending(dir.path())?);
        Ok(())
    }
}
