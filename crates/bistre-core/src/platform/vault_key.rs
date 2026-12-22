//! Resolves the key that seals the Linux secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: the key is created and wrapped by the Android Keystore in the app's Kotlin host and
//!   handed to `init_runtime`, so this module is not consulted.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` (headless / systemd credentials) derives the key with
//!   Argon2id; otherwise the key lives in the Secret Service (`oo7`, D-Bus or the Flatpak portal).
//!   Without either, the vault stays read-only for old plaintext entries and refuses new writes.

use std::path::Path;
#[cfg(target_os = "linux")]
use std::time::Duration;

use bistre_crypto::VaultKey;

/// Environment variable holding a passphrase for headless Linux hosts without a Secret Service.
pub const VAULT_PASSPHRASE_ENV: &str = "BISTRE_VAULT_PASSPHRASE";

/// Per-operation D-Bus timeout for Linux Secret Service calls.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_OP_TIMEOUT: Duration = Duration::from_millis(1_500);

/// Overall timeout budget for a Linux Secret Service key lookup or deletion, well below
/// `DAEMON_START_WAIT` (10 s) so cold start still has margin for engine open and IPC bind.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_TOTAL_TIMEOUT: Duration = Duration::from_secs(3);

/// Diagnostic detail code emitted when a Linux Secret Service D-Bus call exceeds its budget.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_TIMEOUT_DETAIL: &str = "secret_service_timeout";

/// Runs a Secret Service D-Bus future using the default per-operation timeout and `deadline`.
#[cfg(target_os = "linux")]
async fn ss_op<T, E, Fut>(
    deadline: tokio::time::Instant,
    error_detail: &'static str,
    fut: Fut,
) -> bistre_protocol::BistreResult<T>
where
    Fut: Future<Output = Result<T, E>>,
{
    run_secret_service_op(deadline, SECRET_SERVICE_OP_TIMEOUT, error_detail, fut).await
}

/// Runs a single Secret Service D-Bus future bounded by `op_timeout` and overall `deadline`.
#[cfg(target_os = "linux")]
async fn run_secret_service_op<T, E, Fut>(
    deadline: tokio::time::Instant,
    op_timeout: Duration,
    error_detail: &'static str,
    fut: Fut,
) -> bistre_protocol::BistreResult<T>
where
    Fut: Future<Output = Result<T, E>>,
{
    use bistre_protocol::{BistreError, DiagnosticKey};

    let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
    if remaining.is_zero() {
        return Err(BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            SECRET_SERVICE_TIMEOUT_DETAIL,
        ));
    }
    let budget = remaining.min(op_timeout);
    match tokio::time::timeout(budget, fut).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(_)) => Err(BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            error_detail,
        )),
        Err(_) => Err(BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            SECRET_SERVICE_TIMEOUT_DETAIL,
        )),
    }
}

#[cfg(target_os = "linux")]
async fn resolve_vault_key_inner<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> Option<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = bistre_protocol::BistreResult<VaultKey>>,
{
    if let Some(passphrase) = passphrase.filter(|v| !v.is_empty()) {
        let passphrase = zeroize::Zeroizing::new(passphrase.into_encoded_bytes());
        let dir = data_dir.to_path_buf();
        return match crate::off_worker::blocking(move || {
            bistre_crypto::sealed::passphrase_vault_key(&dir, &passphrase)
        })
        .await
        {
            Ok(key) => Some(key),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "vault passphrase key derivation failed"
                );
                None
            }
        };
    }
    match secret_service_lookup().await {
        Ok(key) => Some(key),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "no Secret Service vault key; new API keys cannot be stored until one is available"
            );
            None
        }
    }
}

/// Returns the platform vault key for `data_dir`, or `None` when this platform needs none
/// (Windows) or no key source is available (logged; writes are then refused).
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key(data_dir: &Path) -> Option<VaultKey> {
    resolve_vault_key_inner(data_dir, std::env::var_os(VAULT_PASSPHRASE_ENV), || {
        secret_service_key(data_dir)
    })
    .await
}

/// Returns the platform vault key for `data_dir`, or `None` when this platform needs none
/// (Windows) or no key source is available (logged; writes are then refused).
#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux Secret Service resolver."
)]
pub async fn resolve_vault_key(_data_dir: &Path) -> Option<VaultKey> {
    None
}

/// Canonical lookup path for Secret Service keyring attributes (`A-069`).
#[cfg(any(target_os = "linux", test))]
pub(crate) fn canonical_vault_dir_key(data_dir: &Path) -> String {
    crate::ipc_client::canonical_data_dir(data_dir)
        .to_string_lossy()
        .into_owned()
}

/// Deletes matching Secret Service vault key items for one `data_dir` attribute value.
/// Returns `false` if the Secret Service timed out so the caller aborts remaining work.
#[cfg(target_os = "linux")]
async fn delete_vault_key_for_dir(
    keyring: &oo7::Keyring,
    dir: &str,
    deadline: tokio::time::Instant,
) -> bool {
    let attrs = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", dir),
    ];
    let items = match ss_op(
        deadline,
        "secret_service_search",
        keyring.search_items(&attrs),
    )
    .await
    {
        Ok(items) => items,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "failed to search Secret Service vault key during wipe"
            );
            return err.detail_code.as_deref() != Some(SECRET_SERVICE_TIMEOUT_DETAIL);
        }
    };
    for item in items {
        if let Err(err) = ss_op(deadline, "secret_service_delete", item.delete()).await {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "failed to delete Secret Service vault key"
            );
            if err.detail_code.as_deref() == Some(SECRET_SERVICE_TIMEOUT_DETAIL) {
                return false;
            }
        }
    }
    true
}

/// Deletes any stored Secret Service vault key for `data_dir` (both canonical and legacy raw paths)
/// during data wipe (`A-026`, `A-069`).
#[cfg(target_os = "linux")]
pub(crate) async fn delete_vault_key(data_dir: &Path) {
    let deadline = tokio::time::Instant::now() + SECRET_SERVICE_TOTAL_TIMEOUT;
    let canonical = canonical_vault_dir_key(data_dir);
    let raw = data_dir.to_string_lossy().into_owned();
    let keyring = match ss_op(deadline, "secret_service_unavailable", oo7::Keyring::new()).await {
        Ok(keyring) => keyring,
        Err(err) => {
            tracing::debug!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "Secret Service unavailable while clearing vault key during wipe"
            );
            return;
        }
    };
    if let Err(err) = ss_op(deadline, "secret_service_locked", keyring.unlock()).await {
        tracing::debug!(
            key = err.key.as_key(),
            detail = err.detail_code.as_deref().unwrap_or(""),
            "Secret Service locked while clearing vault key during wipe"
        );
        return;
    }
    if !delete_vault_key_for_dir(&keyring, &canonical, deadline).await {
        return;
    }
    if raw != canonical {
        let _completed = delete_vault_key_for_dir(&keyring, &raw, deadline).await;
    }
}

/// Removes the Linux Secret Service key from synchronous wipe paths (`A-026`, `A-069`).
#[cfg(target_os = "linux")]
pub(crate) fn delete_vault_key_blocking(data_dir: &Path) {
    let dir = data_dir.to_path_buf();
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        let _join = std::thread::spawn(move || handle.block_on(delete_vault_key(&dir))).join();
    } else if let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        rt.block_on(delete_vault_key(&dir));
    }
}

/// No-op on platforms without Linux Secret Service keyring entries.
#[cfg(not(target_os = "linux"))]
pub(crate) fn delete_vault_key_blocking(_data_dir: &Path) {}

#[cfg(target_os = "linux")]
async fn migrate_legacy_secret_service_key(
    keyring: &oo7::Keyring,
    raw_dir: &str,
    canonical_attrs: &[(&str, &str); 3],
    deadline: tokio::time::Instant,
) -> bistre_protocol::BistreResult<Option<VaultKey>> {
    let legacy_attrs = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", raw_dir),
    ];
    let legacy = ss_op(
        deadline,
        "secret_service_search",
        keyring.search_items(&legacy_attrs),
    )
    .await?;
    let Some(old_item) = legacy.first() else {
        return Ok(None);
    };
    ss_op(deadline, "secret_service_locked", old_item.unlock()).await?;
    let secret = ss_op(deadline, "secret_service_read", old_item.secret()).await?;
    let key = VaultKey::from_slice(secret.as_bytes())?;
    ss_op(
        deadline,
        "secret_service_store",
        keyring.create_item(
            "Bistre secret vault key",
            canonical_attrs,
            oo7::Secret::blob(key.as_bytes()),
            true,
        ),
    )
    .await?;
    Ok(Some(key))
}

#[cfg(target_os = "linux")]
async fn secret_service_key(data_dir: &Path) -> bistre_protocol::BistreResult<VaultKey> {
    use bistre_protocol::{BistreError, DiagnosticKey};

    let deadline = tokio::time::Instant::now() + SECRET_SERVICE_TOTAL_TIMEOUT;
    let canonical_dir = canonical_vault_dir_key(data_dir);
    let raw_dir = data_dir.to_string_lossy().into_owned();
    let attributes = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", canonical_dir.as_str()),
    ];
    let keyring = ss_op(deadline, "secret_service_unavailable", oo7::Keyring::new()).await?;
    ss_op(deadline, "secret_service_locked", keyring.unlock()).await?;
    let mut items = ss_op(
        deadline,
        "secret_service_search",
        keyring.search_items(&attributes),
    )
    .await?;
    // Legacy migration: fall back to uncanonicalized path if present and copy to canonical key (`A-069`).
    if items.is_empty()
        && raw_dir != canonical_dir
        && let Some(key) =
            migrate_legacy_secret_service_key(&keyring, &raw_dir, &attributes, deadline).await?
    {
        return Ok(key);
    }
    if items.is_empty() {
        let key = VaultKey::generate()?;
        ss_op(
            deadline,
            "secret_service_store",
            keyring.create_item(
                "Bistre secret vault key",
                &attributes,
                oo7::Secret::blob(key.as_bytes()),
                true,
            ),
        )
        .await?;
        // Read back so two processes starting together converge on the stored key.
        items = ss_op(
            deadline,
            "secret_service_search",
            keyring.search_items(&attributes),
        )
        .await?;
    }
    let item = items.first().ok_or_else(|| {
        BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            "secret_service_store",
        )
    })?;
    ss_op(deadline, "secret_service_locked", item.unlock()).await?;
    let secret = ss_op(deadline, "secret_service_read", item.secret()).await?;
    VaultKey::from_slice(secret.as_bytes())
}

#[cfg(test)]
mod tests {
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

        // A second stalled op exhausts the remaining total budget and stops at SECRET_SERVICE_TOTAL_TIMEOUT.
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

        // Once deadline is exhausted, subsequent ops fail immediately without waiting.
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
}
