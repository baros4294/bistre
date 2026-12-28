//! Capability claims, sealed tokens, and verified enforcement guards.

use core::fmt;
use std::path::{Path, PathBuf};

use serde::Serialize;

use super::path_confinement::{has_path_escape, normalize_root, path_is_within};
use super::{CapabilityError, NetworkHostScope, ToolScope};
use crate::{MoneyMicros, ToolRiskTier, TrustPreset};

/// Canonical claims bound inside an unforgeable [`CapabilityToken`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct CapabilityClaims {
    pub turn_id: String,
    pub thread_id: String,
    pub run_id: String,
    pub issued_at_ms: i64,
    pub expires_at_ms: i64,
    pub policy_revision: u64,
    pub trust_preset: TrustPreset,
    pub read_only: bool,
    pub max_risk_tier: ToolRiskTier,
    pub workspace_roots: Vec<PathBuf>,
    pub network_hosts: NetworkHostScope,
    pub tool_scope: ToolScope,
    pub spend_budget_micros: Option<MoneyMicros>,
}

/// Unforgeable per-turn capability token sealed with a keyed BLAKE3 MAC.
#[derive(Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct CapabilityToken {
    claims: CapabilityClaims,
    mac: [u8; 32],
}

impl fmt::Debug for CapabilityToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CapabilityToken")
            .field("claims", &self.claims)
            .field("mac", &"<redacted>")
            .finish()
    }
}

impl CapabilityToken {
    pub(super) const fn from_parts(claims: CapabilityClaims, mac: [u8; 32]) -> Self {
        Self { claims, mac }
    }

    pub(super) const fn mac(&self) -> &[u8; 32] {
        &self.mac
    }

    /// Read-only view of the claims carried by this token.
    pub fn claims(&self) -> &CapabilityClaims {
        &self.claims
    }
}

/// Proof that a [`CapabilityToken`] passed MAC, expiry, and policy-revision verification.
#[derive(Debug, Clone, Copy)]
pub struct VerifiedCapability<'a> {
    claims: &'a CapabilityClaims,
}

impl<'a> VerifiedCapability<'a> {
    pub(super) const fn new(claims: &'a CapabilityClaims) -> Self {
        Self { claims }
    }

    /// Returns the verified capability claims.
    pub const fn claims(&self) -> &'a CapabilityClaims {
        self.claims
    }

    /// Ensures the token belongs to the exact `(thread_id, run_id)` scope.
    pub fn check_scope(&self, thread_id: &str, run_id: &str) -> Result<(), CapabilityError> {
        if self.claims.thread_id != thread_id || self.claims.run_id != run_id {
            return Err(CapabilityError::ScopeMismatch {
                expected: format!("{}:{}", self.claims.thread_id, self.claims.run_id),
                actual: format!("{thread_id}:{run_id}"),
            });
        }
        Ok(())
    }

    /// Ensures `tool_name` (and its `permission_key`) at `risk` is allowed by this capability.
    pub fn check_tool(
        &self,
        tool_name: &str,
        permission_key: &str,
        risk: ToolRiskTier,
    ) -> Result<(), CapabilityError> {
        if self.claims.trust_preset == TrustPreset::Off
            || risk == ToolRiskTier::Tier3Blocked
            || (self.claims.read_only && risk != ToolRiskTier::Tier0ReadOnly)
            || risk.as_u8() > self.claims.max_risk_tier.as_u8()
            || !self.claims.tool_scope.allows(tool_name, permission_key)
        {
            return Err(CapabilityError::ToolDenied {
                tool: tool_name.to_owned(),
            });
        }
        Ok(())
    }

    /// Ensures `root` is equal to or inside one of the token's bound workspace roots.
    pub fn check_workspace_root(&self, root: &Path) -> Result<(), CapabilityError> {
        let norm = normalize_root(root);
        let allowed = !self.claims.workspace_roots.is_empty()
            && self
                .claims
                .workspace_roots
                .iter()
                .any(|bound| path_is_within(&norm, bound));
        if allowed {
            Ok(())
        } else {
            Err(CapabilityError::PathDenied {
                path: root.to_string_lossy().into_owned(),
            })
        }
    }

    /// Ensures `root` is bound and `rel_path` stays strictly inside `root` without traversal.
    pub fn check_workspace_path(&self, root: &Path, rel_path: &str) -> Result<(), CapabilityError> {
        self.check_workspace_root(root)?;
        let trimmed = rel_path.trim();
        if trimmed.is_empty() || trimmed == "." {
            return Ok(());
        }
        if has_path_escape(trimmed) {
            return Err(CapabilityError::PathDenied {
                path: trimmed.to_owned(),
            });
        }
        Ok(())
    }

    /// Ensures `host` is allowed by the token's network host scope.
    pub fn check_network_host(&self, host: &str) -> Result<(), CapabilityError> {
        if self.claims.network_hosts.allows_host(host) {
            Ok(())
        } else {
            Err(CapabilityError::HostDenied {
                host: host.to_owned(),
            })
        }
    }

    /// Extracts the hostname from `raw_url` and checks it against the token's network host scope.
    pub fn check_network_url(&self, raw_url: &str) -> Result<(), CapabilityError> {
        let Some(host) = NetworkHostScope::extract_url_host(raw_url) else {
            return Err(CapabilityError::HostDenied {
                host: raw_url.to_owned(),
            });
        };
        self.check_network_host(&host)
    }

    /// Ensures `estimated_cost` fits inside the token's Wallet Shield spend budget.
    pub fn check_spend_budget(&self, estimated_cost: MoneyMicros) -> Result<(), CapabilityError> {
        if estimated_cost.as_micros() < 0 {
            return Err(CapabilityError::InvalidClaims {
                field: "spend_budget_micros",
            });
        }
        if let Some(remaining) = self.claims.spend_budget_micros
            && estimated_cost > remaining
        {
            return Err(CapabilityError::BudgetExceeded {
                requested: estimated_cost,
                remaining,
            });
        }
        Ok(())
    }
}
