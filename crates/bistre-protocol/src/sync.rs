//! Protocol DTO for local SQLite database restore.

use crate::ThinDeserialize;
use serde::Serialize;

/// Summary returned after restoring a local SQLite backup.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct RestoreDatabaseResult {
    pub safety_backup_path: String,
    pub schema_version: u32,
    pub thread_count: u64,
    pub node_count: u64,
    pub restored_attachments: u32,
    pub restored_providers: u32,
}
