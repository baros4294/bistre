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

/// Per-operation D-Bus timeout for fast startup Linux Secret Service checks.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_OP_TIMEOUT: Duration = Duration::from_millis(1_500);

/// Overall timeout budget for a fast startup Linux Secret Service key lookup or deletion, well below
/// `DAEMON_START_WAIT` (10 s) so cold start still has margin for engine open and IPC bind.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_TOTAL_TIMEOUT: Duration = Duration::from_secs(3);

/// Per-operation D-Bus timeout for interactive runtime unlock prompts (user answering keyring UI).
#[cfg(target_os = "linux")]
const SECRET_SERVICE_INTERACTIVE_OP_TIMEOUT: Duration = Duration::from_secs(60);

/// Overall timeout budget for interactive runtime unlock prompts.
#[cfg(target_os = "linux")]
const SECRET_SERVICE_INTERACTIVE_TOTAL_TIMEOUT: Duration = Duration::from_secs(90);

/// Whether a Linux Secret Service lookup is a fast non-interactive startup check or a user-driven
/// interactive runtime unlock.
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
pub async fn resolve_vault_key_interactive(
    data_dir: &Path,
) -> bistre_protocol::BistreResult<VaultKey> {
    if let Some(passphrase) = std::env::var_os(VAULT_PASSPHRASE_ENV).filter(|v| !v.is_empty()) {
        let passphrase = zeroize::Zeroizing::new(passphrase.into_encoded_bytes());
        let dir = data_dir.to_path_buf();
        return crate::off_worker::blocking(move || {
            bistre_crypto::sealed::passphrase_vault_key(&dir, &passphrase)
        })
        .await;
    }
    secret_service_key_with_mode(data_dir, SecretServiceMode::Interactive).await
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

/// Interactive runtime key resolution is Linux-only; other platforms supply keys via host channel
/// or DPAPI.
#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux interactive resolver."
)]
pub async fn resolve_vault_key_interactive(
    _data_dir: &Path,
) -> bistre_protocol::BistreResult<VaultKey> {
    Err(bistre_protocol::BistreError::with_detail(
        bistre_protocol::DiagnosticKey::CryptoVaultUnavailable,
        "no_vault_key",
    ))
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
fn allow_secret_service_key_creation(data_dir: &Path) -> bistre_protocol::BistreResult<()> {
    if bistre_crypto::local_vault_exists(data_dir) {
        return Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::CryptoVaultUnavailable,
            "secret_service_key_missing",
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
async fn ensure_keyring_unlocked(
    keyring: &oo7::Keyring,
    mode: SecretServiceMode,
    deadline: tokio::time::Instant,
) -> bistre_protocol::BistreResult<()> {
    let op = mode.op_timeout();
    match mode {
        SecretServiceMode::Startup => {
            if run_secret_service_op(deadline, op, "secret_service_locked", keyring.is_locked())
                .await?
            {
                return Err(bistre_protocol::BistreError::with_detail(
                    bistre_protocol::DiagnosticKey::CryptoVaultUnavailable,
                    "secret_service_locked",
                ));
            }
        }
        SecretServiceMode::Interactive => {
            run_secret_service_op(deadline, op, "secret_service_locked", keyring.unlock()).await?;
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
async fn ensure_item_unlocked(
    item: &oo7::Item,
    mode: SecretServiceMode,
    deadline: tokio::time::Instant,
) -> bistre_protocol::BistreResult<()> {
    let op = mode.op_timeout();
    match mode {
        SecretServiceMode::Startup => {
            if run_secret_service_op(deadline, op, "secret_service_locked", item.is_locked())
                .await?
            {
                return Err(bistre_protocol::BistreError::with_detail(
                    bistre_protocol::DiagnosticKey::CryptoVaultUnavailable,
                    "secret_service_locked",
                ));
            }
        }
        SecretServiceMode::Interactive => {
            run_secret_service_op(deadline, op, "secret_service_locked", item.unlock()).await?;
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
) -> bistre_protocol::BistreResult<Option<VaultKey>> {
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
    ensure_item_unlocked(old_item, mode, deadline).await?;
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
) -> bistre_protocol::BistreResult<VaultKey> {
    use bistre_protocol::{BistreError, DiagnosticKey};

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
    ensure_keyring_unlocked(&keyring, mode, deadline).await?;
    let mut items = run_secret_service_op(
        deadline,
        op,
        "secret_service_search",
        keyring.search_items(&attributes),
    )
    .await?;
    // Legacy migration: fall back to uncanonicalized path if present and copy to canonical key (`A-069`).
    if items.is_empty()
        && raw_dir != canonical_dir
        && let Some(key) =
            migrate_legacy_secret_service_key(&keyring, &raw_dir, &attributes, mode, deadline)
                .await?
    {
        return Ok(key);
    }
    if items.is_empty() {
        // Never overwrite or mint a replacement key if an existing vault file is present on disk.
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
        // Read back so two processes starting together converge on the stored key.
        items = run_secret_service_op(
            deadline,
            op,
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
    ensure_item_unlocked(item, mode, deadline).await?;
    let secret = run_secret_service_op(deadline, op, "secret_service_read", item.secret()).await?;
    VaultKey::from_slice(secret.as_bytes())
}

#[cfg(test)]
#[path = "vault_key_tests.rs"]
mod tests;
