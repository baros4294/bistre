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

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bistre_protocol::{
    BistreError, BistreResult, CapabilityAuthority, CapabilityClaims, CapabilityToken,
    DEFAULT_TURN_CAPABILITY_TTL_MS, MoneyMicros, NetworkHostScope, ToolRiskTier, ToolScope,
    TrustPreset, VerifiedCapability,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission, permission_key};

/// One-use permission for one exact tool call.
#[derive(Debug)]
pub(crate) struct ToolExecutionPermit {
    scope: String,
    tool: String,
    args_digest: String,
    revision: u64,
    claimed: AtomicBool,
}

/// Canonical digest of tool arguments (sorted-key JSON, `blake3`).
pub(crate) fn args_digest(args: &Value) -> String {
    blake3::hash(args.to_string().as_bytes())
        .to_hex()
        .as_str()
        .to_owned()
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

/// Internal and frozen-manifest turn utility tools that may execute without appearing in
/// `catalog.canonical_schemas` (all workspace/side-effect tools remain fail-closed unless advertised).
const INTERNAL_UTILITY_TOOLS: &[&str] = &[
    "diff",
    "history_search",
    "history_open",
    "goal_complete",
    "task_control",
    "context_prune",
];

fn build_tool_scope(catalog: &ActiveToolCatalog) -> ToolScope {
    if catalog.trust_preset == TrustPreset::Off {
        return ToolScope::DenyAll;
    }
    let disabled_mcp: BTreeSet<String> = catalog
        .disabled_mcp_tools
        .iter()
        .map(|(srv, remote)| crate::mcp::sanitize::exposed_mcp_tool_name(&srv.id, remote))
        .collect();
    let is_enabled = |name: &str| {
        crate::agent_tools::resolve_compound_permission(&catalog.permissions, name, &Value::Null)
            != Some(ToolPermission::Off)
    };
    let mut allowed = BTreeSet::new();
    for schema in &catalog.canonical_schemas {
        let name = crate::context_breakdown::schema_name(schema);
        if !name.is_empty() && !disabled_mcp.contains(name) && is_enabled(name) {
            allowed.insert(name.to_owned());
        }
    }
    for exposed in catalog.mcp_dispatch.keys() {
        if !disabled_mcp.contains(exposed) {
            allowed.insert(exposed.clone());
        }
    }
    if !catalog.deferred_mcp_schemas.is_empty() {
        for meta in ["mcp_search", "mcp_schema", "mcp_call"] {
            if is_enabled(meta) {
                allowed.insert(meta.to_owned());
            }
        }
    }
    if (allowed.contains("read") || allowed.contains("glob")) && is_enabled("fs_list") {
        allowed.insert("fs_list".to_owned());
    }
    if (allowed.contains("write") || allowed.contains("edit")) && is_enabled("edit") {
        for legacy in ["fs_write", "fs_multi_edit", "fs_move", "fs_delete"] {
            if is_enabled(legacy) {
                allowed.insert(legacy.to_owned());
            }
        }
    }
    for &util in INTERNAL_UTILITY_TOOLS {
        if is_enabled(util) {
            allowed.insert(util.to_owned());
        }
    }
    if allowed.is_empty() {
        ToolScope::DenyAll
    } else {
        ToolScope::AllowList(allowed)
    }
}

fn build_network_hosts(catalog: &ActiveToolCatalog) -> NetworkHostScope {
    if catalog.trust_preset == TrustPreset::Off {
        return NetworkHostScope::DenyAll;
    }
    let web_fetch_allowed = catalog.permissions.get("web_fetch") != Some(&ToolPermission::Off);
    let public_search = catalog
        .web_search_endpoint
        .as_deref()
        .is_some_and(|e| matches!(e.trim(), "auto" | "duckduckgo"));
    if web_fetch_allowed || public_search {
        return NetworkHostScope::AnyPublic;
    }
    let mut hosts = Vec::new();
    if let Some(ep) = catalog.web_search_endpoint.as_deref() {
        let raw = ep.trim().strip_prefix("searxng:").unwrap_or(ep.trim());
        if let Some(host) = NetworkHostScope::extract_url_host(raw) {
            hosts.push(host);
        }
    }
    for (srv, _) in catalog.mcp_dispatch.values() {
        if !srv.url.trim().is_empty()
            && let Some(host) = NetworkHostScope::extract_url_host(&srv.url)
        {
            hosts.push(host);
        }
    }
    NetworkHostScope::allow_hosts(hosts)
}

fn compute_remaining_spend_budget(storage: &StorageHandle, thread_id: &str) -> Option<MoneyMicros> {
    let settings = match storage.load_settings() {
        Ok(s) => s,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        }
    };
    let thread_cap = match crate::provider_prefs::load_thread_spend_limit(storage, thread_id) {
        Ok(cap) => cap,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "thread spend cap unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        }
    };
    let mut remaining: Option<MoneyMicros> = None;
    if let Some(daily_cap) = settings.wallet_daily_ceiling_micros {
        let Ok(spent_today) =
            storage.sum_wallet_spend_since_micros(crate::turn_context::utc_day_start_unix_ms())
        else {
            tracing::warn!(
                "daily wallet spend unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        };
        let rem = MoneyMicros::from_micros(
            daily_cap
                .as_micros()
                .saturating_sub(spent_today.as_micros())
                .max(0),
        );
        remaining = Some(rem);
    }
    if let Some(chat_cap) = thread_cap {
        let Ok(thread_spent) = storage.thread_spend_micros(thread_id) else {
            tracing::warn!(
                "thread wallet spend unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        };
        let rem = MoneyMicros::from_micros(
            chat_cap
                .as_micros()
                .saturating_sub(thread_spent.as_micros())
                .max(0),
        );
        remaining = Some(remaining.map_or(rem, |prev| prev.min(rem)));
    }
    remaining
}

fn verify_tool_paths(
    verified: VerifiedCapability<'_>,
    tool_name: &str,
    args: &Value,
) -> BistreResult<()> {
    let roots = &verified.claims().workspace_roots;
    if tool_name == "shell" {
        if let Some(primary) = roots.first() {
            verified
                .check_workspace_root(primary)
                .map_err(BistreError::from)?;
        }
        return Ok(());
    }
    if tool_name == "speculative_edit" {
        let Some(primary) = roots.first() else {
            return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
        };
        verified
            .check_workspace_root(primary)
            .map_err(BistreError::from)?;
        if let Some(ops) = args.get("operations").and_then(Value::as_array) {
            for op in ops {
                if let Some(raw) = op.get("path").and_then(Value::as_str) {
                    let Some((root, rel)) =
                        crate::agent_context::resolve_workspace_path(roots, raw)
                    else {
                        return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
                    };
                    verified
                        .check_workspace_path(root, rel)
                        .map_err(BistreError::from)?;
                }
            }
        }
        return Ok(());
    }
    if !matches!(
        tool_name,
        "read"
            | "edit"
            | "write"
            | "grep"
            | "glob"
            | "fs_list"
            | "fs_write"
            | "fs_multi_edit"
            | "fs_move"
            | "fs_delete"
    ) {
        return Ok(());
    }
    if tool_name == "read"
        && args
            .get("path")
            .and_then(Value::as_str)
            .is_some_and(|p| p.trim().starts_with("blob:"))
    {
        return Ok(());
    }
    let path_keys: &[&str] = match tool_name {
        "grep" => &["subpath"],
        "glob" => &["pattern"],
        "fs_move" => &["from", "to"],
        _ => &["path", "file_path", "rel_path"],
    };
    for key in path_keys {
        if let Some(raw) = args.get(*key).and_then(Value::as_str) {
            let Some((root, rel)) = crate::agent_context::resolve_workspace_path(roots, raw) else {
                return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
            };
            verified
                .check_workspace_path(root, rel)
                .map_err(BistreError::from)?;
        }
    }
    if roots.is_empty() {
        return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
    }
    Ok(())
}

fn verify_tool_network(
    verified: VerifiedCapability<'_>,
    catalog: &ActiveToolCatalog,
    tool_name: &str,
    args: &Value,
) -> BistreResult<()> {
    if tool_name == "web_fetch"
        && let Some(url) = args.get("url").and_then(Value::as_str)
    {
        verified.check_network_url(url).map_err(BistreError::from)?;
    } else if tool_name == "web_search" {
        let raw_ep = catalog.web_search_endpoint.as_deref().unwrap_or("");
        let resolved_url = crate::web_search::resolve_search_endpoint_url(raw_ep)?;
        verified
            .check_network_url(&resolved_url)
            .map_err(BistreError::from)?;
    } else if let Some((srv, _)) = catalog.mcp_dispatch.get(tool_name)
        && !srv.url.trim().is_empty()
    {
        verified
            .check_network_url(&srv.url)
            .map_err(BistreError::from)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn permits_are_exact_one_use_and_revoked_synchronously() -> BistreResult<()> {
        let broker = ToolApprovalBroker::try_new()?;
        let args = json!({"command": "cargo test"});
        let permit = broker.issue("thread-1", "shell", &args);
        assert!(
            broker
                .claim(
                    &permit,
                    "thread-1",
                    "shell",
                    &json!({"command": "rm -rf /"})
                )
                .is_err()
        );
        assert!(broker.claim(&permit, "thread-2", "shell", &args).is_err());
        assert!(broker.claim(&permit, "thread-1", "shell", &args).is_ok());
        assert!(
            broker.claim(&permit, "thread-1", "shell", &args).is_err(),
            "second claim must fail"
        );

        let revokable = broker.issue("thread-1", "shell", &args);
        broker.invalidate();
        assert!(
            broker
                .claim(&revokable, "thread-1", "shell", &args)
                .is_err(),
            "invalidate must revoke outstanding permits immediately"
        );
        Ok(())
    }

    #[test]
    fn try_new_produces_distinct_signing_keys_across_instances()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("distinct.sqlite"))?;
        let broker_a = ToolApprovalBroker::try_new()?;
        let broker_b = ToolApprovalBroker::try_new()?;
        let catalog = ActiveToolCatalog {
            canonical_schemas: vec![json!({"name": "read"})],
            trust_preset: TrustPreset::GuidedCraft,
            ..ActiveToolCatalog::default()
        };
        let now_ms = 1_700_000_000_000;
        let token = broker_a.mint_turn_capability(
            &storage,
            &catalog,
            "t1",
            "r1",
            "r1:turn:1".to_owned(),
            now_ms,
        )?;
        assert!(broker_a.authority().verify(&token, now_ms).is_ok());
        assert_eq!(
            broker_b.authority().verify(&token, now_ms).err(),
            Some(bistre_protocol::CapabilityError::InvalidSignature)
        );
        Ok(())
    }

    #[test]
    fn capability_tokens_are_revoked_with_broker_invalidation_and_reject_missing_token()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cap.sqlite"))?;
        let broker = ToolApprovalBroker::try_new()?;
        let ws = dir.path().join("ws");
        std::fs::create_dir_all(&ws)?;
        let mut catalog = ActiveToolCatalog {
            canonical_schemas: vec![json!({"name": "read"}), json!({"name": "speculative_edit"})],
            trust_preset: TrustPreset::GuidedCraft,
            workspace_root: Some(ws.clone()),
            workspace_roots: vec![ws],
            ..ActiveToolCatalog::default()
        };
        let now_ms = 1_700_000_000_000;
        let read_args = json!({"path": "a.txt"});

        // Missing token fails closed.
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "read",
                    ToolRiskTier::Tier0ReadOnly,
                    &read_args,
                    now_ms
                )
                .is_err()
        );

        let token = broker.mint_turn_capability(
            &storage,
            &catalog,
            "t1",
            "r1",
            "r1:turn:1".to_owned(),
            now_ms,
        )?;
        catalog.capability_token = Some(token);
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "read",
                    ToolRiskTier::Tier0ReadOnly,
                    &read_args,
                    now_ms + 1_000
                )
                .is_ok()
        );

        // Path escape rejected by capability verification.
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "read",
                    ToolRiskTier::Tier0ReadOnly,
                    &json!({"path": "../outside.txt"}),
                    now_ms + 1_000
                )
                .is_err()
        );

        // Speculative edit enforces capability path checks for every operation.
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "speculative_edit",
                    ToolRiskTier::Tier2ExternalSideEffect,
                    &json!({
                        "operations": [{"op": "write", "path": "src/lib.rs", "content": "ok"}],
                        "verify": [{"command": "cargo check"}]
                    }),
                    now_ms + 1_000
                )
                .is_ok()
        );
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "speculative_edit",
                    ToolRiskTier::Tier2ExternalSideEffect,
                    &json!({
                        "operations": [{"op": "write", "path": "../outside.rs", "content": "bad"}],
                        "verify": [{"command": "cargo check"}]
                    }),
                    now_ms + 1_000
                )
                .is_err()
        );

        // Broker invalidation revokes the capability token immediately.
        broker.invalidate();
        assert!(
            broker
                .verify_tool_capability(
                    &catalog,
                    "t1",
                    "r1",
                    "read",
                    ToolRiskTier::Tier0ReadOnly,
                    &read_args,
                    now_ms + 1_000
                )
                .is_err()
        );
        Ok(())
    }

    #[test]
    fn verify_tool_network_rejects_default_web_search_under_deny_all_and_restricted_hosts()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("net.sqlite"))?;
        let broker = ToolApprovalBroker::try_new()?;
        let now_ms = 1_700_000_000_000;
        let args = json!({"query": "bistre security"});

        for backend in ["auto", "duckduckgo"] {
            let mut catalog = ActiveToolCatalog {
                canonical_schemas: vec![json!({"name": "web_search"})],
                trust_preset: TrustPreset::GuidedCraft,
                web_search_endpoint: Some(backend.to_owned()),
                ..ActiveToolCatalog::default()
            };
            let parent = broker.mint_turn_capability(
                &storage,
                &catalog,
                "t1",
                "r1",
                "r1:turn:1".to_owned(),
                now_ms,
            )?;

            for scope in [
                NetworkHostScope::DenyAll,
                NetworkHostScope::allow_hosts(["example.com"]),
            ] {
                let narrowed = broker.authority().narrow(
                    &parent,
                    &bistre_protocol::CapabilityNarrowRequest {
                        network_hosts: Some(scope),
                        ..Default::default()
                    },
                    now_ms,
                )?;
                catalog.capability_token = Some(narrowed);
                let err = broker
                    .verify_tool_capability(
                        &catalog,
                        "t1",
                        "r1",
                        "web_search",
                        ToolRiskTier::Tier2ExternalSideEffect,
                        &args,
                        now_ms,
                    )
                    .err()
                    .ok_or("expected web_search host denial")?;
                assert_eq!(
                    err.key,
                    bistre_protocol::DiagnosticKey::NetworkDestinationBlocked
                );
            }

            let allowed = broker.authority().narrow(
                &parent,
                &bistre_protocol::CapabilityNarrowRequest {
                    network_hosts: Some(NetworkHostScope::allow_hosts(["html.duckduckgo.com"])),
                    ..Default::default()
                },
                now_ms,
            )?;
            catalog.capability_token = Some(allowed);
            assert!(
                broker
                    .verify_tool_capability(
                        &catalog,
                        "t1",
                        "r1",
                        "web_search",
                        ToolRiskTier::Tier2ExternalSideEffect,
                        &args,
                        now_ms,
                    )
                    .is_ok()
            );
        }
        Ok(())
    }

    #[test]
    fn structural_capability_and_sandbox_invariants_hold() -> Result<(), Box<dyn std::error::Error>>
    {
        let tool_batch_dir =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/agent/tool_batch");
        let mut tool_batch_files = Vec::new();
        for entry in std::fs::read_dir(&tool_batch_dir)? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|ext| ext.to_str()) == Some("rs") {
                let name = entry.file_name().to_string_lossy().into_owned();
                let src = std::fs::read_to_string(&path)?;
                tool_batch_files.push((name, src));
            }
        }
        assert!(
            !tool_batch_files.is_empty(),
            "crates/bistre-core/src/agent/tool_batch/ must contain production Rust sources"
        );
        for (name, src) in &tool_batch_files {
            assert!(
                !src.contains("mint_turn_capability"),
                "tool_batch/{name} must use monotonic reissue instead of calling mint_turn_capability directly"
            );
            assert!(
                !src.contains("clippy::too_many_lines")
                    && !src.contains("clippy::cognitive_complexity"),
                "tool_batch/{name} must not suppress clippy::too_many_lines or clippy::cognitive_complexity"
            );
        }
        let subagent_src = include_str!("spawn_subagent.rs");
        assert!(
            subagent_src.contains(".check_spend_budget("),
            "spawn_subagent.rs must enforce VerifiedCapability::check_spend_budget in production code"
        );
        let approval_src = include_str!("approval.rs");
        let prod_end = approval_src
            .find("#[cfg(test)]")
            .unwrap_or(approval_src.len());
        let prod_src = approval_src.get(..prod_end).unwrap_or("");
        assert!(
            !prod_src.contains("cap-fallback"),
            "ToolApprovalBroker must fail closed on CSPRNG failure without a fallback seed"
        );
        let fn_start = approval_src
            .find("fn verify_tool_network(")
            .unwrap_or(approval_src.len());
        let fn_tail = approval_src.get(fn_start..).unwrap_or("");
        let fn_end = fn_tail.find("#[cfg(test)]").unwrap_or(fn_tail.len());
        let verify_net_body = fn_tail.get(..fn_end).unwrap_or("");
        assert!(
            !verify_net_body.contains("\"auto\"") && !verify_net_body.contains("\"duckduckgo\""),
            "verify_tool_network must not exempt auto or duckduckgo web_search backends"
        );
        Ok(())
    }
}
