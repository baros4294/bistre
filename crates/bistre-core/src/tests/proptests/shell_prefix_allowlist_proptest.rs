//! Deterministic fail-closed fuzz and property tests for `shell_prefix_allowlist`:
//! corrupt `kv_meta` JSON, control/oversized prefixes, workspace isolation, and approval gates.

use bistre_protocol::{ToolRiskTier, TrustPreset};
use bistre_storage::StorageHandle;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed, TestRunner};
use serde_json::json;
use tempfile::tempdir;

use super::{
    MAX_ALLOWLIST_WORKSPACES, MAX_PREFIX_CHARS, MAX_PREFIXES_PER_WORKSPACE,
    SHELL_PREFIX_ALLOWLIST_META_KEY, format_rejection_with_feedback, is_shell_prefix_allowlisted,
    load_shell_prefix_allowlist, normalize_workspace_key, resolve_shell_approval_context,
    save_shell_prefix_allowlist_entry,
};
use crate::ToolPermission;

fn allowlist_proptest_config() -> Config {
    Config {
        rng_seed: RngSeed::Fixed(0x5E11_A10E),
        failure_persistence: None,
        ..Config::default()
    }
}

#[test]
fn corrupt_or_arbitrary_kv_json_always_fails_closed_and_bounds_entries()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("allow.sqlite"))?;
    let ws = dir.path().join("unregistered_ws");
    let mut runner = TestRunner::new(allowlist_proptest_config());
    runner
        .run(&(".{0,256}", "[a-z0-9 _-]{1,24}"), |(raw_json, query)| {
            storage
                .set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), raw_json)
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            let loaded = load_shell_prefix_allowlist(&storage);
            prop_assert!(loaded.len() <= MAX_ALLOWLIST_WORKSPACES);
            for prefixes in loaded.values() {
                prop_assert!(prefixes.len() <= MAX_PREFIXES_PER_WORKSPACE);
                for p in prefixes {
                    prop_assert!(!p.is_empty());
                    prop_assert!(p.len() <= MAX_PREFIX_CHARS);
                    prop_assert!(!p.chars().any(char::is_control));
                }
            }
            prop_assert!(!is_shell_prefix_allowlisted(&storage, &ws, &query));
            Ok(())
        })
        .map_err(|e| format!("{e}"))?;
    Ok(())
}

#[test]
fn control_chars_empty_and_oversized_prefixes_are_rejected()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("allow2.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    let mut runner = TestRunner::new(allowlist_proptest_config());
    let strategy = (
        "[a-z0-9]{1,16}",
        prop_oneof![Just('\0'), Just('\n'), Just('\r'), Just('\x1b')],
        "[a-z0-9]{1,16}",
        1_usize..64,
    );
    runner
        .run(&strategy, |(head, ctrl, tail, extra_len)| {
            let saved_empty = save_shell_prefix_allowlist_entry(&storage, &ws, "   ")
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            prop_assert!(!saved_empty);

            let with_ctrl = format!("{head}{ctrl}{tail}");
            let saved_ctrl = save_shell_prefix_allowlist_entry(&storage, &ws, &with_ctrl)
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            prop_assert!(!saved_ctrl);
            prop_assert!(!is_shell_prefix_allowlisted(&storage, &ws, &with_ctrl));

            let too_long = "a".repeat(MAX_PREFIX_CHARS + extra_len);
            let saved_long = save_shell_prefix_allowlist_entry(&storage, &ws, &too_long)
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            prop_assert!(!saved_long);
            prop_assert!(!is_shell_prefix_allowlisted(&storage, &ws, &too_long));
            Ok(())
        })
        .map_err(|e| format!("{e}"))?;
    Ok(())
}

#[test]
fn workspace_isolation_and_strict_or_interpreter_commands_fail_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("allow3.sqlite"))?;
    let ws_a = dir.path().join("ws_a");
    let ws_b = dir.path().join("ws_b");
    std::fs::create_dir_all(&ws_a)?;
    std::fs::create_dir_all(&ws_b)?;
    let mut runner = TestRunner::new(allowlist_proptest_config());
    let strategy = (
        "[a-z]{2,8} [a-z]{2,8}",
        prop_oneof![Just("&& id"), Just("; id"), Just("| cat"), Just("$(id)")],
    );
    runner
        .run(&strategy, |(prefix, meta_op)| {
            storage
                .set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), "{}".to_owned())
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            let saved = save_shell_prefix_allowlist_entry(&storage, &ws_a, &prefix)
                .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
            prop_assert!(saved);
            prop_assert!(is_shell_prefix_allowlisted(&storage, &ws_a, &prefix));
            prop_assert!(!is_shell_prefix_allowlisted(&storage, &ws_b, &prefix));
            prop_assert_eq!(
                normalize_workspace_key(&ws_a),
                normalize_workspace_key(&ws_a.join("."))
            );

            let compound_args = json!({ "command": format!("{prefix} {meta_op}") }).to_string();
            let compound_ctx = resolve_shell_approval_context(
                &storage,
                "shell",
                ToolRiskTier::Tier2ExternalSideEffect,
                &compound_args,
                Some(&ws_a),
                TrustPreset::GuidedCraft,
                None,
                false,
                false,
            );
            prop_assert!(!compound_ctx.auto_approve);
            prop_assert!(compound_ctx.eligible_allowlist_prefix.is_none());

            let strict_args = json!({ "command": format!("{prefix} --help") }).to_string();
            let strict_ctx = resolve_shell_approval_context(
                &storage,
                "shell",
                ToolRiskTier::Tier2ExternalSideEffect,
                &strict_args,
                Some(&ws_a),
                TrustPreset::Strict,
                Some(ToolPermission::Allow),
                false,
                true,
            );
            prop_assert!(!strict_ctx.auto_approve);
            prop_assert!(strict_ctx.eligible_allowlist_prefix.is_none());
            Ok(())
        })
        .map_err(|e| format!("{e}"))?;
    Ok(())
}

proptest! {
    #![proptest_config(allowlist_proptest_config())]

    #[test]
    fn rejection_feedback_is_omitted_when_disallowed_and_bounded_when_allowed(
        base in "[a-zA-Z0-9 .]{1,32}",
        fb in "[a-zA-Z0-9 ]{0,2500}",
    ) {
        let hidden = format_rejection_with_feedback(&base, Some(&fb), false);
        prop_assert_eq!(&hidden, &base);
        let shown = format_rejection_with_feedback(&base, Some(&fb), true);
        prop_assert!(shown.starts_with(&base));
        prop_assert!(shown.chars().count() <= base.chars().count() + 16 + 2000);
    }
}

#[test]
fn load_allowlist_fails_closed_on_wrong_json_types_enforces_caps()
-> bistre_protocol::BistreResult<()> {
    let dir = tempdir().map_err(|e| {
        bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::StorageIoError,
            e.to_string(),
        )
    })?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("allow_types.sqlite"))?;

    for bad in [
        r#"["cargo test"]"#,
        "null",
        "123",
        r#"{"/ws":"cargo test"}"#,
        r#"{"/ws":{"cmd":"cargo test"}}"#,
        r#"{"/ws":["cargo test", 42]}"#,
        r#"{"/ws":["cargo test", null]}"#,
    ] {
        storage.set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), bad.to_owned())?;
        assert!(
            load_shell_prefix_allowlist(&storage).is_empty(),
            "expected fail-closed empty allowlist for payload: {bad}"
        );
    }

    let mut oversized = std::collections::BTreeMap::new();
    for ws_idx in 0..(MAX_ALLOWLIST_WORKSPACES + 5) {
        let prefixes: Vec<String> = (0..(MAX_PREFIXES_PER_WORKSPACE + 5))
            .map(|p_idx| format!("cmd_{p_idx:03}"))
            .collect();
        oversized.insert(format!("/ws/{ws_idx:03}"), prefixes);
    }
    let encoded = serde_json::to_string(&oversized).map_err(|e| {
        bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::InternalError,
            e.to_string(),
        )
    })?;
    storage.set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), encoded)?;
    let loaded = load_shell_prefix_allowlist(&storage);
    assert_eq!(loaded.len(), MAX_ALLOWLIST_WORKSPACES);
    assert!(
        loaded
            .values()
            .all(|prefixes| prefixes.len() == MAX_PREFIXES_PER_WORKSPACE)
    );
    Ok(())
}
