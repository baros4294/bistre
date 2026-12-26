//! Typed DTOs for Rust-side `@file`, `@diff`, `@memory`, `@thread`, and `@mcp`
//! context mention resolution shared across core, daemon IPC, and FFI.

use serde::{Deserialize, Serialize};

/// Supported `@` context mention kinds resolved natively in Rust.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ContextMentionKind {
    File,
    Diff,
    Memory,
    Thread,
    Mcp,
    #[serde(other)]
    Unknown,
}

/// One mention token requested for resolution (for example `@file:src/lib.rs`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextMentionRequest {
    pub kind: ContextMentionKind,
    /// Target path, query, thread ID, or `server_id:resource_uri` depending on `kind`.
    #[serde(default)]
    pub target: String,
}

/// Resolved context payload returned by the Rust engine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedContextItem {
    pub kind: ContextMentionKind,
    pub target: String,
    pub label: String,
    pub content: String,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_detail: Option<String>,
}

/// Batch resolution response for one composer turn.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolveContextResponse {
    pub items: Vec<ResolvedContextItem>,
}

/// Result of a single-shot reversible context prune (`prune_thread_context`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PruneThreadResult {
    pub pruned: bool,
    pub masked_tools: u32,
    pub excluded_nodes: u32,
    pub tokens_before: u64,
    pub tokens_after: u64,
    pub target_tokens: u64,
    pub below_target: bool,
}
