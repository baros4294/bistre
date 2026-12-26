//! Pure per-turn capability tokens with keyed BLAKE3 authentication and strict monotonic
//! narrowing for workspace roots, network hosts, tool scopes, expiry, and Wallet Shield budgets.

use core::fmt;
use std::collections::BTreeSet;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};

use crate::path_utils::{normalize_path_lexical, normalize_windows_verbatim};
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

fn normalize_root(path: &Path) -> PathBuf {
    let stripped = normalize_windows_verbatim(path.to_path_buf());
    normalize_path_lexical(&stripped)
}

fn normalize_roots(roots: &[PathBuf]) -> Vec<PathBuf> {
    let mut out = Vec::with_capacity(roots.len());
    for root in roots {
        let norm = normalize_root(root);
        if !norm.as_os_str().is_empty() && !out.iter().any(|existing| existing == &norm) {
            out.push(norm);
        }
    }
    out
}

fn path_is_within(candidate: &Path, bound: &Path) -> bool {
    if cfg!(windows) {
        let c = candidate.to_string_lossy().to_ascii_lowercase();
        let b = bound.to_string_lossy().to_ascii_lowercase();
        let b_trimmed = b.trim_end_matches(['\\', '/']);
        c == b_trimmed
            || c.strip_prefix(b_trimmed)
                .is_some_and(|rest| rest.starts_with('\\') || rest.starts_with('/'))
    } else {
        candidate == bound || candidate.starts_with(bound)
    }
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

fn narrow_roots(
    parent: &[PathBuf],
    requested: Option<&[PathBuf]>,
) -> Result<Vec<PathBuf>, CapabilityError> {
    let Some(req) = requested else {
        return Ok(parent.to_vec());
    };
    let mut out = Vec::with_capacity(req.len());
    for raw in req {
        if raw.components().any(|c| matches!(c, Component::ParentDir)) {
            return Err(CapabilityError::WideningAttempt {
                field: "workspace_roots",
            });
        }
        let norm = normalize_root(raw);
        if !parent.iter().any(|bound| path_is_within(&norm, bound)) {
            return Err(CapabilityError::WideningAttempt {
                field: "workspace_roots",
            });
        }
        if !out.iter().any(|existing| existing == &norm) {
            out.push(norm);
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
