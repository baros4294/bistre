//! Typed storage error classification and canonical diagnostic detail codes.

use crate::{BistreError, DiagnosticKey};

/// Typed storage failure classification so callers and tests distinguish disk-full, read-only,
/// corruption, and downgrade errors instead of collapsing them into generic migration/internal codes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StorageErrorKind {
    StorageDowngradeUnsupported,
    StorageDiskFull,
    StorageReadOnly,
    StorageCorrupt,
    StorageSearchIndexCorrupt,
    StorageIoError,
    StorageBusy,
    StorageMigrationFailed,
    Other,
}

/// Canonical `detail_code` prefix emitted when `PRAGMA user_version > CURRENT_SCHEMA_VERSION`.
pub const STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED: &str = "storage_downgrade_unsupported";
/// Canonical `detail_code` emitted on `SQLITE_READONLY`.
pub const STORAGE_DETAIL_READONLY: &str = "sqlite_readonly";
/// Canonical `detail_code` prefix emitted on `SQLITE_CORRUPT` / `SQLITE_NOTADB` / integrity failures.
pub const STORAGE_DETAIL_CORRUPT: &str = "sqlite_corrupt";

/// Classifies a [`BistreError`] into its typed [`StorageErrorKind`].
#[must_use]
pub fn classify_storage_error(err: &BistreError) -> StorageErrorKind {
    let detail = err.detail_code.as_deref().unwrap_or("");
    if detail.starts_with(STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED) {
        return StorageErrorKind::StorageDowngradeUnsupported;
    }
    if detail == STORAGE_DETAIL_READONLY {
        return StorageErrorKind::StorageReadOnly;
    }
    if detail.starts_with(STORAGE_DETAIL_CORRUPT) {
        return StorageErrorKind::StorageCorrupt;
    }
    match err.key {
        DiagnosticKey::StorageDiskFull => StorageErrorKind::StorageDiskFull,
        DiagnosticKey::StorageSearchIndexCorrupt => StorageErrorKind::StorageSearchIndexCorrupt,
        DiagnosticKey::StorageIoError => StorageErrorKind::StorageIoError,
        DiagnosticKey::StorageBusy => StorageErrorKind::StorageBusy,
        DiagnosticKey::StorageMigrationFailed => StorageErrorKind::StorageMigrationFailed,
        _ => StorageErrorKind::Other,
    }
}
