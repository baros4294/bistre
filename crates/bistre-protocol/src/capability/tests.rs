use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use super::path_confinement::{normalize_root, normalize_root_lexical, strip_windows_path_prefix};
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

#[test]
fn windows_path_prefix_handles_case_verbatim_unc_mixed_slashes_and_rejects_escapes() {
    assert_eq!(
        strip_windows_path_prefix(r"c:\workspace\project\crates\sub", r"C:\Workspace\Project"),
        Some(PathBuf::from("crates").join("sub"))
    );
    assert_eq!(
        strip_windows_path_prefix(
            r"\\?\C:\Users\runneradmin\ws\pkg",
            r"C:\Users\runneradmin\ws"
        ),
        Some(PathBuf::from("pkg"))
    );
    assert_eq!(
        strip_windows_path_prefix(
            r"C:\Users\runneradmin\ws\pkg",
            r"\\?\C:\Users\runneradmin\ws"
        ),
        Some(PathBuf::from("pkg"))
    );
    assert_eq!(
        strip_windows_path_prefix(r"\\?\UNC\Server\Share\Repo\crates", r"\\server\share\repo"),
        Some(PathBuf::from("crates"))
    );
    assert_eq!(
        strip_windows_path_prefix(r"\\?\unc\server\share\repo", r"\\SERVER\SHARE\REPO"),
        Some(PathBuf::new())
    );
    assert_eq!(
        strip_windows_path_prefix(
            r"C:/Workspace/./Project/crates/sub",
            r"C:\Workspace\Project"
        ),
        Some(PathBuf::from("crates").join("sub"))
    );
    assert_eq!(
        strip_windows_path_prefix(r"C:\Workspace\Project2", r"C:\Workspace\Project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix(r"D:\Workspace\Project\sub", r"C:\Workspace\Project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix(r"C:\Workspace\Project\..\other", r"C:\Workspace\Project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix(r"\\server\share\Project", r"C:\Project"),
        None
    );
}

#[test]
fn narrow_roots_resolves_canonical_parent_alias_and_rejects_internal_or_loop_symlinks()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([19_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let tmp = tempfile::tempdir()?;
    let real_parent = tmp.path().join("real_parent");
    let real_ws = real_parent.join("workspace");
    let real_sub = real_ws.join("sub");
    std::fs::create_dir_all(&real_sub)?;

    let alias_parent = tmp.path().join("alias_parent");
    #[cfg(unix)]
    std::os::unix::fs::symlink(&real_parent, &alias_parent)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(&real_parent, &alias_parent) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }
    let alias_ws = alias_parent.join("workspace");
    let alias_sub = alias_ws.join("sub");
    let canon_sub = normalize_root_lexical(&std::fs::canonicalize(&real_sub)?);

    let mut claims = sample_claims(now_ms);
    claims.workspace_roots = vec![alias_ws.clone()];
    let parent = authority.mint(claims.clone())?;

    // Narrowing with canonicalized child path (e.g. from resolve_confined_dir) succeeds.
    let child_from_canon = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![canon_sub.clone()]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    assert_eq!(
        child_from_canon.claims().workspace_roots,
        vec![canon_sub.clone()]
    );

    // Narrowing with uncanonicalized alias child path and checking alias path both succeed.
    let child_from_alias = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![alias_sub.clone()]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    assert_eq!(
        child_from_alias.claims().workspace_roots,
        vec![canon_sub.clone()]
    );
    let verified = authority.verify(&child_from_alias, now_ms + 100)?;
    assert!(verified.check_workspace_path(&alias_sub, "a.txt").is_ok());

    // Non-existent nested child root preserves all trailing segments under canonical root.
    let future_child = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![alias_ws.join("future").join("nested")]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    assert_eq!(
        future_child.claims().workspace_roots,
        vec![
            normalize_root_lexical(&std::fs::canonicalize(&real_ws)?)
                .join("future")
                .join("nested")
        ]
    );

    // Reissue against uncanonicalized fresh parent preserves narrowed child root.
    authority.invalidate();
    let reissued = authority.reissue_monotonic(&child_from_canon, claims, now_ms + 200)?;
    assert_eq!(reissued.claims().workspace_roots, vec![canon_sub]);

    // Internal and loop symlinks inside workspace remain rejected.
    let internal_link = real_ws.join("internal_link");
    let loop_link = real_ws.join("loop_link");
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&real_sub, &internal_link)?;
        std::os::unix::fs::symlink(&real_ws, &loop_link)?;
    }
    #[cfg(windows)]
    {
        std::os::windows::fs::symlink_dir(&real_sub, &internal_link)?;
        std::os::windows::fs::symlink_dir(&real_ws, &loop_link)?;
    }
    let fresh_parent = authority.mint(CapabilityClaims {
        workspace_roots: vec![alias_ws.clone()],
        ..sample_claims(now_ms + 200)
    })?;
    for link in [alias_ws.join("internal_link"), alias_ws.join("loop_link")] {
        assert_eq!(
            authority
                .narrow(
                    &fresh_parent,
                    &CapabilityNarrowRequest {
                        workspace_roots: Some(vec![link]),
                        ..Default::default()
                    },
                    now_ms + 300,
                )
                .err(),
            Some(CapabilityError::WideningAttempt {
                field: "workspace_roots"
            })
        );
    }
    Ok(())
}

#[test]
fn windows_path_prefix_handles_root_only_and_rejects_kind_mismatches() {
    assert_eq!(
        strip_windows_path_prefix("/workspace/project/crates", "/workspace/project"),
        Some(PathBuf::from("crates"))
    );
    assert_eq!(
        strip_windows_path_prefix(r"\Workspace\Project\Crates\Sub", "/workspace/project"),
        Some(PathBuf::from("Crates").join("Sub"))
    );
    assert_eq!(
        strip_windows_path_prefix("/workspace/project/crates", r"D:\workspace\project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix(r"D:\workspace\project\crates", "/workspace/project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix("crates", "/workspace/project"),
        None
    );
    assert_eq!(
        strip_windows_path_prefix(r"C:workspace\project", r"C:\workspace"),
        None
    );
}

#[test]
fn narrow_and_reissue_preserve_nonexistent_root_under_canonical_ancestor_and_reject_relative()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([23_u8; 32]);
    let now_ms = 1_700_000_000_000;
    let tmp = tempfile::tempdir()?;
    let real_parent = tmp.path().join("real_parent");
    std::fs::create_dir_all(&real_parent)?;

    let alias_parent = tmp.path().join("alias_parent");
    #[cfg(unix)]
    std::os::unix::fs::symlink(&real_parent, &alias_parent)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(&real_parent, &alias_parent) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let alias_future_ws = alias_parent.join("future_project");
    let alias_future_crates = alias_future_ws.join("crates");
    let expected_crates = normalize_root_lexical(&std::fs::canonicalize(&real_parent)?)
        .join("future_project")
        .join("crates");

    let mut claims = sample_claims(now_ms);
    claims.workspace_roots = vec![alias_future_ws.clone()];
    let parent = authority.mint(claims.clone())?;

    let child = authority.narrow(
        &parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![alias_future_crates.clone()]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    assert_eq!(
        child.claims().workspace_roots,
        vec![expected_crates.clone()]
    );

    let verified = authority.verify(&child, now_ms + 100)?;
    assert!(
        verified
            .check_workspace_path(&alias_future_crates, "src/lib.rs")
            .is_ok()
    );
    assert!(matches!(
        verified.check_workspace_path(&alias_future_ws, "src/lib.rs"),
        Err(CapabilityError::PathDenied { .. })
    ));

    for bad in [PathBuf::from("crates"), alias_parent.join("other_project")] {
        assert_eq!(
            authority
                .narrow(
                    &parent,
                    &CapabilityNarrowRequest {
                        workspace_roots: Some(vec![bad]),
                        ..Default::default()
                    },
                    now_ms + 100,
                )
                .err(),
            Some(CapabilityError::WideningAttempt {
                field: "workspace_roots"
            })
        );
    }

    authority.invalidate();
    let reissued = authority.reissue_monotonic(&child, claims, now_ms + 200)?;
    assert_eq!(reissued.claims().workspace_roots, vec![expected_crates]);
    Ok(())
}

#[cfg(windows)]
#[test]
fn windows_roots_handle_driveless_drive_and_verbatim_consistently()
-> Result<(), Box<dyn std::error::Error>> {
    let authority = CapabilityAuthority::new([29_u8; 32]);
    let now_ms = 1_700_000_000_000;

    // Drive-qualified + mixed case + verbatim prefix on non-existent roots.
    let mut drive_claims = sample_claims(now_ms);
    drive_claims.workspace_roots = vec![PathBuf::from(r"\\?\C:\BistreMissingWs\Project")];
    let drive_parent = authority.mint(drive_claims)?;
    let drive_child = authority.narrow(
        &drive_parent,
        &CapabilityNarrowRequest {
            workspace_roots: Some(vec![PathBuf::from(r"c:/bistremissingws/project/crates")]),
            ..Default::default()
        },
        now_ms + 100,
    )?;
    let drive_verified = authority.verify(&drive_child, now_ms + 100)?;
    assert!(
        drive_verified
            .check_workspace_path(Path::new(r"\\?\C:\BistreMissingWs\Project\crates"), "a.rs")
            .is_ok()
    );
    assert!(matches!(
        drive_verified
            .check_workspace_path(Path::new(r"D:\BistreMissingWs\Project\crates"), "a.rs"),
        Err(CapabilityError::PathDenied { .. })
    ));

    // Existing directory referenced via drive-less rooted path on the current drive.
    let tmp = tempfile::tempdir()?;
    let real_sub = tmp.path().join("crates");
    std::fs::create_dir_all(&real_sub)?;
    let canon_tmp = normalize_root_lexical(&std::fs::canonicalize(tmp.path())?);
    let cwd = std::env::current_dir()?;
    let tmp_str = canon_tmp.to_string_lossy();
    let cwd_str = cwd.to_string_lossy();
    if let (Some(tmp_drive), Some(cwd_drive), Some(rooted_rest)) = (
        tmp_str.as_bytes().first(),
        cwd_str.as_bytes().first(),
        tmp_str.get(2..),
    ) && tmp_drive.eq_ignore_ascii_case(cwd_drive)
        && rooted_rest.starts_with('\\')
    {
        let rooted_ws = PathBuf::from(rooted_rest);
        let rooted_crates = rooted_ws.join("crates");
        let mut rooted_claims = sample_claims(now_ms);
        rooted_claims.workspace_roots = vec![rooted_ws];
        let rooted_parent = authority.mint(rooted_claims.clone())?;
        let rooted_child = authority.narrow(
            &rooted_parent,
            &CapabilityNarrowRequest {
                workspace_roots: Some(vec![rooted_crates.clone()]),
                ..Default::default()
            },
            now_ms + 100,
        )?;
        let rooted_verified = authority.verify(&rooted_child, now_ms + 100)?;
        assert!(
            rooted_verified
                .check_workspace_path(&rooted_crates, "lib.rs")
                .is_ok()
        );
        authority.invalidate();
        let reissued = authority.reissue_monotonic(&rooted_child, rooted_claims, now_ms + 200)?;
        assert_eq!(
            reissued.claims().workspace_roots,
            vec![normalize_root_lexical(&std::fs::canonicalize(&real_sub)?)]
        );
    }
    Ok(())
}

fn count_prod_sloc(source: &str) -> usize {
    let mut sloc = 0usize;
    let mut in_block_comment = false;
    for raw_line in source.lines() {
        let mut line = raw_line.trim();
        let mut has_code = false;
        while !line.is_empty() {
            if in_block_comment {
                if let Some((_, rest)) = line.split_once("*/") {
                    in_block_comment = false;
                    line = rest.trim();
                } else {
                    line = "";
                }
                continue;
            }
            if line.starts_with("//") {
                break;
            }
            if let Some((before, after)) = line.split_once("/*") {
                if !before.trim().is_empty() {
                    has_code = true;
                }
                in_block_comment = true;
                line = after.trim();
            } else {
                has_code = true;
                break;
            }
        }
        if has_code {
            sloc += 1;
        }
    }
    sloc
}

#[test]
fn capability_production_submodules_stay_within_sloc_budget()
-> Result<(), Box<dyn std::error::Error>> {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let cap_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src")
        .join("capability");
    let mut checked = 0usize;
    let mut violations = Vec::new();
    for entry in std::fs::read_dir(&cap_dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let is_rs = Path::new(name_str)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"));
        if !is_rs || name_str == "tests.rs" || name_str.ends_with("_tests.rs") {
            continue;
        }
        let source = std::fs::read_to_string(entry.path())?;
        let sloc = count_prod_sloc(&source);
        checked += 1;
        if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
            violations.push(format!(
                "{name_str}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
            ));
        }
    }
    assert!(
        checked > 0,
        "expected production files under {}",
        cap_dir.display()
    );
    assert!(
        violations.is_empty(),
        "capability submodule SLOC budget violations: {}",
        violations.join("; ")
    );
    Ok(())
}

#[test]
fn network_host_scope_supports_canonical_ipv6_whatwg_ipv4_and_rejects_invalid_hosts() {
    assert_eq!(
        NetworkHostScope::extract_url_host("http://[::1]:8080/mcp").as_deref(),
        Some("[::1]")
    );
    assert_eq!(
        NetworkHostScope::extract_url_host("https://[0:0:0:0:0:0:0:1]/search").as_deref(),
        Some("[::1]")
    );
    assert_eq!(
        NetworkHostScope::extract_url_host("https://[2001:DB8::1]/search").as_deref(),
        Some("[2001:db8::1]")
    );
    assert_eq!(
        NetworkHostScope::extract_url_host("http://0x7f000001/mcp").as_deref(),
        Some("127.0.0.1")
    );
    assert_eq!(
        NetworkHostScope::normalize_host("0:0:0:0:0:0:0:1").as_deref(),
        Some("[::1]")
    );
    assert_eq!(
        NetworkHostScope::normalize_host("127.1").as_deref(),
        Some("127.0.0.1")
    );
    for invalid in [
        "[::1",
        "::1]",
        "[[::1]]",
        "[fe80::1%25eth0]",
        "[fe80::1%eth0]",
        "example.com:8080",
        "user@example.com",
        "example.com/path",
        "example.com\n",
    ] {
        assert_eq!(
            NetworkHostScope::normalize_host(invalid),
            None,
            "invalid host must be rejected: {invalid:?}"
        );
    }
    let scope = NetworkHostScope::allow_hosts(["[0:0:0:0:0:0:0:1]", "2001:DB8::1", "0x7f000001"]);
    assert!(scope.allows_host("[::1]"));
    assert!(scope.allows_host("::1"));
    assert!(scope.allows_host("[2001:db8::1]"));
    assert!(scope.allows_host("127.0.0.1"));
    assert!(!scope.allows_host("[2001:db8::2]"));
}

#[test]
fn network_host_scope_subset_and_intersect_canonicalize_ipv6_and_ipv4() {
    let parent = NetworkHostScope::AllowList(BTreeSet::from([
        "[0:0:0:0:0:0:0:1]".to_owned(),
        "[2001:DB8::1]".to_owned(),
        "0x7f000001".to_owned(),
    ]));
    let child = NetworkHostScope::allow_hosts(["::1", "127.1"]);
    assert!(child.is_subset_of(&parent));
    assert!(!parent.is_subset_of(&child));

    let other = NetworkHostScope::allow_hosts(["[0:0:0:0:0:0:0:1]", "[2001:db8::2]"]);
    let inter = parent.intersect(&other);
    assert_eq!(inter, NetworkHostScope::allow_hosts(["[::1]"]));
    assert!(inter.allows_host("[::1]"));
    assert!(!inter.allows_host("[2001:db8::1]"));
    assert!(!inter.allows_host("[2001:db8::2]"));
}
