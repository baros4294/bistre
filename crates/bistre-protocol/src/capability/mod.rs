//! Pure per-turn capability tokens with keyed BLAKE3 authentication and strict monotonic
//! narrowing for workspace roots, network hosts, tool scopes, expiry, and Wallet Shield budgets.

use core::fmt;

use crate::{BistreError, DiagnosticKey, MoneyMicros};

mod authority;
mod narrow;
mod path_confinement;
mod scopes;
mod token;

pub use authority::CapabilityAuthority;
pub use narrow::{CapabilityNarrowRequest, SpendBudgetNarrow};
pub use scopes::{NetworkHostScope, ToolScope};
pub use token::{CapabilityClaims, CapabilityToken, VerifiedCapability};

/// Default lifetime for a single turn capability token (15 minutes).
pub const DEFAULT_TURN_CAPABILITY_TTL_MS: i64 = 15 * 60 * 1_000;

/// Structured failure reasons for capability minting, verification, narrowing, and enforcement.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CapabilityError {
    InvalidSignature,
    InvalidClaims {
        field: &'static str,
    },
    Expired {
        expires_at_ms: i64,
        now_ms: i64,
    },
    Revoked {
        token_revision: u64,
        current_revision: u64,
    },
    WideningAttempt {
        field: &'static str,
    },
    ScopeMismatch {
        expected: String,
        actual: String,
    },
    ToolDenied {
        tool: String,
    },
    PathDenied {
        path: String,
    },
    HostDenied {
        host: String,
    },
    BudgetExceeded {
        requested: MoneyMicros,
        remaining: MoneyMicros,
    },
}

impl fmt::Display for CapabilityError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSignature => f.write_str("capability token signature invalid"),
            Self::InvalidClaims { field } => write!(f, "invalid capability claim: {field}"),
            Self::Expired {
                expires_at_ms,
                now_ms,
            } => {
                write!(f, "capability token expired ({expires_at_ms} < {now_ms})")
            }
            Self::Revoked {
                token_revision,
                current_revision,
            } => {
                write!(
                    f,
                    "capability token revoked (rev {token_revision} != {current_revision})"
                )
            }
            Self::WideningAttempt { field } => {
                write!(f, "capability narrowing cannot widen {field}")
            }
            Self::ScopeMismatch { expected, actual } => {
                write!(
                    f,
                    "capability scope mismatch (expected {expected}, got {actual})"
                )
            }
            Self::ToolDenied { tool } => write!(f, "capability denies tool `{tool}`"),
            Self::PathDenied { path } => write!(f, "capability denies path `{path}`"),
            Self::HostDenied { host } => write!(f, "capability denies host `{host}`"),
            Self::BudgetExceeded {
                requested,
                remaining,
            } => write!(
                f,
                "capability spend budget exceeded (requested {}, remaining {})",
                requested.as_micros(),
                remaining.as_micros()
            ),
        }
    }
}

impl std::error::Error for CapabilityError {}

impl From<CapabilityError> for BistreError {
    fn from(err: CapabilityError) -> Self {
        match err {
            CapabilityError::InvalidSignature => Self::with_detail(
                DiagnosticKey::CryptoSignatureInvalid,
                "capability_mac_invalid",
            ),
            CapabilityError::InvalidClaims { field } => Self::with_detail(
                DiagnosticKey::InvalidInput,
                format!("capability_claim:{field}"),
            ),
            CapabilityError::Expired { .. } => {
                Self::with_detail(DiagnosticKey::ToolApprovalRequired, "capability_expired")
            }
            CapabilityError::Revoked { .. } => {
                Self::with_detail(DiagnosticKey::ToolApprovalRequired, "capability_revoked")
            }
            CapabilityError::WideningAttempt { field } => Self::with_detail(
                DiagnosticKey::ToolTierBlocked,
                format!("capability_widening:{field}"),
            ),
            CapabilityError::ScopeMismatch { .. } => Self::with_detail(
                DiagnosticKey::ToolApprovalRequired,
                "capability_scope_mismatch",
            ),
            CapabilityError::ToolDenied { tool } => Self::with_detail(
                DiagnosticKey::ToolTierBlocked,
                format!("capability_tool:{tool}"),
            ),
            CapabilityError::PathDenied { .. } => {
                Self::with_detail(DiagnosticKey::ToolPathDenied, "capability_path_denied")
            }
            CapabilityError::HostDenied { .. } => Self::with_detail(
                DiagnosticKey::NetworkDestinationBlocked,
                "capability_host_denied",
            ),
            CapabilityError::BudgetExceeded { .. } => Self::with_detail(
                DiagnosticKey::WalletCeilingExceeded,
                "capability_budget_exceeded",
            ),
        }
    }
}

#[cfg(test)]
mod tests;
