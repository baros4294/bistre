//! `ToolApprovalBroker`: the single dispatch gate for workspace tool execution (Spec 04 / 06).
//!
//! - Holds a sealed [`CapabilityAuthority`] that mints and verifies short-lived, per-turn
//!   unforgeable capability tokens bound to exact workspace roots, network hosts, tool scopes,
//!   and Wallet Shield spend budgets.
//! - A `ToolExecutionPermit` is bound to the exact `(scope, tool, arguments, policy revision)`,
//!   is neither `Clone` nor serializable, and is claimed at most once (`AtomicBool` CAS).
//! - `invalidate()` bumps both permit and capability policy revisions synchronously: every
//!   outstanding permit and capability token becomes invalid the moment permissions or the
//!   workspace change.

#[path = "approval_claims.rs"]
mod claims;

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bistre_protocol::{
    BistreError, BistreResult, CapabilityAuthority, CapabilityClaims, CapabilityToken,
    DEFAULT_TURN_CAPABILITY_TTL_MS, DiagnosticKey, ToolRiskTier, VerifiedCapability,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission, permission_key};

#[cfg(test)]
pub(crate) use self::claims::WORKSPACE_TOOL_PATH_KEYS;
#[cfg(feature = "desktop-host")]
pub(crate) use self::claims::workspace_path_keys;
use self::claims::{
    build_network_hosts, build_tool_scope, compute_remaining_spend_budget, verify_tool_network,
    verify_tool_paths,
};

/// One-use permission for one exact tool call.
#[derive(Debug)]
pub(crate) struct ToolExecutionPermit {
    scope: String,
    tool: String,
    args_digest: blake3::Hash,
    revision: u64,
    claimed: AtomicBool,
}

/// Canonical digest of tool arguments (sorted-key JSON, streamed directly into `blake3`).
pub(crate) fn args_digest(args: &Value) -> blake3::Hash {
    let mut hasher = blake3::Hasher::new();
    if let Err(err) = serde_json::to_writer(&mut hasher, args) {
        tracing::warn!(
            key = DiagnosticKey::InternalError.as_key(),
            %err,
            "failed to stream tool arguments into blake3 hasher"
        );
    }
    hasher.finalize()
}

/// Issues and verifies permits and per-turn capability tokens; owns the policy revision counter.
#[derive(Debug)]
pub(crate) struct ToolApprovalBroker {
    revision: AtomicU64,
    authority: CapabilityAuthority,
}

impl ToolApprovalBroker {
    /// Creates a new broker sealed with a fresh 32-byte OS CSPRNG capability signing key.
    /// Fails closed if the OS CSPRNG is unavailable.
    pub(crate) fn try_new() -> BistreResult<Self> {
        let vk = bistre_crypto::VaultKey::generate()?;
        Ok(Self {
            revision: AtomicU64::new(0),
            authority: CapabilityAuthority::new(*vk.as_bytes()),
        })
    }

    /// Returns the sealed capability authority for token verification and monotonic narrowing.
    pub(crate) fn authority(&self) -> &CapabilityAuthority {
        &self.authority
    }

    /// Returns the active capability policy revision.
    pub(crate) fn current_revision(&self) -> u64 {
        self.authority.current_revision()
    }

    fn build_turn_capability_claims(
        &self,
        storage: &StorageHandle,
        catalog: &ActiveToolCatalog,
        thread_id: &str,
        run_id: &str,
        turn_id: String,
        now_ms: i64,
    ) -> CapabilityClaims {
        let read_only = catalog.read_only || catalog.policy_unreadable;
        let max_risk_tier = if read_only {
            ToolRiskTier::Tier0ReadOnly
        } else {
            ToolRiskTier::Tier2ExternalSideEffect
        };
        let tool_scope = build_tool_scope(catalog);
        let network_hosts = build_network_hosts(catalog);
        let spend_budget_micros = compute_remaining_spend_budget(storage, thread_id);
        CapabilityClaims {
            turn_id,
            thread_id: thread_id.to_owned(),
            run_id: run_id.to_owned(),
            issued_at_ms: now_ms,
            expires_at_ms: now_ms.saturating_add(DEFAULT_TURN_CAPABILITY_TTL_MS),
            policy_revision: self.authority.current_revision(),
            trust_preset: catalog.trust_preset,
            read_only,
            max_risk_tier,
            workspace_roots: catalog.workspace_roots.clone(),
            network_hosts,
            tool_scope,
            spend_budget_micros,
        }
    }

    /// Mints a short-lived, per-turn capability token from the active workspace roots, network
    /// host rules, trust policy, tool permissions, and remaining Wallet Shield spend budget.
    pub(crate) fn mint_turn_capability(
        &self,
        storage: &StorageHandle,
        catalog: &ActiveToolCatalog,
        thread_id: &str,
        run_id: &str,
        turn_id: String,
        now_ms: i64,
    ) -> BistreResult<CapabilityToken> {
        let claims =
            self.build_turn_capability_claims(storage, catalog, thread_id, run_id, turn_id, now_ms);
        self.authority.mint(claims).map_err(BistreError::from)
    }

    /// Reissues an existing capability token at the current policy revision by monotonically
    /// intersecting its claims with freshly resolved parent policy claims.
    #[expect(
        clippy::too_many_arguments,
        reason = "Mirrors mint_turn_capability plus the existing token being monotonically reissued."
    )]
    pub(crate) fn reissue_approved_capability(
        &self,
        storage: &StorageHandle,
        fresh_catalog: &ActiveToolCatalog,
        existing: &CapabilityToken,
        thread_id: &str,
        run_id: &str,
        turn_id: String,
        now_ms: i64,
    ) -> BistreResult<CapabilityToken> {
        let fresh_claims = self.build_turn_capability_claims(
            storage,
            fresh_catalog,
            thread_id,
            run_id,
            turn_id,
            now_ms,
        );
        self.authority
            .reissue_monotonic(existing, fresh_claims, now_ms)
            .map_err(BistreError::from)
    }

    /// Verifies that `catalog.capability_token` is authentic, active, scoped to `(thread_id, run_id)`,
    /// and permits `tool_name`, `risk`, and all path/network arguments in `args`.
    #[expect(
        clippy::too_many_arguments,
        reason = "Single verification entry point binding token, scope, tool, risk, and arguments."
    )]
    pub(crate) fn verify_tool_capability<'a>(
        &self,
        catalog: &'a ActiveToolCatalog,
        thread_id: &str,
        run_id: &str,
        tool_name: &str,
        risk: ToolRiskTier,
        args: &Value,
        now_ms: i64,
    ) -> BistreResult<VerifiedCapability<'a>> {
        let token = catalog
            .capability_token
            .as_ref()
            .ok_or_else(|| crate::tool_spill::err_approval("capability_token_missing"))?;
        let verified = self
            .authority
            .verify(token, now_ms)
            .map_err(BistreError::from)?;
        verified
            .check_scope(thread_id, run_id)
            .map_err(BistreError::from)?;
        verified
            .check_tool(tool_name, permission_key(tool_name), risk)
            .map_err(BistreError::from)?;
        if crate::agent_tools::resolve_compound_permission(&catalog.permissions, tool_name, args)
            == Some(ToolPermission::Off)
        {
            return Err(BistreError::from(
                bistre_protocol::CapabilityError::ToolDenied {
                    tool: tool_name.to_owned(),
                },
            ));
        }
        verify_tool_paths(verified, tool_name, args)?;
        verify_tool_network(verified, catalog, tool_name, args)?;
        Ok(verified)
    }

    /// Issues a permit for an approved (or auto-approved Tier 0) call.
    pub(crate) fn issue(&self, scope: &str, tool: &str, args: &Value) -> ToolExecutionPermit {
        ToolExecutionPermit {
            scope: scope.to_owned(),
            tool: tool.to_owned(),
            args_digest: args_digest(args),
            revision: self.revision.load(Ordering::Acquire),
            claimed: AtomicBool::new(false),
        }
    }

    /// Claims `permit` for exactly this call. Fails if the call differs in any way, the policy
    /// changed since issue, or the permit was already used.
    pub(crate) fn claim(
        &self,
        permit: &ToolExecutionPermit,
        scope: &str,
        tool: &str,
        args: &Value,
    ) -> BistreResult<()> {
        let mismatch = permit.scope != scope
            || permit.tool != tool
            || permit.args_digest != args_digest(args)
            || permit.revision != self.revision.load(Ordering::Acquire);
        if mismatch
            || permit
                .claimed
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
        {
            return Err(crate::tool_spill::err_approval("permit_invalid"));
        }
        Ok(())
    }

    /// Synchronously revokes every outstanding permit and capability token.
    pub(crate) fn invalidate(&self) {
        self.revision.fetch_add(1, Ordering::AcqRel);
        self.authority.invalidate();
    }
}

#[cfg(test)]
#[path = "approval_tests.rs"]
mod tests;
