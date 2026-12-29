//! Closed status enums for `run_steps`, `cron_jobs`, `subagent_mailbox`, and `wallet_ledger`.
//!
//! All parsers fail closed (`Option` / `TryFrom<&str, Error = BistreError>`), rejecting unknown
//! strings at storage and IPC boundaries.

#[cfg(test)]
mod tests;

use core::fmt;

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::{BistreError, BistreResult, DiagnosticKey};

macro_rules! impl_closed_str_serde {
    ($ty:ident, $err_msg:literal) => {
        impl Serialize for $ty {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }

        impl<'de> Deserialize<'de> for $ty {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let raw = String::deserialize(deserializer)?;
                Self::try_parse(&raw).ok_or_else(|| serde::de::Error::custom($err_msg))
            }
        }
    };
}

/// Execution status of a journaled step in `run_steps.status`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RunStepStatus {
    Running,
    Completed,
    Failed,
    Cancelled,
    Interrupted,
    Incomplete,
    Retrying,
    Compacting,
    ConfirmedByUser,
    RetryAuthorized,
}

impl RunStepStatus {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Interrupted => "interrupted",
            Self::Incomplete => "incomplete",
            Self::Retrying => "retrying",
            Self::Compacting => "compacting",
            Self::ConfirmedByUser => "confirmed_by_user",
            Self::RetryAuthorized => "retry_authorized",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "running" => Some(Self::Running),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "cancelled" => Some(Self::Cancelled),
            "interrupted" => Some(Self::Interrupted),
            "incomplete" => Some(Self::Incomplete),
            "retrying" => Some(Self::Retrying),
            "compacting" => Some(Self::Compacting),
            "confirmed_by_user" => Some(Self::ConfirmedByUser),
            "retry_authorized" => Some(Self::RetryAuthorized),
            _ => None,
        }
    }
}

impl TryFrom<&str> for RunStepStatus {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_run_step_status")
        })
    }
}

impl fmt::Display for RunStepStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl_closed_str_serde!(RunStepStatus, "invalid run_step status");

/// Lifecycle status of a scheduled job in `cron_jobs.last_status`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
pub enum CronJobStatus {
    #[default]
    Idle,
    Started,
    Triggered,
    Completed,
    Cancelled,
    Stopped,
    ReviewPending,
    ConflictPreserved,
    InvalidSchedule,
    Interrupted(Option<String>),
    Failed(Option<String>),
}

impl CronJobStatus {
    #[must_use]
    pub const fn is_inflight(&self) -> bool {
        matches!(self, Self::Started | Self::Triggered)
    }

    #[must_use]
    pub fn is_failed(&self) -> bool {
        matches!(self, Self::Failed(_))
    }

    #[must_use]
    pub fn failed_with_detail(detail: impl Into<String>) -> Self {
        Self::Failed(normalize_status_detail(detail.into()))
    }

    #[must_use]
    pub fn interrupted_with_detail(detail: impl Into<String>) -> Self {
        Self::Interrupted(normalize_status_detail(detail.into()))
    }

    #[must_use]
    pub fn into_storage_string(self) -> String {
        match self {
            Self::Failed(Some(key)) => format!("failed:{key}"),
            Self::Interrupted(Some(key)) => format!("interrupted:{key}"),
            other => other.to_storage_string(),
        }
    }

    #[must_use]
    pub fn to_storage_string(&self) -> String {
        match self {
            Self::Idle => "idle".to_owned(),
            Self::Started => "started".to_owned(),
            Self::Triggered => "triggered".to_owned(),
            Self::Completed => "completed".to_owned(),
            Self::Cancelled => "cancelled".to_owned(),
            Self::Stopped => "stopped".to_owned(),
            Self::ReviewPending => "review_pending".to_owned(),
            Self::ConflictPreserved => "conflict_preserved".to_owned(),
            Self::InvalidSchedule => "invalid_schedule".to_owned(),
            Self::Interrupted(None) => "interrupted".to_owned(),
            Self::Interrupted(Some(detail)) => format!("interrupted:{detail}"),
            Self::Failed(None) => "failed".to_owned(),
            Self::Failed(Some(detail)) => format!("failed:{detail}"),
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        match trimmed {
            "idle" => Some(Self::Idle),
            "started" => Some(Self::Started),
            "triggered" => Some(Self::Triggered),
            "completed" => Some(Self::Completed),
            "cancelled" => Some(Self::Cancelled),
            "stopped" => Some(Self::Stopped),
            "review_pending" => Some(Self::ReviewPending),
            "conflict_preserved" => Some(Self::ConflictPreserved),
            "invalid_schedule" => Some(Self::InvalidSchedule),
            "interrupted" => Some(Self::Interrupted(None)),
            "failed" => Some(Self::Failed(None)),
            _ => {
                if let Some(detail) = trimmed.strip_prefix("interrupted:").map(str::trim)
                    && !detail.is_empty()
                {
                    return Some(Self::Interrupted(Some(detail.to_owned())));
                }
                if let Some(detail) = trimmed.strip_prefix("failed:").map(str::trim)
                    && !detail.is_empty()
                {
                    return Some(Self::Failed(Some(detail.to_owned())));
                }
                None
            }
        }
    }
}

fn normalize_status_detail(raw: String) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else if trimmed.len() == raw.len() {
        Some(raw)
    } else {
        Some(trimmed.to_owned())
    }
}

impl TryFrom<&str> for CronJobStatus {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_cron_job_status")
        })
    }
}

impl fmt::Display for CronJobStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_storage_string())
    }
}

impl Serialize for CronJobStatus {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.to_storage_string())
    }
}

impl<'de> Deserialize<'de> for CronJobStatus {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Self::try_parse(&raw).ok_or_else(|| serde::de::Error::custom("invalid cron_job status"))
    }
}

/// Sender identity of a `subagent_mailbox` row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubagentMailboxSender {
    User,
    Parent,
}

impl SubagentMailboxSender {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Parent => "parent",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "user" => Some(Self::User),
            "parent" => Some(Self::Parent),
            _ => None,
        }
    }
}

impl TryFrom<&str> for SubagentMailboxSender {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_mailbox_sender")
        })
    }
}

impl fmt::Display for SubagentMailboxSender {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl_closed_str_serde!(SubagentMailboxSender, "invalid mailbox sender");

/// Delivery mode of a `subagent_mailbox` row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubagentMailboxDeliveryMode {
    NextStep,
    Interrupt,
    Continue,
}

impl SubagentMailboxDeliveryMode {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NextStep => "next_step",
            Self::Interrupt => "interrupt",
            Self::Continue => "continue",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "next_step" => Some(Self::NextStep),
            "interrupt" => Some(Self::Interrupt),
            "continue" => Some(Self::Continue),
            _ => None,
        }
    }
}

impl TryFrom<&str> for SubagentMailboxDeliveryMode {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_mailbox_delivery_mode")
        })
    }
}

impl fmt::Display for SubagentMailboxDeliveryMode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl_closed_str_serde!(SubagentMailboxDeliveryMode, "invalid mailbox delivery_mode");

/// Settlement status of a row in `wallet_ledger.status`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WalletLedgerStatus {
    Reserved,
    Settled,
    Estimated,
    Cancelled,
    Unconfirmed,
    Reconciled,
}

impl WalletLedgerStatus {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Reserved => "reserved",
            Self::Settled => "settled",
            Self::Estimated => "estimated",
            Self::Cancelled => "cancelled",
            Self::Unconfirmed => "unconfirmed",
            Self::Reconciled => "reconciled",
        }
    }

    #[must_use]
    pub fn try_parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "reserved" => Some(Self::Reserved),
            "settled" => Some(Self::Settled),
            "estimated" => Some(Self::Estimated),
            "cancelled" => Some(Self::Cancelled),
            "unconfirmed" => Some(Self::Unconfirmed),
            "reconciled" => Some(Self::Reconciled),
            _ => None,
        }
    }
}

impl TryFrom<&str> for WalletLedgerStatus {
    type Error = BistreError;

    fn try_from(raw: &str) -> BistreResult<Self> {
        Self::try_parse(raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_wallet_ledger_status")
        })
    }
}

impl fmt::Display for WalletLedgerStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl_closed_str_serde!(WalletLedgerStatus, "invalid wallet_ledger status");
