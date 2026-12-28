use super::*;
use bistre_protocol::{NetworkHostScope, TrustPreset};
use serde_json::json;

#[test]
fn args_digest_streaming_matches_canonical_json_hash() {
    let cases = [
        json!(null),
        json!(true),
        json!(42),
        json!(-3.5),
        json!("hello\n\"world\" \u{2603}"),
        json!([]),
        json!([1, "two", {"b": 2, "a": 1}]),
        json!({}),
        json!({
            "z": 1,
            "a": {
                "y": true,
                "b": [1, "hi\n\"esc\"", null, -0.5]
            },
            "m": "value"
        }),
    ];
    for value in &cases {
        let expected = blake3::hash(value.to_string().as_bytes());
        let actual = args_digest(value);
        assert_eq!(actual, expected);
        assert_eq!(actual.to_hex().as_str(), expected.to_hex().as_str());
    }
}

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
        canonical_schemas: vec![crate::WireFunctionDef::new(
            "read",
            "",
            crate::WireSchema::default_object(),
        )],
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
        canonical_schemas: vec![
            crate::WireFunctionDef::new("read", "", crate::WireSchema::default_object()),
            crate::WireFunctionDef::new(
                "speculative_edit",
                "",
                crate::WireSchema::default_object(),
            ),
        ],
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
            canonical_schemas: vec![crate::WireFunctionDef::new(
                "web_search",
                "",
                crate::WireSchema::default_object(),
            )],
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
            assert_eq!(err.key, DiagnosticKey::NetworkDestinationBlocked);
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
fn structural_capability_and_sandbox_invariants_hold() -> Result<(), Box<dyn std::error::Error>> {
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
    let claims_src = include_str!("approval_claims.rs");
    let fn_start = claims_src
        .find("fn verify_tool_network(")
        .ok_or("verify_tool_network must exist in approval_claims.rs")?;
    let verify_net_body = claims_src.get(fn_start..).unwrap_or("");
    assert!(
        !verify_net_body.contains("\"auto\"") && !verify_net_body.contains("\"duckduckgo\""),
        "verify_tool_network must not exempt auto or duckduckgo web_search backends"
    );
    Ok(())
}

#[test]
fn build_network_hosts_gates_search_and_reserves_any_public_for_web_fetch()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("hosts.sqlite"))?;
    let broker = ToolApprovalBroker::try_new()?;
    let now_ms = 1_700_000_000_000;

    let mint_scope = |perms: HashMap<String, ToolPermission>, ep: Option<&str>| {
        let catalog = ActiveToolCatalog {
            trust_preset: TrustPreset::GuidedCraft,
            permissions: perms,
            web_search_endpoint: ep.map(str::to_owned),
            ..ActiveToolCatalog::default()
        };
        broker
            .mint_turn_capability(&storage, &catalog, "t1", "r1", "turn:1".to_owned(), now_ms)
            .map(|tok| tok.claims().network_hosts.clone())
    };

    // Both web_fetch and web_search Off -> DenyAll even with stale "auto" endpoint.
    let both_off = HashMap::from([
        ("web_fetch".to_owned(), ToolPermission::Off),
        ("web_search".to_owned(), ToolPermission::Off),
    ]);
    assert_eq!(
        mint_scope(both_off, Some("auto"))?,
        NetworkHostScope::DenyAll
    );

    // web_fetch enabled -> AnyPublic regardless of search endpoint.
    let fetch_on = HashMap::from([("web_search".to_owned(), ToolPermission::Off)]);
    assert_eq!(mint_scope(fetch_on, None)?, NetworkHostScope::AnyPublic);

    // web_fetch Off + web_search enabled -> exact resolved host, never AnyPublic.
    let search_only = HashMap::from([
        ("web_fetch".to_owned(), ToolPermission::Off),
        ("web_search".to_owned(), ToolPermission::Allow),
    ]);
    for (ep, expected) in [
        ("", "html.duckduckgo.com"),
        ("AUTO", "html.duckduckgo.com"),
        ("DuckDuckGo", "html.duckduckgo.com"),
        (
            "SEARXNG:https://search.example.com/api",
            "search.example.com",
        ),
        ("searxng:https://[2001:DB8::1]/search", "[2001:db8::1]"),
    ] {
        let scope = mint_scope(search_only.clone(), Some(ep))?;
        assert_ne!(scope, NetworkHostScope::AnyPublic, "endpoint={ep}");
        assert_eq!(
            scope,
            NetworkHostScope::allow_hosts([expected]),
            "endpoint={ep}"
        );
    }
    Ok(())
}
