//! Protocol DTO for local SQLite database restore.

use serde::{Deserialize, Serialize};

/// Summary returned after restoring a local SQLite backup.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RestoreDatabaseResult {
    pub safety_backup_path: String,
    pub schema_version: u32,
    pub thread_count: u64,
    pub node_count: u64,
    pub restored_attachments: u32,
    pub restored_providers: u32,
}
