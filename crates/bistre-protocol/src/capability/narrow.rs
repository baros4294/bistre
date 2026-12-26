//! Monotonic capability narrowing and revision-reissue claim intersection.

use std::path::{Component, PathBuf};

use super::path_confinement::{
    normalize_root_lexical, normalize_roots, path_is_within, paths_equal,
    resolve_relative_to_bound, verify_canonical_child_root,
};
use super::{CapabilityClaims, CapabilityError, NetworkHostScope, ToolScope};
use crate::{MoneyMicros, ToolRiskTier};

/// Spend-budget narrowing directive for [`CapabilityNarrowRequest`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SpendBudgetNarrow {
    #[default]
    Inherit,
    Cap(MoneyMicros),
    Uncapped,
}

/// Narrowing request used to derive a strictly attenuated child
/// [`CapabilityToken`](super::CapabilityToken).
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

pub(super) fn validate_claims_basic(claims: &CapabilityClaims) -> Result<(), CapabilityError> {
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
    Ok(())
}

pub(super) fn narrow_claims(
    parent: &CapabilityClaims,
    req: &CapabilityNarrowRequest,
    now_ms: i64,
) -> Result<CapabilityClaims, CapabilityError> {
    let expires_at_ms = match req.expires_at_ms {
        Some(exp) if exp > parent.expires_at_ms => {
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
        None => parent.expires_at_ms,
    };
    let read_only = match req.read_only {
        Some(false) if parent.read_only => {
            return Err(CapabilityError::WideningAttempt { field: "read_only" });
        }
        Some(ro) => ro,
        None => parent.read_only,
    };
    let max_risk_tier = match req.max_risk_tier {
        Some(tier) if tier.as_u8() > parent.max_risk_tier.as_u8() => {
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
        None => parent.max_risk_tier,
    };

    Ok(CapabilityClaims {
        turn_id: req
            .turn_id
            .clone()
            .unwrap_or_else(|| parent.turn_id.clone()),
        thread_id: parent.thread_id.clone(),
        run_id: parent.run_id.clone(),
        issued_at_ms: now_ms,
        expires_at_ms,
        policy_revision: parent.policy_revision,
        trust_preset: parent.trust_preset,
        read_only,
        max_risk_tier,
        workspace_roots: narrow_roots(&parent.workspace_roots, req.workspace_roots.as_deref())?,
        network_hosts: narrow_hosts(&parent.network_hosts, req.network_hosts.as_ref())?,
        tool_scope: narrow_tools(&parent.tool_scope, req.tool_scope.as_ref())?,
        spend_budget_micros: narrow_budget(parent.spend_budget_micros, req.spend_budget)?,
    })
}

pub(super) fn intersect_reissue_claims(
    prev: &CapabilityClaims,
    fresh_parent: CapabilityClaims,
    policy_revision: u64,
    now_ms: i64,
) -> Result<CapabilityClaims, CapabilityError> {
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
    let spend_budget_micros = match (prev.spend_budget_micros, fresh_parent.spend_budget_micros) {
        (None, None) => None,
        (Some(a), None) | (None, Some(a)) => Some(a),
        (Some(a), Some(b)) => Some(a.min(b)),
    };

    Ok(CapabilityClaims {
        turn_id: fresh_parent.turn_id,
        thread_id: prev.thread_id.clone(),
        run_id: prev.run_id.clone(),
        issued_at_ms: now_ms,
        expires_at_ms,
        policy_revision,
        trust_preset,
        read_only,
        max_risk_tier,
        workspace_roots,
        network_hosts,
        tool_scope,
        spend_budget_micros,
    })
}

fn validate_reissue_fresh(
    prev: &CapabilityClaims,
    fresh: &CapabilityClaims,
    now_ms: i64,
) -> Result<(), CapabilityError> {
    validate_claims_basic(fresh)?;
    if now_ms > fresh.expires_at_ms {
        return Err(CapabilityError::Expired {
            expires_at_ms: fresh.expires_at_ms,
            now_ms,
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
