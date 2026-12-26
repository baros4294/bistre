use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use super::*;
use crate::{BistreError, DiagnosticKey, MoneyMicros, ToolRiskTier, TrustPreset};

fn sample_claims(now_ms: i64) -> CapabilityClaims {
    CapabilityClaims {
        turn_id: "turn-1".to_owned(),
        thread_id: "thread-1".to_owned(),
        run_id: "run-1".to_owned(),
        issued_at_ms: now_ms,
        expires_at_ms: now_ms + 60_000,
        policy_revision: 0,
        trust_preset: TrustPreset::GuidedCraft,
        read_only: false,
        max_risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        workspace_roots: vec![PathBuf::from("/workspace/project")],
        network_hosts: NetworkHostScope::allow_hosts(["docs.rs", "api.example.com"]),
        tool_scope: ToolScope::AllExceptDenied(BTreeSet::from(["computer_use".to_owned()])),
        spend_budget_micros: Some(MoneyMicros::from_micros(500_000)),
    }
}

#[test]
fn mint_verify_and_reject_forgery_tamper_expiry_and_revocation()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([7_u8; 32]);
    let other_authority = CapabilityAuthority::new([9_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let token = authority.mint(sample_claims(now_ms))?;

    let verified = authority.verify(&token, now_ms + 1_000)?;
    assert_eq!(verified.claims().turn_id, "turn-1");
    assert!(verified.check_scope("thread-1", "run-1").is_ok());
    assert!(matches!(
        verified.check_scope("thread-2", "run-1"),
        Err(CapabilityError::ScopeMismatch { .. })
    ));

    // Different authority key rejects forged token.
    assert_eq!(
        other_authority.verify(&token, now_ms).err(),
        Some(CapabilityError::InvalidSignature)
    );

    // Tampering with serialized claims invalidates the MAC.
    let mut raw: serde_json::Value = serde_json::to_value(&token)?;
    if let Some(claims_obj) = raw
        .get_mut("claims")
        .and_then(serde_json::Value::as_object_mut)
    {
        claims_obj.insert("read_only".to_owned(), serde_json::json!(true));
    }
    let tampered: CapabilityToken = serde_json::from_value(raw)?;
    assert_eq!(
        authority.verify(&tampered, now_ms).err(),
        Some(CapabilityError::InvalidSignature)
    );

    // Expiry fails closed after expires_at_ms.
    assert!(matches!(
        authority.verify(&token, now_ms + 60_001),
        Err(CapabilityError::Expired { .. })
    ));

    // Policy revision invalidation revokes outstanding tokens immediately.
    authority.invalidate();
    assert!(matches!(
        authority.verify(&token, now_ms + 1_000),
        Err(CapabilityError::Revoked { .. })
    ));
    Ok(())
}

#[test]
fn narrow_accepts_strict_subsets_across_all_dimensions() -> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([3_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let parent = authority.mint(sample_claims(now_ms))?;

    let child = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            turn_id: Some("turn-1:sub:1".to_owned()),
            expires_at_ms: Some(now_ms + 30_000),
            read_only: Some(true),
            max_risk_tier: Some(ToolRiskTier::Tier0ReadOnly),
            workspace_roots: Some(vec![PathBuf::from("/workspace/project/crates")]),
            network_hosts: Some(NetworkHostScope::allow_hosts(["docs.rs"])),
            tool_scope: Some(ToolScope::AllowList(BTreeSet::from([
                "read".to_owned(),
                "grep".to_owned(),
            ]))),
            spend_budget: SpendBudgetNarrow::Cap(MoneyMicros::from_micros(100_000)),
        },
        now_ms + 1_000,
    )?;

    let verified = authority.verify(&child, now_ms + 2_000)?;
    assert_eq!(verified.claims().turn_id, "turn-1:sub:1");
    assert!(verified.claims().read_only);
    assert_eq!(verified.claims().max_risk_tier, ToolRiskTier::Tier0ReadOnly);
    assert_eq!(
        verified.claims().spend_budget_micros,
        Some(MoneyMicros::from_micros(100_000))
    );
    assert!(
        verified
            .check_tool("read", "read", ToolRiskTier::Tier0ReadOnly)
            .is_ok()
    );
    assert!(matches!(
        verified.check_tool("edit", "edit", ToolRiskTier::Tier1ReversibleEdit),
        Err(CapabilityError::ToolDenied { .. })
    ));
    assert!(
        verified
            .check_workspace_path(Path::new("/workspace/project/crates"), "src/lib.rs")
            .is_ok()
    );
    assert!(matches!(
        verified.check_workspace_path(Path::new("/workspace/project"), "src/lib.rs"),
        Err(CapabilityError::PathDenied { .. })
    ));
    assert!(verified.check_network_host("docs.rs").is_ok());
    assert!(matches!(
        verified.check_network_host("api.example.com"),
        Err(CapabilityError::HostDenied { .. })
    ));
    Ok(())
}

#[test]
fn narrow_rejects_every_widening_attempt() -> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([5_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let mut base = sample_claims(now_ms);
    base.read_only = true;
    base.max_risk_tier = ToolRiskTier::Tier0ReadOnly;
    let parent = authority.mint(base)?;

    let cases: [(&str, CapabilityNarrowRequest); 7] = [
        (
            "expires_at_ms",
            CapabilityNarrowRequest {
                expires_at_ms: Some(now_ms + 120_000),
                ..Default::default()
            },
        ),
        (
            "read_only",
            CapabilityNarrowRequest {
                read_only: Some(false),
                ..Default::default()
            },
        ),
        (
            "max_risk_tier",
            CapabilityNarrowRequest {
                max_risk_tier: Some(ToolRiskTier::Tier1ReversibleEdit),
                ..Default::default()
            },
        ),
        (
            "workspace_roots",
            CapabilityNarrowRequest {
                workspace_roots: Some(vec![PathBuf::from("/workspace/other")]),
                ..Default::default()
            },
        ),
        (
            "network_hosts",
            CapabilityNarrowRequest {
                network_hosts: Some(NetworkHostScope::AnyPublic),
                ..Default::default()
            },
        ),
        (
            "tool_scope",
            CapabilityNarrowRequest {
                tool_scope: Some(ToolScope::AllowList(BTreeSet::from([
                    "computer_use".to_owned()
                ]))),
                ..Default::default()
            },
        ),
        (
            "spend_budget_micros",
            CapabilityNarrowRequest {
                spend_budget: SpendBudgetNarrow::Cap(MoneyMicros::from_micros(900_000)),
                ..Default::default()
            },
        ),
    ];

    for (expected_field, req) in cases {
        assert_eq!(
            authority.narrow(&parent, &req, now_ms + 500).err(),
            Some(CapabilityError::WideningAttempt {
                field: expected_field
            })
        );
    }

    // Removing a spend cap (Some -> Uncapped) is also a widening attempt.
    assert_eq!(
        authority
            .narrow(
                &parent,
                &CapabilityNarrowRequest {
                    spend_budget: SpendBudgetNarrow::Uncapped,
                    ..Default::default()
                },
                now_ms + 500,
            )
            .err(),
        Some(CapabilityError::WideningAttempt {
            field: "spend_budget_micros"
        })
    );
    Ok(())
}

#[test]
fn path_host_budget_and_diagnostic_mapping_enforce_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([11_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let token = authority.mint(sample_claims(now_ms))?;
    let verified = authority.verify(&token, now_ms)?;

    assert!(
        verified
            .check_workspace_path(Path::new("/workspace/project"), "src/main.rs")
            .is_ok()
    );
    assert!(matches!(
        verified.check_workspace_path(Path::new("/workspace/project"), "../secret.txt"),
        Err(CapabilityError::PathDenied { .. })
    ));
    assert!(matches!(
        verified.check_workspace_path(Path::new("/etc"), "passwd"),
        Err(CapabilityError::PathDenied { .. })
    ));

    assert!(
        verified
            .check_network_url("https://DOCS.RS/blake3/latest")
            .is_ok()
    );
    assert!(matches!(
        verified.check_network_url("https://evil.example.net/x"),
        Err(CapabilityError::HostDenied { .. })
    ));

    assert!(
        verified
            .check_spend_budget(MoneyMicros::from_micros(500_000))
            .is_ok()
    );
    let over = verified
        .check_spend_budget(MoneyMicros::from_micros(500_001))
        .err()
        .ok_or("expected budget error")?;
    assert_eq!(
        BistreError::from(over).key,
        DiagnosticKey::WalletCeilingExceeded
    );
    assert_eq!(
        BistreError::from(CapabilityError::InvalidSignature).key,
        DiagnosticKey::CryptoSignatureInvalid
    );
    assert_eq!(
        BistreError::from(CapabilityError::PathDenied {
            path: "x".to_owned()
        })
        .key,
        DiagnosticKey::ToolPathDenied
    );
    assert_eq!(
        BistreError::from(CapabilityError::HostDenied {
            host: "x".to_owned()
        })
        .key,
        DiagnosticKey::NetworkDestinationBlocked
    );
    Ok(())
}

#[test]
fn reissue_monotonic_intersects_claims_at_new_revision_and_fails_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([13_u8; 32]);
    let other_authority = CapabilityAuthority::new([14_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let parent = authority.mint(sample_claims(now_ms))?;
    let child = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            turn_id: Some("turn-1:sub:1".to_owned()),
            expires_at_ms: Some(now_ms + 30_000),
            read_only: Some(false),
            max_risk_tier: Some(ToolRiskTier::Tier2ExternalSideEffect),
            workspace_roots: Some(vec![PathBuf::from("/workspace/project/crates")]),
            network_hosts: Some(NetworkHostScope::DenyAll),
            tool_scope: Some(ToolScope::AllowList(BTreeSet::from([
                "read".to_owned(),
                "write".to_owned(),
            ]))),
            spend_budget: SpendBudgetNarrow::Cap(MoneyMicros::from_micros(50_000)),
        },
        now_ms + 1_000,
    )?;

    authority.invalidate();
    let mut fresh_parent = sample_claims(now_ms + 2_000);
    fresh_parent.turn_id = "turn-1:approved:c1".to_owned();
    fresh_parent.expires_at_ms = now_ms + 900_000;
    fresh_parent.network_hosts = NetworkHostScope::AnyPublic;
    fresh_parent.tool_scope = ToolScope::AllExceptDenied(BTreeSet::from(["write".to_owned()]));
    fresh_parent.spend_budget_micros = Some(MoneyMicros::from_micros(900_000));

    let reissued = authority.reissue_monotonic(&child, fresh_parent.clone(), now_ms + 2_000)?;
    let verified = authority.verify(&reissued, now_ms + 2_000)?;
    assert_eq!(
        verified.claims().policy_revision,
        authority.current_revision()
    );
    assert_eq!(verified.claims().expires_at_ms, now_ms + 30_000);
    assert_eq!(verified.claims().network_hosts, NetworkHostScope::DenyAll);
    assert_eq!(
        verified.claims().tool_scope,
        ToolScope::AllowList(BTreeSet::from(["read".to_owned()]))
    );
    assert_eq!(
        verified.claims().workspace_roots,
        vec![PathBuf::from("/workspace/project/crates")]
    );
    assert_eq!(
        verified.claims().spend_budget_micros,
        Some(MoneyMicros::from_micros(50_000))
    );

    assert_eq!(
        other_authority
            .reissue_monotonic(&child, fresh_parent.clone(), now_ms + 2_000)
            .err(),
        Some(CapabilityError::InvalidSignature)
    );
    assert!(matches!(
        authority.reissue_monotonic(&child, fresh_parent, now_ms + 31_000),
        Err(CapabilityError::Expired { .. })
    ));
    Ok(())
}

#[test]
fn narrow_roots_rejects_workspace_symlink_pointing_outside_parent()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([17_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let ws_dir = tempfile::tempdir()?;
    let outside_dir = tempfile::tempdir()?;
    let real_sub = ws_dir.path().join("real_sub");
    std::fs::create_dir_all(&real_sub)?;
    let escape_link = ws_dir.path().join("escape_link");

    #[cfg(unix)]
    std::os::unix::fs::symlink(outside_dir.path(), &escape_link)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(outside_dir.path(), &escape_link) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let mut claims = sample_claims(now_ms);
    claims.workspace_roots = vec![ws_dir.path().to_path_buf()];
    let parent = authority.mint(claims)?;

    let ok_child = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![real_sub.clone()]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    assert_eq!(
        ok_child.claims().workspace_roots,
        vec![normalize_root(&std::fs::canonicalize(&real_sub)?)]
    );

    let err = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![escape_link]),
            ..Default::default()
        },
        now_ms + 100,
    );
    assert_eq!(
        err.err(),
        Some(CapabilityError::WideningAttempt {
            field: "workspace_roots"
        })
    );
    Ok(())
}
