use super::*;

#[test]
fn canonical_vault_dir_key_normalizes_trailing_slashes_and_dot_segments()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let plain = canonical_vault_dir_key(dir.path());
    let with_dot = canonical_vault_dir_key(&dir.path().join("."));
    let with_sub_parent = canonical_vault_dir_key(&dir.path().join("sub").join(".."));
    assert_eq!(plain, with_dot);
    assert_eq!(plain, with_sub_parent);
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test(start_paused = true)]
async fn secret_service_op_times_out_with_typed_diagnostic_and_total_budget()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::DiagnosticKey;

    let deadline = tokio::time::Instant::now() + SECRET_SERVICE_TOTAL_TIMEOUT;
    let start = tokio::time::Instant::now();
    let err = run_secret_service_op::<(), (), _>(
        deadline,
        SECRET_SERVICE_OP_TIMEOUT,
        "secret_service_locked",
        std::future::pending(),
    )
    .await
    .err()
    .ok_or("stalled Secret Service op must time out")?;
    assert_eq!(err.key, DiagnosticKey::CryptoVaultUnavailable);
    assert_eq!(
        err.detail_code.as_deref(),
        Some(SECRET_SERVICE_TIMEOUT_DETAIL)
    );
    assert_eq!(start.elapsed(), SECRET_SERVICE_OP_TIMEOUT);

    let err2 = run_secret_service_op::<(), (), _>(
        deadline,
        SECRET_SERVICE_OP_TIMEOUT,
        "secret_service_search",
        std::future::pending(),
    )
    .await
    .err()
    .ok_or("second stalled op must time out")?;
    assert_eq!(
        err2.detail_code.as_deref(),
        Some(SECRET_SERVICE_TIMEOUT_DETAIL)
    );
    assert_eq!(start.elapsed(), SECRET_SERVICE_TOTAL_TIMEOUT);

    let after = tokio::time::Instant::now();
    let err3 = run_secret_service_op::<(), (), _>(
        deadline,
        SECRET_SERVICE_OP_TIMEOUT,
        "secret_service_read",
        async { Ok::<(), ()>(()) },
    )
    .await
    .err()
    .ok_or("exhausted deadline must fail immediately")?;
    assert_eq!(
        err3.detail_code.as_deref(),
        Some(SECRET_SERVICE_TIMEOUT_DETAIL)
    );
    assert!(after.elapsed().is_zero());
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test(start_paused = true)]
async fn secret_service_op_preserves_non_timeout_detail_code()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::DiagnosticKey;

    let deadline = tokio::time::Instant::now() + SECRET_SERVICE_TOTAL_TIMEOUT;
    let err = run_secret_service_op::<(), &str, _>(
        deadline,
        SECRET_SERVICE_OP_TIMEOUT,
        "secret_service_locked",
        async { Err("raw-keyring-payload-must-not-leak") },
    )
    .await
    .err()
    .ok_or("failed Secret Service op must return error")?;
    assert_eq!(err.key, DiagnosticKey::CryptoVaultUnavailable);
    assert_eq!(err.detail_code.as_deref(), Some("secret_service_locked"));
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test(start_paused = true)]
async fn resolve_vault_key_returns_none_on_stalled_secret_service()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let start = tokio::time::Instant::now();
    let deadline = start + SECRET_SERVICE_TOTAL_TIMEOUT;
    let resolved = resolve_vault_key_inner(dir.path(), None, || async move {
        run_secret_service_op::<VaultKey, (), _>(
            deadline,
            SECRET_SERVICE_OP_TIMEOUT,
            "secret_service_unavailable",
            std::future::pending(),
        )
        .await
    })
    .await;
    assert!(resolved.is_none());
    assert!(start.elapsed() < crate::daemon_launch::DAEMON_START_WAIT);
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn resolve_vault_key_uses_passphrase_without_calling_secret_service()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let mut called = false;
    let resolved = resolve_vault_key_inner(
        dir.path(),
        Some(std::ffi::OsString::from("headless-test-passphrase")),
        || {
            called = true;
            async {
                Err(bistre_protocol::BistreError::with_detail(
                    bistre_protocol::DiagnosticKey::CryptoVaultUnavailable,
                    "secret_service_unavailable",
                ))
            }
        },
    )
    .await;
    assert!(resolved.is_some());
    assert!(
        !called,
        "BISTRE_VAULT_PASSPHRASE must bypass D-Bus Secret Service"
    );
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn secret_service_key_creation_is_blocked_when_vault_exists_and_modes_have_distinct_budgets()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    assert!(allow_secret_service_key_creation(dir.path()).is_ok());

    bistre_protocol::atomic_write_bytes(&dir.path().join(bistre_crypto::LOCAL_VAULT_FILE), b"{}")?;
    let err = allow_secret_service_key_creation(dir.path())
        .err()
        .ok_or("existing vault must block automatic replacement key creation")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("secret_service_key_missing")
    );

    assert!(
        SecretServiceMode::Startup.total_timeout() < SecretServiceMode::Interactive.total_timeout()
    );
    assert!(SecretServiceMode::Startup.op_timeout() < SecretServiceMode::Interactive.op_timeout());
    Ok(())
}
