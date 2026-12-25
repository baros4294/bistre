#[cfg(target_os = "linux")]
use super::secret_service::*;
use super::*;
#[cfg(target_os = "linux")]
use std::time::Duration;
#[cfg(target_os = "linux")]
use zbus::zvariant::OwnedObjectPath;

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
            async { Err(vault_err("secret_service_unavailable")) }
        },
    )
    .await;
    assert!(resolved.is_some());
    assert!(
        !called,
        "BISTRE_VAULT_PASSPHRASE must bypass D-Bus Secret Service"
    );

    // Empty passphrase must fall through to Secret Service lookup rather than deriving from "".
    let mut empty_called = false;
    let empty_err =
        resolve_key_from_passphrase_or_ss(dir.path(), Some(std::ffi::OsString::new()), || {
            empty_called = true;
            async { Err(vault_err("secret_service_unavailable")) }
        })
        .await;
    assert!(empty_called);
    assert!(empty_err.is_err());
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

#[cfg(target_os = "linux")]
#[tokio::test]
async fn run_blocking_isolated_completes_timers_inside_current_thread_runtime()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    let run_timer = || {
        let done = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&done);
        run_blocking_isolated(move || async move {
            tokio::time::sleep(Duration::from_millis(15)).await;
            flag.store(true, Ordering::SeqCst);
        });
        done.load(Ordering::SeqCst)
    };
    assert!(run_timer());
    assert!(
        std::thread::spawn(run_timer)
            .join()
            .map_err(|_| "outside thread panicked")?
    );
    Ok(())
}

#[test]
fn emit_degraded_vault_diagnostic_only_emits_for_non_unlocked_vaults()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let (tx, mut rx) = tokio::sync::broadcast::channel(8);

    let unlocked = bistre_crypto::LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    crate::platform::vault_rpc::emit_degraded_vault_diagnostic(&unlocked, &tx);
    assert!(
        rx.try_recv().is_err(),
        "unlocked vault must not emit degraded diagnostic"
    );

    let corrupt_dir = tempfile::tempdir()?;
    bistre_protocol::atomic_write_bytes(
        &corrupt_dir.path().join(bistre_crypto::LOCAL_VAULT_FILE),
        b"{not valid json",
    )?;
    let corrupt =
        bistre_crypto::LocalSecretVault::open(corrupt_dir.path(), Some(VaultKey::generate()?))?;
    crate::platform::vault_rpc::emit_degraded_vault_diagnostic(&corrupt, &tx);
    let event = rx.try_recv()?;
    assert!(matches!(
        event,
        bistre_protocol::EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::CryptoVaultUnavailable,
            detail_code: Some(ref code),
        } if code == "vault_corrupt_json"
    ));
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn prompt_path_distinguishes_root_from_prompt() {
    assert!(!is_prompt_path("/"));
    assert!(!is_prompt_path(""));
    assert!(is_prompt_path("/org/freedesktop/secrets/prompt/p1"));
    assert!(parse_prompt_completed(false).is_ok());
    assert!(parse_prompt_completed(true).is_err());
}

#[cfg(target_os = "linux")]
#[test]
fn parse_secret_payload_validates_plain_blob() -> Result<(), Box<dyn std::error::Error>> {
    let session = OwnedObjectPath::try_from("/org/freedesktop/secrets/session/s1")?;
    let raw_key = [0x5Au8; 32];
    let parsed = parse_secret_payload((
        session.clone(),
        Vec::new(),
        raw_key.to_vec(),
        SECRET_CONTENT_TYPE.to_owned(),
    ))?;
    assert_eq!(parsed.as_slice(), &raw_key);
    let vault_key = VaultKey::from_slice(&parsed)?;
    assert_eq!(vault_key.as_bytes(), &raw_key);

    assert!(
        parse_secret_payload((
            session.clone(),
            vec![1, 2, 3],
            raw_key.to_vec(),
            SECRET_CONTENT_TYPE.to_owned(),
        ))
        .is_err()
    );
    assert!(
        parse_secret_payload((
            session,
            Vec::new(),
            Vec::new(),
            SECRET_CONTENT_TYPE.to_owned(),
        ))
        .is_err()
    );
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn create_item_uses_ay_dbus_signature() -> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;
    use zbus::zvariant::Type;

    assert_eq!(<OutgoingSecret<'_> as Type>::SIGNATURE, "(oayays)");
    assert_eq!(
        <CreateItemRequest<'_> as Type>::SIGNATURE,
        "(a{sv}(oayays)b)"
    );

    let session = OwnedObjectPath::try_from("/org/freedesktop/secrets/session/s1")?;
    let attrs = HashMap::from([
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", "/tmp/bistre-test"),
    ]);
    let key = VaultKey::generate()?;
    let request = create_item_request(&session, &attrs, &key);
    assert_eq!(request.1.0, &session);
    assert_eq!(request.1.1, [0_u8; 0]);
    assert_eq!(request.1.2, key.as_bytes().as_slice());
    assert_eq!(request.1.3, SECRET_CONTENT_TYPE);
    assert!(request.2);

    let msg =
        zbus::Message::method_call("/org/freedesktop/secrets/collection/login", "CreateItem")?
            .interface("org.freedesktop.Secret.Collection")?
            .build(&request)?;
    assert_eq!(msg.header().signature(), "a{sv}(oayays)b");
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn alias_path_rejects_root_collection() -> Result<(), Box<dyn std::error::Error>> {
    let root = OwnedObjectPath::try_from("/")?;
    assert!(parse_alias_collection(root).is_none());

    let login = OwnedObjectPath::try_from("/org/freedesktop/secrets/collection/login")?;
    assert_eq!(parse_alias_collection(login.clone()), Some(login));
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
fn prompt_result_extracts_collection_path() -> Result<(), Box<dyn std::error::Error>> {
    use zbus::zvariant::{OwnedValue, Value};

    let login = OwnedObjectPath::try_from("/org/freedesktop/secrets/collection/login")?;
    let valid = OwnedValue::try_from(Value::from(login.clone()))?;
    assert_eq!(parse_prompt_object_path(valid)?, login);

    let root = OwnedValue::try_from(Value::from(OwnedObjectPath::try_from("/")?))?;
    assert!(parse_prompt_object_path(root).is_err());

    let wrong_type = OwnedValue::from(true);
    assert!(parse_prompt_object_path(wrong_type).is_err());
    Ok(())
}
