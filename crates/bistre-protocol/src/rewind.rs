//! Protocol DTOs for turn-level and single-checkpoint workspace rewind previews and execution.

use serde::{Deserialize, Serialize};

/// What scope a rewind preview or execution targets.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RewindTarget {
    /// Rewind all workspace edits at or after `node_id` (and optionally conversation from `node_id`).
    Turn { node_id: String },
    /// Rewind a single checkpoint and any subsequent agent edits to that file.
    Checkpoint { checkpoint_id: String },
}

#[derive(Deserialize)]
struct RawRewindTarget {
    kind: String,
    #[serde(default)]
    node_id: Option<String>,
    #[serde(default)]
    checkpoint_id: Option<String>,
}

impl<'de> Deserialize<'de> for RewindTarget {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let raw = RawRewindTarget::deserialize(deserializer)?;
        match raw.kind.as_str() {
            "turn" => Ok(Self::Turn {
                node_id: raw
                    .node_id
                    .ok_or_else(|| D::Error::missing_field("node_id"))?,
            }),
            "checkpoint" => Ok(Self::Checkpoint {
                checkpoint_id: raw
                    .checkpoint_id
                    .ok_or_else(|| D::Error::missing_field("checkpoint_id"))?,
            }),
            other => Err(D::Error::unknown_variant(other, &["turn", "checkpoint"])),
        }
    }
}

/// Which state domains a rewind restores.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RewindMode {
    CodeAndConversation,
    CodeOnly,
    ConversationOnly,
    #[serde(other)]
    Unknown,
}

/// Disk operation a rewind will perform for one file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RewindFileAction {
    Restore,
    Delete,
    Recreate,
    #[serde(other)]
    Unknown,
}

/// Preview of one file affected by a rewind, including unified diff and external-conflict status.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindFilePreview {
    pub file_path: String,
    pub action: RewindFileAction,
    pub diff_text: String,
    pub is_binary: bool,
    pub has_external_conflict: bool,
    pub current_blake3: String,
    pub expected_blake3: String,
    pub target_blake3: String,
    pub checkpoint_ids: Vec<String>,
}

/// Complete preview payload returned before any disk or conversation mutation occurs.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindPreview {
    pub thread_id: String,
    pub files: Vec<RewindFilePreview>,
    pub total_checkpoints: u32,
    pub has_conflicts: bool,
    pub active_run_blocking: bool,
}

/// Summary returned after executing a rewind.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindExecutionResult {
    pub restored_files: Vec<String>,
    pub skipped_files: Vec<String>,
    pub safety_checkpoint_ids: Vec<String>,
    pub conversation_rewound: bool,
}
