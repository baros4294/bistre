//! Core value primitives shared across protocol, storage, core, and daemon crates:
//! exact fixed-point micro-USD accounting, thread modes, node roles, vault state,
//! health snapshots, and poisoned-mutex recovery.

use crate::ThinDeserialize;
use serde::{Deserialize, Serialize};

use crate::{BistreError, BistreResult, DiagnosticKey};

/// Exact fixed-point currency amount in micro-USD (`1 USD = 1_000_000` micros).
///
/// Guarantees deterministic, lossless accounting for Wallet Shield budgets and ledgers.
#[must_use]
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(transparent)]
pub struct MoneyMicros(pub i64);

impl MoneyMicros {
    /// Zero micro-USD.
    pub const ZERO: Self = Self(0);

    /// Constructs a monetary value from exact micro-USD.
    pub const fn from_micros(micros: i64) -> Self {
        Self(micros)
    }

    pub const fn as_micros(self) -> i64 {
        self.0
    }

    /// Saturating addition guaranteed never to wrap or panic.
    pub const fn saturating_add(self, rhs: Self) -> Self {
        Self(self.0.saturating_add(rhs.0))
    }
}

/// Universal conversation interaction mode for a thread: `Act` (full replies and tool
/// execution) or `Plan` (read-only analysis, research, and planning).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThreadMode {
    Plan,
    #[serde(other)]
    Act,
}

impl ThreadMode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Act => "act",
            Self::Plan => "plan",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "act" | "chat" | "code" | "build" => Some(Self::Act),
            "plan" => Some(Self::Plan),
            _ => None,
        }
    }
}

impl TryFrom<&str> for ThreadMode {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_thread_mode")
        })
    }
}

/// Role of a canonical DAG node in local conversation history.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeRole {
    System,
    User,
    Assistant,
    Tool,
    #[serde(other)]
    Unknown,
}

impl NodeRole {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "user",
            Self::Assistant => "assistant",
            Self::Tool => "tool",
            Self::Unknown => "unknown",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "system" => Some(Self::System),
            "user" => Some(Self::User),
            "assistant" => Some(Self::Assistant),
            "tool" => Some(Self::Tool),
            _ => None,
        }
    }
}

impl TryFrom<&str> for NodeRole {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_node_role")
        })
    }
}

/// Runtime health state of the node-local secret vault.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VaultState {
    /// Vault key is loaded and verified; reads and writes succeed.
    #[default]
    Unlocked,
    /// Provided key does not match the vault check entry; existing vault is preserved intact.
    KeyMismatch,
    /// Vault JSON is malformed or contains an unsupported sealed format version.
    Corrupt,
    /// No vault key is currently available; sealed entries are unreadable and writes fail closed.
    #[serde(other)]
    Locked,
}

/// Live health and telemetry-free diagnostic snapshot of the Rust engine & SQLite WAL store.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct AppHealthSnapshot {
    pub core_version: String,
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
    pub active_runs: u32,
    pub status_key: DiagnosticKey,
    #[serde(default)]
    pub vault_state: VaultState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vault_detail: Option<String>,
}

/// Locks `mutex`, recovering the inner value if a previous holder panicked (`clippy.toml` bans raw `Mutex::lock`).
pub fn lock_or_recover<'a, T>(
    mutex: &'a std::sync::Mutex<T>,
    what: &'static str,
) -> std::sync::MutexGuard<'a, T> {
    #[expect(clippy::disallowed_methods, reason = "the single sanctioned lock site")]
    let result = mutex.lock();
    result.unwrap_or_else(|poisoned| {
        tracing::error!(lock = what, "mutex poisoned; recovering its data");
        poisoned.into_inner()
    })
}
