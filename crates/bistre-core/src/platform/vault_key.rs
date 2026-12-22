//! Resolves the key that seals the Linux secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: wrapped by Android Keystore in Kotlin and handed to `init_runtime` / `unlock_vault`.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` derives the key via Argon2id; otherwise Secret Service (`oo7`).

use std::path::Path;
#[cfg(target_os = "linux")]
use std::time::Duration;

use bistre_crypto::VaultKey;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Environment variable holding a passphrase for headless Linux hosts without a Secret Service.
pub const VAULT_PASSPHRASE_ENV: &str = "BISTRE_VAULT_PASSPHRASE";

#[cfg(target_os = "linux")]
const SECRET_SERVICE_OP_TIMEOUT: Duration = Duration::from_millis(1_500);
#[cfg(target_os = "linux")]
const SECRET_SERVICE_TOTAL_TIMEOUT: Duration = Duration::from_secs(3);
#[cfg(target_os = "linux")]
const SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT: Duration = Duration::from_secs(60);
#[cfg(target_os = "linux")]
const SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT: Duration = Duration::from_secs(90);
#[cfg(target_os = "linux")]
const SECRET_SERVICE_TIMEOUT_DETAIL: &str = "secret_service_timeout";

fn vault_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
}

#[cfg(target_os = "linux")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SecretServiceMode {
    Startup,
    Interactive,
}

#[cfg(target_os = "linux")]
impl SecretServiceMode {
    const fn op_timeout(self) -> Duration {
        match self {
            Self::Startup => SECRET_SERVICE_OP_TIMEOUT,
            Self::Interactive => SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT,
        }
    }

    const fn total_timeout(self) -> Duration {
        match self {
            Self::Startup => SECRET_SERVICE_TOTAL_TIMEOUT,
            Self::Interactive => SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT,
        }
    }
}

#[cfg(target_os = "linux")]
async fn ss_op<T, E, Fut>(
    deadline: tokio::time::Instant,
    detail: &'static str,
    fut: Fut,
) -> BistreResult<T>
where
    Fut: Future<Output = Result<T, E>>,
{
    run_secret_service_op(deadline, SECRET_SERVICE_OP_TIMEOUT, detail, fut).await
}

#[cfg(target_os = "linux")]
async fn run_secret_service_op<T, E, Fut>(
    deadline: tokio::time::Instant,
    op_timeout: Duration,
    detail: &'static str,
    fut: Fut,
) -> BistreResult<T>
where
    Fut: Future<Output = Result<T, E>>,
{
    let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
    if remaining.is_zero() {
        return Err(vault_err(SECRET_SERVICE_TIMEOUT_DETAIL));
    }
    match tokio::time::timeout(remaining.min(op_timeout), fut).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(_)) => Err(vault_err(detail)),
        Err(_) => Err(vault_err(SECRET_SERVICE_TIMEOUT_DETAIL)),
    }
}

#[cfg(target_os = "linux")]
async fn resolve_key_from_passphrase_or_ss<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> BistreResult<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = BistreResult<VaultKey>>,
{
    if let Some(passphrase) = passphrase.filter(|v| !v.is_empty()) {
        let passphrase = zeroize::Zeroizing::new(passphrase.into_encoded_bytes());
        let dir = data_dir.to_path_buf();
        return crate::off_worker::blocking(move || {
            bistre_crypto::sealed::passphrase_vault_key(&dir, &passphrase)
        })
        .await;
    }
    secret_service_lookup().await
}

#[cfg(target_os = "linux")]
async fn resolve_vault_key_inner<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> Option<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = BistreResult<VaultKey>>,
{
    match resolve_key_from_passphrase_or_ss(data_dir, passphrase, secret_service_lookup).await {
        Ok(key) => Some(key),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "vault key unavailable; new API keys cannot be stored until one is available"
            );
            None
        }
    }
}

/// Returns the platform vault key for `data_dir` using a fast non-interactive startup check,
/// or `None` when this platform needs none (Windows) or no key source is immediately available.
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key(data_dir: &Path) -> Option<VaultKey> {
    resolve_vault_key_inner(data_dir, std::env::var_os(VAULT_PASSPHRASE_ENV), || {
        secret_service_key_with_mode(data_dir, SecretServiceMode::Startup)
    })
    .await
}

/// Resolves the platform vault key interactively at runtime (e.g. via `unlock_vault`), allowing
/// the user to answer a desktop keyring unlock prompt without startup timeouts.
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key_interactive(data_dir: &Path) -> BistreResult<VaultKey> {
    resolve_key_from_passphrase_or_ss(data_dir, std::env::var_os(VAULT_PASSPHRASE_ENV), || {
        secret_service_key_with_mode(data_dir, SecretServiceMode::Interactive)
    })
    .await
}

/// Returns `None` on platforms that do not use Linux Secret Service key resolution.
#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux Secret Service resolver."
)]
pub async fn resolve_vault_key(_data_dir: &Path) -> Option<VaultKey> {
    None
}

/// Non-Linux platforms supply vault keys via host channel or DPAPI rather than Secret Service.
#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux interactive resolver."
)]
pub async fn resolve_vault_key_interactive(_data_dir: &Path) -> BistreResult<VaultKey> {
    non_linux_vault_key_unavailable()
}

#[cfg(not(target_os = "linux"))]
fn non_linux_vault_key_unavailable() -> BistreResult<VaultKey> {
    Err(vault_err("no_vault_key"))
}

/// Canonical lookup path for Secret Service keyring attributes (`A-069`).
#[cfg(any(target_os = "linux", test))]
pub(crate) fn canonical_vault_dir_key(data_dir: &Path) -> String {
    crate::ipc_client::canonical_data_dir(data_dir)
        .to_string_lossy()
        .into_owned()
}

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

#[cfg(target_os = "linux")]
fn run_blocking_isolated<F, Fut>(f: F)
where
    F: FnOnce() -> Fut + Send + 'static,
    Fut: Future<Output = ()>,
{
    let run = move || match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt.block_on(f()),
        Err(err) => {
            tracing::warn!(error = %err, "failed to build isolated runtime for vault cleanup");
        }
    };
    if tokio::runtime::Handle::try_current().is_ok() {
        if std::thread::spawn(run).join().is_err() {
            tracing::warn!("isolated vault cleanup thread panicked");
        }
    } else {
        run();
    }
}

/// Removes the Linux Secret Service key from synchronous wipe paths (`A-026`, `A-069`).
#[cfg(target_os = "linux")]
pub(crate) fn delete_vault_key_blocking(data_dir: &Path) {
    let dir = data_dir.to_path_buf();
    run_blocking_isolated(move || async move { delete_vault_key(&dir).await });
}

#[cfg(not(target_os = "linux"))]
pub(crate) fn delete_vault_key_blocking(_data_dir: &Path) {}

#[cfg(target_os = "linux")]
fn allow_secret_service_key_creation(data_dir: &Path) -> BistreResult<()> {
    if bistre_crypto::local_vault_exists(data_dir) {
        return Err(vault_err("secret_service_key_missing"));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
async fn ensure_unlocked<E1, E2, F1, F2>(
    mode: SecretServiceMode,
    deadline: tokio::time::Instant,
    is_locked: impl FnOnce() -> F1,
    unlock: impl FnOnce() -> F2,
) -> BistreResult<()>
where
    F1: Future<Output = Result<bool, E1>>,
    F2: Future<Output = Result<(), E2>>,
{
    let op = mode.op_timeout();
    match mode {
        SecretServiceMode::Startup => {
            if run_secret_service_op(deadline, op, "secret_service_locked", is_locked()).await? {
                return Err(vault_err("secret_service_locked"));
            }
        }
        SecretServiceMode::Interactive => {
            run_secret_service_op(deadline, op, "secret_service_locked", unlock()).await?;
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
async fn migrate_legacy_secret_service_key(
    keyring: &oo7::Keyring,
    raw_dir: &str,
    canonical_attrs: &[(&str, &str); 3],
    mode: SecretServiceMode,
    deadline: tokio::time::Instant,
) -> BistreResult<Option<VaultKey>> {
    let op = mode.op_timeout();
    let legacy_attrs = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", raw_dir),
    ];
    let legacy = run_secret_service_op(
        deadline,
        op,
        "secret_service_search",
        keyring.search_items(&legacy_attrs),
    )
    .await?;
    let Some(old_item) = legacy.first() else {
        return Ok(None);
    };
    ensure_unlocked(
        mode,
        deadline,
        || old_item.is_locked(),
        || old_item.unlock(),
    )
    .await?;
    let secret =
        run_secret_service_op(deadline, op, "secret_service_read", old_item.secret()).await?;
    let key = VaultKey::from_slice(secret.as_bytes())?;
    run_secret_service_op(
        deadline,
        op,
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
async fn secret_service_key_with_mode(
    data_dir: &Path,
    mode: SecretServiceMode,
) -> BistreResult<VaultKey> {
    let op = mode.op_timeout();
    let deadline = tokio::time::Instant::now() + mode.total_timeout();
    let canonical_dir = canonical_vault_dir_key(data_dir);
    let raw_dir = data_dir.to_string_lossy().into_owned();
    let attributes = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", canonical_dir.as_str()),
    ];
    let keyring = run_secret_service_op(
        deadline,
        op,
        "secret_service_unavailable",
        oo7::Keyring::new(),
    )
    .await?;
    ensure_unlocked(mode, deadline, || keyring.is_locked(), || keyring.unlock()).await?;
    let mut items = run_secret_service_op(
        deadline,
        op,
        "secret_service_search",
        keyring.search_items(&attributes),
    )
    .await?;
    if items.is_empty()
        && raw_dir != canonical_dir
        && let Some(key) =
            migrate_legacy_secret_service_key(&keyring, &raw_dir, &attributes, mode, deadline)
                .await?
    {
        return Ok(key);
    }
    if items.is_empty() {
        allow_secret_service_key_creation(data_dir)?;
        let key = VaultKey::generate()?;
        run_secret_service_op(
            deadline,
            op,
            "secret_service_store",
            keyring.create_item(
                "Bistre secret vault key",
                &attributes,
                oo7::Secret::blob(key.as_bytes()),
                true,
            ),
        )
        .await?;
        items = run_secret_service_op(
            deadline,
            op,
            "secret_service_search",
            keyring.search_items(&attributes),
        )
        .await?;
    }
    let item = items
        .first()
        .ok_or_else(|| vault_err("secret_service_store"))?;
    ensure_unlocked(mode, deadline, || item.is_locked(), || item.unlock()).await?;
    let secret = run_secret_service_op(deadline, op, "secret_service_read", item.secret()).await?;
    VaultKey::from_slice(secret.as_bytes())
}

#[cfg(test)]
#[path = "vault_key_tests.rs"]
mod tests;
