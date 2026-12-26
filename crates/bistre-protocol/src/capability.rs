//! Pure per-turn capability tokens with keyed BLAKE3 authentication and strict monotonic
//! narrowing for workspace roots, network hosts, tool scopes, expiry, and Wallet Shield budgets.

use core::fmt;
use std::collections::BTreeSet;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

#[cfg(any(windows, test))]
use crate::path_utils::strip_windows_verbatim_path;
use crate::path_utils::{
    canonicalize_existing_ancestor, normalize_path_lexical, normalize_windows_verbatim,
};
use crate::{BistreError, DiagnosticKey, MoneyMicros, ToolRiskTier, TrustPreset};

const CAPABILITY_DOMAIN_SEP: &[u8] = b"bistre.capability.v1\0";

/// Default lifetime for a single turn capability token (15 minutes).
pub const DEFAULT_TURN_CAPABILITY_TTL_MS: i64 = 15 * 60 * 1_000;

/// Network egress host scope bound to a capability token.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "hosts")]
pub enum NetworkHostScope {
    #[default]
    DenyAll,
    AllowList(BTreeSet<String>),
    AnyPublic,
}

impl NetworkHostScope {
    /// Normalizes a hostname to lowercase ASCII without trailing dots or path/port delimiters.
    pub fn normalize_host(raw: &str) -> Option<String> {
        let trimmed = raw.trim().trim_end_matches('.').to_ascii_lowercase();
        let valid = !trimmed.is_empty()
            && !trimmed.contains(['/', '\\', ':', '?', '#', '@'])
            && !trimmed.chars().any(|c| c.is_whitespace() || c.is_control());
        valid.then_some(trimmed)
    }

    /// Extracts and normalizes the hostname from an `http://` or `https://` URL.
    pub fn extract_url_host(raw_url: &str) -> Option<String> {
        let trimmed = raw_url.trim();
        let after_scheme = trimmed
            .strip_prefix("https://")
            .or_else(|| trimmed.strip_prefix("http://"))
            .or_else(|| {
                let (scheme, rest) = trimmed.split_once("://")?;
                let lower = scheme.to_ascii_lowercase();
                (lower == "https" || lower == "http").then_some(rest)
            })?;
        let authority = after_scheme.split(['/', '?', '#']).next()?;
        let host_port = authority.rsplit_once('@').map_or(authority, |(_, hp)| hp);
        let host = if let Some(rest) = host_port.strip_prefix('[') {
            rest.split(']').next()?
        } else {
            host_port.split(':').next()?
        };
        Self::normalize_host(host)
    }

    /// Builds a normalized allowlist scope from raw host strings.
    pub fn allow_hosts(hosts: impl IntoIterator<Item = impl AsRef<str>>) -> Self {
        let set: BTreeSet<String> = hosts
            .into_iter()
            .filter_map(|h| Self::normalize_host(h.as_ref()))
            .collect();
        if set.is_empty() {
            Self::DenyAll
        } else {
            Self::AllowList(set)
        }
    }

    /// Returns `true` when `host` is permitted by this scope.
    pub fn allows_host(&self, host: &str) -> bool {
        let Some(norm) = Self::normalize_host(host) else {
            return false;
        };
        match self {
            Self::DenyAll => false,
            Self::AllowList(allowed) => allowed.contains(&norm),
            Self::AnyPublic => true,
        }
    }

    /// Returns `true` when `self` is strictly no wider than `parent`.
    pub fn is_subset_of(&self, parent: &Self) -> bool {
        match (self, parent) {
            (Self::DenyAll, _) | (Self::AnyPublic | Self::AllowList(_), Self::AnyPublic) => true,
            (Self::AllowList(child), Self::AllowList(par)) => child
                .iter()
                .all(|h| Self::normalize_host(h).is_some_and(|n| par.contains(&n))),
            (Self::AllowList(_) | Self::AnyPublic, Self::DenyAll)
            | (Self::AnyPublic, Self::AllowList(_)) => false,
        }
    }

    /// Returns the strict intersection of `self` and `other` (never wider than either).
    #[must_use]
    pub fn intersect(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::DenyAll, _) | (_, Self::DenyAll) => Self::DenyAll,
            (Self::AnyPublic, scope) | (scope, Self::AnyPublic) => scope.clone().normalized(),
            (Self::AllowList(a), Self::AllowList(b)) => {
                let norm_b: BTreeSet<String> =
                    b.iter().filter_map(|h| Self::normalize_host(h)).collect();
                let inter = a
                    .iter()
                    .filter_map(|h| Self::normalize_host(h))
                    .filter(|h| norm_b.contains(h));
                Self::allow_hosts(inter)
            }
        }
    }

    fn normalized(self) -> Self {
        match self {
            Self::AllowList(hosts) => Self::allow_hosts(hosts),
            other => other,
        }
    }
}

/// Tool capability set bound to a capability token.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "kind", content = "tools")]
pub enum ToolScope {
    #[default]
    DenyAll,
    AllowList(BTreeSet<String>),
    AllExceptDenied(BTreeSet<String>),
}

impl ToolScope {
    /// Returns `true` when a tool identified by `tool_name` and `permission_key` is allowed.
    pub fn allows(&self, tool_name: &str, permission_key: &str) -> bool {
        match self {
            Self::DenyAll => false,
            Self::AllowList(allowed) => allowed.contains(tool_name),
            Self::AllExceptDenied(denied) => {
                !denied.contains(tool_name) && !denied.contains(permission_key)
            }
        }
    }

    /// Returns `true` when `self` is strictly no wider than `parent`.
    pub fn is_subset_of(&self, parent: &Self) -> bool {
        match (self, parent) {
            (Self::DenyAll, _) => true,
            (Self::AllowList(child), Self::AllowList(par)) => child.is_subset(par),
            (Self::AllowList(child), Self::AllExceptDenied(par_denied)) => {
                child.iter().all(|t| !par_denied.contains(t))
            }
            (Self::AllExceptDenied(child_denied), Self::AllExceptDenied(par_denied)) => {
                par_denied.is_subset(child_denied)
            }
            (Self::AllowList(_) | Self::AllExceptDenied(_), Self::DenyAll)
            | (Self::AllExceptDenied(_), Self::AllowList(_)) => false,
        }
    }
    /// Returns the strict intersection of `self` and `other` (never wider than either).
    #[must_use]
    pub fn intersect(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::DenyAll, _) | (_, Self::DenyAll) => Self::DenyAll,
            (Self::AllowList(a), Self::AllowList(b)) => {
                let inter: BTreeSet<String> = a.intersection(b).cloned().collect();
                if inter.is_empty() {
                    Self::DenyAll
                } else {
                    Self::AllowList(inter)
                }
            }
            (Self::AllowList(allowed), Self::AllExceptDenied(denied))
            | (Self::AllExceptDenied(denied), Self::AllowList(allowed)) => {
                let kept: BTreeSet<String> = allowed
                    .iter()
                    .filter(|t| !denied.contains(*t))
                    .cloned()
                    .collect();
                if kept.is_empty() {
                    Self::DenyAll
                } else {
                    Self::AllowList(kept)
                }
            }
            (Self::AllExceptDenied(a), Self::AllExceptDenied(b)) => {
                Self::AllExceptDenied(a.union(b).cloned().collect())
            }
        }
    }
}

/// Canonical claims bound inside an unforgeable [`CapabilityToken`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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

/// Spend-budget narrowing directive for [`CapabilityNarrowRequest`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SpendBudgetNarrow {
    #[default]
    Inherit,
    Cap(MoneyMicros),
    Uncapped,
}

/// Narrowing request used to derive a strictly attenuated child [`CapabilityToken`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CapabilityNarrowRequest {
    pub turn_id: Option<String>,
    pub expires_at_ms: Option<i64>,
    pub read_only: Option<bool>,
    pub max_risk_tier: Option<ToolRiskTier>,
    pub workspace_roots: Option<Vec<PathBuf>>,
    pub network_hosts: Option<NetworkHostScope>,
    pub tool_scope: Option<ToolScope>,
    pub spend_budget: SpendBudgetNarrow,
}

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

/// Unforgeable per-turn capability token sealed with a keyed BLAKE3 MAC.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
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

/// Sealed minting and verification authority for per-turn capability tokens.
pub struct CapabilityAuthority {
    mac_key: [u8; 32],
    revision: AtomicU64,
}

impl fmt::Debug for CapabilityAuthority {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CapabilityAuthority")
            .field("revision", &self.current_revision())
            .finish_non_exhaustive()
    }
}

impl CapabilityAuthority {
    /// Creates an authority sealed with a 32-byte key.
    pub const fn new(mac_key: [u8; 32]) -> Self {
        Self {
            mac_key,
            revision: AtomicU64::new(0),
        }
    }

    /// Returns the active policy revision stamped into newly minted tokens.
    pub fn current_revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }

    /// Synchronously revokes all previously minted tokens by advancing the policy revision.
    pub fn invalidate(&self) -> u64 {
        self.revision.fetch_add(1, Ordering::AcqRel).wrapping_add(1)
    }

    /// Mints a new unforgeable capability token bound to the current policy revision.
    pub fn mint(&self, mut claims: CapabilityClaims) -> Result<CapabilityToken, CapabilityError> {
        if claims.turn_id.trim().is_empty() {
            return Err(CapabilityError::InvalidClaims { field: "turn_id" });
        }
        if claims.expires_at_ms < claims.issued_at_ms {
            return Err(CapabilityError::InvalidClaims {
                field: "expires_at_ms",
            });
        }
        if claims
            .spend_budget_micros
            .is_some_and(|b| b.as_micros() < 0)
        {
            return Err(CapabilityError::InvalidClaims {
                field: "spend_budget_micros",
            });
        }
        claims.policy_revision = self.current_revision();
        claims.workspace_roots = normalize_roots(&claims.workspace_roots);
        claims.network_hosts = claims.network_hosts.normalized();
        let mac = self.compute_mac(&claims)?;
        Ok(CapabilityToken { claims, mac })
    }

    /// Verifies MAC authenticity, active policy revision, and non-expiration at `now_ms`.
    pub fn verify<'a>(
        &self,
        token: &'a CapabilityToken,
        now_ms: i64,
    ) -> Result<VerifiedCapability<'a>, CapabilityError> {
        let expected = self.compute_mac(&token.claims)?;
        if blake3::Hash::from(token.mac) != blake3::Hash::from(expected) {
            return Err(CapabilityError::InvalidSignature);
        }
        let current_revision = self.current_revision();
        if token.claims.policy_revision != current_revision {
            return Err(CapabilityError::Revoked {
                token_revision: token.claims.policy_revision,
                current_revision,
            });
        }
        if now_ms > token.claims.expires_at_ms {
            return Err(CapabilityError::Expired {
                expires_at_ms: token.claims.expires_at_ms,
                now_ms,
            });
        }
        Ok(VerifiedCapability {
            claims: &token.claims,
        })
    }

    /// Derives a strictly narrowed child token from a verified `parent` token.
    /// Any attempt to widen roots, hosts, tools, read-only, risk tier, expiry, or budget fails.
    pub fn narrow(
        &self,
        parent: &CapabilityToken,
        req: &CapabilityNarrowRequest,
        now_ms: i64,
    ) -> Result<CapabilityToken, CapabilityError> {
        let verified = self.verify(parent, now_ms)?;
        let p = verified.claims();

        let expires_at_ms = match req.expires_at_ms {
            Some(exp) if exp > p.expires_at_ms => {
                return Err(CapabilityError::WideningAttempt {
                    field: "expires_at_ms",
                });
            }
            Some(exp) if exp < now_ms => {
                return Err(CapabilityError::Expired {
                    expires_at_ms: exp,
                    now_ms,
                });
            }
            Some(exp) => exp,
            None => p.expires_at_ms,
        };
        let read_only = match req.read_only {
            Some(false) if p.read_only => {
                return Err(CapabilityError::WideningAttempt { field: "read_only" });
            }
            Some(ro) => ro,
            None => p.read_only,
        };
        let max_risk_tier = match req.max_risk_tier {
            Some(tier) if tier.as_u8() > p.max_risk_tier.as_u8() => {
                return Err(CapabilityError::WideningAttempt {
                    field: "max_risk_tier",
                });
            }
            Some(tier) if read_only && tier != ToolRiskTier::Tier0ReadOnly => {
                return Err(CapabilityError::WideningAttempt {
                    field: "max_risk_tier",
                });
            }
            Some(tier) => tier,
            None if read_only => ToolRiskTier::Tier0ReadOnly,
            None => p.max_risk_tier,
        };
        let workspace_roots = narrow_roots(&p.workspace_roots, req.workspace_roots.as_deref())?;
        let network_hosts = narrow_hosts(&p.network_hosts, req.network_hosts.as_ref())?;
        let tool_scope = narrow_tools(&p.tool_scope, req.tool_scope.as_ref())?;
        let spend_budget_micros = narrow_budget(p.spend_budget_micros, req.spend_budget)?;

        let child_claims = CapabilityClaims {
            turn_id: req.turn_id.clone().unwrap_or_else(|| p.turn_id.clone()),
            thread_id: p.thread_id.clone(),
            run_id: p.run_id.clone(),
            issued_at_ms: now_ms,
            expires_at_ms,
            policy_revision: p.policy_revision,
            trust_preset: p.trust_preset,
            read_only,
            max_risk_tier,
            workspace_roots,
            network_hosts,
            tool_scope,
            spend_budget_micros,
        };
        self.mint(child_claims)
    }

    /// Reissues an authenticated `existing` token at the current policy revision by taking the
    /// strict monotonic intersection of `existing` and `fresh_parent` claims.
    ///
    /// Fails closed if `existing` has an invalid MAC or is expired, if `fresh_parent` is invalid
    /// or expired, or if `(thread_id, run_id)` do not match. Never widens any claim beyond
    /// either `existing` or `fresh_parent`.
    pub fn reissue_monotonic(
        &self,
        existing: &CapabilityToken,
        fresh_parent: CapabilityClaims,
        now_ms: i64,
    ) -> Result<CapabilityToken, CapabilityError> {
        let expected_mac = self.compute_mac(&existing.claims)?;
        if blake3::Hash::from(existing.mac) != blake3::Hash::from(expected_mac) {
            return Err(CapabilityError::InvalidSignature);
        }
        let prev = &existing.claims;
        if now_ms > prev.expires_at_ms {
            return Err(CapabilityError::Expired {
                expires_at_ms: prev.expires_at_ms,
                now_ms,
            });
        }
        validate_reissue_fresh(prev, &fresh_parent, now_ms)?;

        let expires_at_ms = prev.expires_at_ms.min(fresh_parent.expires_at_ms);
        let trust_preset = prev.trust_preset.strictest(fresh_parent.trust_preset);
        let read_only = prev.read_only || fresh_parent.read_only;
        let max_risk_tier = if read_only {
            ToolRiskTier::Tier0ReadOnly
        } else if prev.max_risk_tier.as_u8() <= fresh_parent.max_risk_tier.as_u8() {
            prev.max_risk_tier
        } else {
            fresh_parent.max_risk_tier
        };
        let workspace_roots = intersect_roots(
            &prev.workspace_roots,
            &normalize_roots(&fresh_parent.workspace_roots),
        );
        let network_hosts = prev.network_hosts.intersect(&fresh_parent.network_hosts);
        let tool_scope = prev.tool_scope.intersect(&fresh_parent.tool_scope);
        let spend_budget_micros = match (prev.spend_budget_micros, fresh_parent.spend_budget_micros)
        {
            (None, None) => None,
            (Some(a), None) | (None, Some(a)) => Some(a),
            (Some(a), Some(b)) => Some(a.min(b)),
        };

        self.mint(CapabilityClaims {
            turn_id: fresh_parent.turn_id,
            thread_id: prev.thread_id.clone(),
            run_id: prev.run_id.clone(),
            issued_at_ms: now_ms,
            expires_at_ms,
            policy_revision: self.current_revision(),
            trust_preset,
            read_only,
            max_risk_tier,
            workspace_roots,
            network_hosts,
            tool_scope,
            spend_budget_micros,
        })
    }

    fn compute_mac(&self, claims: &CapabilityClaims) -> Result<[u8; 32], CapabilityError> {
        let encoded = serde_json::to_vec(claims).map_err(|_| CapabilityError::InvalidClaims {
            field: "serialization",
        })?;
        let mut hasher = blake3::Hasher::new_keyed(&self.mac_key);
        hasher.update(CAPABILITY_DOMAIN_SEP);
        hasher.update(&encoded);
        Ok(*hasher.finalize().as_bytes())
    }
}

fn normalize_root_lexical(path: &Path) -> PathBuf {
    let stripped = normalize_windows_verbatim(path.to_path_buf());
    normalize_path_lexical(&stripped)
}

fn normalize_root(path: &Path) -> PathBuf {
    let lexical = normalize_root_lexical(path);
    normalize_root_lexical(&canonicalize_existing_ancestor(&lexical))
}

fn normalize_roots(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::with_capacity(roots.len());
    for root in roots {
        let norm = normalize_root(root);
        if !norm.as_os_str().is_empty() && !out.iter().any(|existing| paths_equal(existing, &norm))
        {
            out.push(norm);
        }
    }
    out
}

#[cfg(any(windows, test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WindowsRootKind {
    Drive(u8),
    Unc,
    RootOnly,
    Relative,
}

#[cfg(any(windows, test))]
fn parse_windows_path(raw: &str) -> Option<(WindowsRootKind, Vec<String>)> {
    let stripped = strip_windows_verbatim_path(PathBuf::from(raw));
    let unified = stripped.to_string_lossy().replace('/', "\\");
    let (kind, rest) = if let Some(unc) = unified.strip_prefix("\\\\") {
        (WindowsRootKind::Unc, unc)
    } else if let [drive, b':', b'\\', ..] = unified.as_bytes()
        && drive.is_ascii_alphabetic()
        && let Some(after) = unified.get(3..)
    {
        (WindowsRootKind::Drive(drive.to_ascii_lowercase()), after)
    } else if let Some(rooted) = unified.strip_prefix('\\') {
        (WindowsRootKind::RootOnly, rooted)
    } else {
        (WindowsRootKind::Relative, unified.as_str())
    };
    let mut segs = Vec::new();
    for seg in rest.split('\\') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return None;
        }
        segs.push(seg.to_owned());
    }
    if kind == WindowsRootKind::Unc && segs.len() < 2 {
        return None;
    }
    Some((kind, segs))
}

#[cfg(any(windows, test))]
fn strip_windows_path_prefix(candidate: &str, bound: &str) -> Option<PathBuf> {
    let (cand_kind, cand_segs) = parse_windows_path(candidate)?;
    let (bound_kind, bound_segs) = parse_windows_path(bound)?;
    if cand_kind != bound_kind || cand_segs.len() < bound_segs.len() {
        return None;
    }
    let matches = bound_segs
        .iter()
        .zip(cand_segs.iter())
        .all(|(b, c)| b.eq_ignore_ascii_case(c));
    if !matches {
        return None;
    }
    let mut rel = PathBuf::new();
    for seg in cand_segs.iter().skip(bound_segs.len()) {
        rel.push(seg);
    }
    Some(rel)
}

fn strip_path_prefix(candidate: &Path, bound: &Path) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        strip_windows_path_prefix(&candidate.to_string_lossy(), &bound.to_string_lossy())
    }
    #[cfg(not(windows))]
    {
        match candidate.strip_prefix(bound) {
            Ok(rel) => Some(rel.to_path_buf()),
            Err(_) => None,
        }
    }
}

fn paths_equal(a: &Path, b: &Path) -> bool {
    strip_path_prefix(a, b).is_some_and(|rel| rel.as_os_str().is_empty())
}

fn path_is_within(candidate: &Path, bound: &Path) -> bool {
    strip_path_prefix(candidate, bound).is_some()
}

fn has_path_escape(raw: &str) -> bool {
    raw.contains('\0')
        || raw.starts_with(['/', '\\'])
        || Path::new(raw).is_absolute()
        || Path::new(raw).components().any(|c| {
            matches!(
                c,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        })
        || raw.replace('\\', "/").split('/').any(|seg| seg == "..")
}

fn validate_reissue_fresh(
    prev: &CapabilityClaims,
    fresh: &CapabilityClaims,
    now_ms: i64,
) -> Result<(), CapabilityError> {
    if fresh.turn_id.trim().is_empty() {
        return Err(CapabilityError::InvalidClaims { field: "turn_id" });
    }
    if fresh.expires_at_ms < fresh.issued_at_ms {
        return Err(CapabilityError::InvalidClaims {
            field: "expires_at_ms",
        });
    }
    if now_ms > fresh.expires_at_ms {
        return Err(CapabilityError::Expired {
            expires_at_ms: fresh.expires_at_ms,
            now_ms,
        });
    }
    if fresh.spend_budget_micros.is_some_and(|b| b.as_micros() < 0) {
        return Err(CapabilityError::InvalidClaims {
            field: "spend_budget_micros",
        });
    }
    if prev.thread_id != fresh.thread_id || prev.run_id != fresh.run_id {
        return Err(CapabilityError::ScopeMismatch {
            expected: format!("{}:{}", prev.thread_id, prev.run_id),
            actual: format!("{}:{}", fresh.thread_id, fresh.run_id),
        });
    }
    Ok(())
}

fn intersect_roots(prev: &[PathBuf], fresh: &[PathBuf]) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    for a in prev {
        if fresh.iter().any(|b| path_is_within(a, b)) && !out.iter().any(|e| paths_equal(e, a)) {
            out.push(a.clone());
        }
    }
    for b in fresh {
        if prev.iter().any(|a| path_is_within(b, a)) && !out.iter().any(|e| paths_equal(e, b)) {
            out.push(b.clone());
        }
    }
    out
}

fn is_symlink_or_reparse(path: &Path) -> std::io::Result<bool> {
    let meta = std::fs::symlink_metadata(path)?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        Ok(meta.file_type().is_symlink()
            || (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
    }
    #[cfg(not(windows))]
    {
        Ok(meta.file_type().is_symlink())
    }
}

fn relative_via_canonical_ancestor(norm_lex: &Path, canon_bound: &Path) -> Option<PathBuf> {
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = norm_lex;
    let mut matched: Option<PathBuf> = None;
    loop {
        match std::fs::canonicalize(cur) {
            Ok(canon_cur) => {
                let norm_cur = normalize_root_lexical(&canon_cur);
                if paths_equal(&norm_cur, canon_bound) {
                    let mut rel = PathBuf::new();
                    for seg in tail.iter().rev() {
                        rel.push(seg);
                    }
                    matched = Some(rel);
                } else if matched.is_some() {
                    break;
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return None,
        }
        let Some(name) = cur.file_name() else {
            break;
        };
        let Some(parent) = cur.parent() else {
            break;
        };
        tail.push(name.to_os_string());
        cur = parent;
    }
    matched
}

struct ResolvedChildRoot {
    bound_lex: PathBuf,
    canon_bound: Option<PathBuf>,
    rel: PathBuf,
}

fn resolve_relative_to_bound(
    bound: &Path,
    norm_lex: &Path,
) -> Result<Option<ResolvedChildRoot>, CapabilityError> {
    let widening = || CapabilityError::WideningAttempt {
        field: "workspace_roots",
    };
    let bound_lex = normalize_root_lexical(bound);
    if bound_lex.has_root() && !norm_lex.has_root() {
        return Ok(None);
    }
    let canon_bound = match std::fs::canonicalize(&bound_lex) {
        Ok(c) => Some(normalize_root_lexical(&c)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return Err(widening()),
    };
    if let Some(ref cb) = canon_bound
        && let Some(rel) = strip_path_prefix(norm_lex, cb)
    {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound: Some(cb.clone()),
            rel,
        }));
    }
    if let Some(rel) = strip_path_prefix(norm_lex, &bound_lex) {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound,
            rel,
        }));
    }
    if let Some(cb) = canon_bound {
        if let Some(rel) = relative_via_canonical_ancestor(norm_lex, &cb) {
            return Ok(Some(ResolvedChildRoot {
                bound_lex,
                canon_bound: Some(cb),
                rel,
            }));
        }
        return Ok(None);
    }
    let norm_anc = normalize_root(norm_lex);
    if let Some(rel) = strip_path_prefix(&norm_anc, &bound_lex) {
        return Ok(Some(ResolvedChildRoot {
            bound_lex,
            canon_bound: None,
            rel,
        }));
    }
    Ok(None)
}

fn verify_canonical_child_root(resolved: ResolvedChildRoot) -> Result<PathBuf, CapabilityError> {
    let widening = || CapabilityError::WideningAttempt {
        field: "workspace_roots",
    };
    let ResolvedChildRoot {
        bound_lex,
        canon_bound,
        rel,
    } = resolved;
    let Some(canon_bound) = canon_bound else {
        let mut cur = bound_lex;
        for comp in rel.components() {
            match comp {
                Component::CurDir => {}
                Component::Normal(seg) => cur.push(seg),
                Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                    return Err(widening());
                }
            }
        }
        return Ok(cur);
    };
    let mut cur = canon_bound.clone();
    let mut missing = false;
    for comp in rel.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                cur.push(seg);
                if !missing {
                    match is_symlink_or_reparse(&cur) {
                        Ok(false) => {}
                        Err(err) if err.kind() == std::io::ErrorKind::NotFound => missing = true,
                        Ok(true) | Err(_) => return Err(widening()),
                    }
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(widening());
            }
        }
    }
    match std::fs::canonicalize(&cur) {
        Ok(canon_child) => {
            let norm_child = normalize_root_lexical(&canon_child);
            if path_is_within(&norm_child, &canon_bound) {
                Ok(norm_child)
            } else {
                Err(widening())
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(cur),
        Err(_) => Err(widening()),
    }
}

fn narrow_roots(
    parent: &[PathBuf],
    requested: Option<&[PathBuf]>,
) -> Result<Vec<PathBuf>, CapabilityError> {
    let Some(req) = requested else {
        return Ok(parent.to_vec());
    };
    let mut out: Vec<PathBuf> = Vec::with_capacity(req.len());
    for raw in req {
        if raw.components().any(|c| matches!(c, Component::ParentDir)) {
            return Err(CapabilityError::WideningAttempt {
                field: "workspace_roots",
            });
        }
        let norm_lex = normalize_root_lexical(raw);
        let mut matched = None;
        for bound in parent {
            if let Some(found) = resolve_relative_to_bound(bound, &norm_lex)? {
                matched = Some(found);
                break;
            }
        }
        let Some(resolved) = matched else {
            return Err(CapabilityError::WideningAttempt {
                field: "workspace_roots",
            });
        };
        let verified = verify_canonical_child_root(resolved)?;
        if !out.iter().any(|existing| paths_equal(existing, &verified)) {
            out.push(verified);
        }
    }
    Ok(out)
}

fn narrow_hosts(
    parent: &NetworkHostScope,
    requested: Option<&NetworkHostScope>,
) -> Result<NetworkHostScope, CapabilityError> {
    let Some(req) = requested else {
        return Ok(parent.clone());
    };
    let norm = req.clone().normalized();
    if norm.is_subset_of(parent) {
        Ok(norm)
    } else {
        Err(CapabilityError::WideningAttempt {
            field: "network_hosts",
        })
    }
}

fn narrow_tools(
    parent: &ToolScope,
    requested: Option<&ToolScope>,
) -> Result<ToolScope, CapabilityError> {
    let Some(req) = requested else {
        return Ok(parent.clone());
    };
    if req.is_subset_of(parent) {
        Ok(req.clone())
    } else {
        Err(CapabilityError::WideningAttempt {
            field: "tool_scope",
        })
    }
}

fn narrow_budget(
    parent: Option<MoneyMicros>,
    requested: SpendBudgetNarrow,
) -> Result<Option<MoneyMicros>, CapabilityError> {
    match (parent, requested) {
        (_, SpendBudgetNarrow::Inherit) => Ok(parent),
        (Some(_), SpendBudgetNarrow::Uncapped) => Err(CapabilityError::WideningAttempt {
            field: "spend_budget_micros",
        }),
        (None, SpendBudgetNarrow::Uncapped) => Ok(None),
        (_, SpendBudgetNarrow::Cap(child)) if child.as_micros() < 0 => {
            Err(CapabilityError::InvalidClaims {
                field: "spend_budget_micros",
            })
        }
        (Some(p_cap), SpendBudgetNarrow::Cap(c_cap)) if c_cap > p_cap => {
            Err(CapabilityError::WideningAttempt {
                field: "spend_budget_micros",
            })
        }
        (_, SpendBudgetNarrow::Cap(c_cap)) => Ok(Some(c_cap)),
    }
}

#[cfg(test)]
#[path = "capability_tests.rs"]
mod tests;
