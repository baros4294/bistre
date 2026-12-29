use super::approval_gate::speculative_verify_needs_interpreter;
use super::*;
use crate::ToolPermission;
use crate::agent::shell_launch::should_auto_approve_tool;
use bistre_protocol::{ToolRiskTier, TrustPreset};

#[test]
fn allowlist_persists_per_workspace_and_fails_closed_on_corrupt_json() -> BistreResult<()> {
    let io =
        |e: std::io::Error| BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string());
    let dir = tempfile::tempdir().map_err(io)?;
    let storage = StorageHandle::open(dir.path().join("db.sqlite"))?;
    let (ws_a, ws_b) = (dir.path().join("ws_a"), dir.path().join("ws_b"));
    std::fs::create_dir_all(&ws_a).map_err(io)?;
    std::fs::create_dir_all(&ws_b).map_err(io)?;
    assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
    assert!(save_shell_prefix_allowlist_entry(
        &storage,
        &ws_a,
        "cargo test"
    )?);
    assert!(is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
    assert!(!is_shell_prefix_allowlisted(&storage, &ws_b, "cargo test"));
    assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo build"));
    storage.set_kv_meta(
        SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(),
        "{bad".to_owned(),
    )?;
    assert!(!is_shell_prefix_allowlisted(&storage, &ws_a, "cargo test"));
    let t2 = ToolRiskTier::Tier2ExternalSideEffect;
    let p = Some("cargo test");
    assert!(should_auto_approve_tool(
        "shell",
        t2,
        TrustPreset::GuidedCraft,
        None,
        false,
        false,
        false,
        p
    ));
    assert!(!should_auto_approve_tool(
        "shell",
        t2,
        TrustPreset::Strict,
        Some(ToolPermission::Allow),
        false,
        true,
        false,
        p
    ));
    assert!(!should_auto_approve_tool(
        "shell",
        t2,
        TrustPreset::GuidedCraft,
        Some(ToolPermission::Off),
        false,
        false,
        false,
        p
    ));
    assert!(!should_auto_approve_tool(
        "shell",
        t2,
        TrustPreset::GuidedCraft,
        Some(ToolPermission::Allow),
        false,
        false,
        true,
        p
    ));
    assert!(!should_auto_approve_tool(
        "computer_use",
        t2,
        TrustPreset::UnchainedSandbox,
        Some(ToolPermission::Allow),
        false,
        true,
        false,
        p
    ));
    Ok(())
}

#[test]
fn async_allowlist_resolve_and_record_run_off_tokio_worker() -> BistreResult<()> {
    use crate::off_worker::test_util::assert_runs_on_blocking_pool;
    let io =
        |e: std::io::Error| BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string());
    let dir = tempfile::tempdir().map_err(io)?;
    let storage = StorageHandle::open(dir.path().join("off_worker.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws).map_err(io)?;
    let args_json = r#"{"command":"cargo test"}"#;
    assert_runs_on_blocking_pool(|| {
        save_shell_prefix_allowlist_off_worker(&storage, Some(&ws), Some("cargo test"))
    })
    .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))?;
    assert!(is_shell_prefix_allowlisted(&storage, &ws, "cargo test"));

    let ctx = assert_runs_on_blocking_pool(|| {
        resolve_shell_approval_context_off_worker(
            &storage,
            "shell",
            ToolRiskTier::Tier2ExternalSideEffect,
            args_json,
            Some(&ws),
            TrustPreset::GuidedCraft,
            None,
            false,
            false,
        )
    })
    .map_err(|e| BistreError::with_detail(DiagnosticKey::InternalError, e.to_string()))?;
    assert!(ctx.auto_approve);
    assert_eq!(ctx.eligible_allowlist_prefix.as_deref(), Some("cargo test"));
    Ok(())
}

#[test]
fn shell_and_speculative_verify_typed_args_fail_closed_on_malformed_inputs() -> BistreResult<()> {
    use crate::agent::shell_launch::ShellToolArgs;
    let io =
        |e: std::io::Error| BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string());
    let dir = tempfile::tempdir().map_err(io)?;
    let storage = StorageHandle::open(dir.path().join("malformed_args.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws).map_err(io)?;

    for bad in [
        "{}",
        r#"{"command":null}"#,
        r#"{"command":123}"#,
        r#"{"command":"echo hi","timeout_secs":"60"}"#,
        r#"{"command":"echo hi","background":"yes"}"#,
        r#"{"command":"echo hi","is_daemon":1}"#,
        r#"{"command":"echo hi","wait_ms":-1}"#,
        r#"{"command":"echo hi","label":42}"#,
    ] {
        assert!(
            ShellToolArgs::parse_json(bad).is_err(),
            "expected InvalidInput for malformed shell args: {bad}"
        );
        let ctx = resolve_shell_approval_context(
            &storage,
            "shell",
            ToolRiskTier::Tier2ExternalSideEffect,
            bad,
            Some(&ws),
            TrustPreset::GuidedCraft,
            Some(ToolPermission::Allow),
            false,
            false,
        );
        assert!(!ctx.auto_approve);
        assert!(ctx.eligible_allowlist_prefix.is_none());
    }

    for bad_verify in [
        "{}",
        r#"{"verify":[]}"#,
        r#"{"verify":[{}]}"#,
        r#"{"verify":[{"command":123}]}"#,
        r#"{"verify":[{"command":"   "}]}"#,
    ] {
        assert!(
            speculative_verify_needs_interpreter(bad_verify, Some(&ws)),
            "expected speculative_verify_needs_interpreter fail-closed for: {bad_verify}"
        );
    }
    Ok(())
}

#[test]
fn allowlist_rejects_control_chars_oversized_prefixes_and_flag_injection() -> BistreResult<()> {
    let io =
        |e: std::io::Error| BistreError::with_detail(DiagnosticKey::StorageIoError, e.to_string());
    let dir = tempfile::tempdir().map_err(io)?;
    let storage = StorageHandle::open(dir.path().join("sanitize.sqlite"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws).map_err(io)?;

    assert!(!save_shell_prefix_allowlist_entry(
        &storage,
        &ws,
        "cargo test\nrm -rf /"
    )?);
    let huge = "a".repeat(MAX_PREFIX_CHARS + 1);
    assert!(!save_shell_prefix_allowlist_entry(&storage, &ws, &huge)?);
    assert!(save_shell_prefix_allowlist_entry(
        &storage,
        &ws,
        "cargo doc"
    )?);

    let ctx = resolve_shell_approval_context(
        &storage,
        "shell",
        ToolRiskTier::Tier2ExternalSideEffect,
        r#"{"command":"cargo doc --open"}"#,
        Some(&ws),
        TrustPreset::GuidedCraft,
        None,
        false,
        false,
    );
    assert!(!ctx.auto_approve);
    assert!(ctx.eligible_allowlist_prefix.is_none());
    Ok(())
}
