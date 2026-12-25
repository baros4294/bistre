//! Resolves the key that seals the Linux secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: wrapped by Android Keystore in Kotlin and handed to `init_runtime` / `unlock_vault`.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` derives the key via Argon2id; otherwise Secret Service (`zbus` v5).

use std::path::Path;

use bistre_crypto::VaultKey;
use bistre_protocol::{BistreError, DiagnosticKey};

#[cfg(target_os = "linux")]
#[path = "secret_service.rs"]
mod secret_service;

#[cfg(target_os = "linux")]
pub(crate) use secret_service::delete_vault_key_blocking;
#[cfg(target_os = "linux")]
pub use secret_service::{resolve_vault_key, resolve_vault_key_interactive};

/// Environment variable holding a passphrase for headless Linux hosts without a Secret Service.
pub const VAULT_PASSPHRASE_ENV: &str = "BISTRE_VAULT_PASSPHRASE";

fn vault_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
}

#[cfg(target_os = "linux")]
pub(super) async fn resolve_key_from_passphrase_or_ss<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> bistre_protocol::BistreResult<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = bistre_protocol::BistreResult<VaultKey>>,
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
pub(super) async fn resolve_vault_key_inner<F, Fut>(
    data_dir: &Path,
    passphrase: Option<std::ffi::OsString>,
    secret_service_lookup: F,
) -> Option<VaultKey>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = bistre_protocol::BistreResult<VaultKey>>,
{
    match resolve_key_from_passphrase_or_ss(data_dir, passphrase, secret_service_lookup).await {
        Ok(key) => Some(key),
        Err(err) => {
            crate::events::warn_err(
                &err,
                "vault key unavailable; new API keys cannot be stored until one is available",
            );
            None
        }
    }
}

#[cfg(target_os = "linux")]
pub(super) fn run_blocking_isolated<F, Fut>(f: F)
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

#[cfg(target_os = "linux")]
pub(super) fn allow_secret_service_key_creation(
    data_dir: &Path,
) -> bistre_protocol::BistreResult<()> {
    (!bistre_crypto::local_vault_exists(data_dir))
        .then_some(())
        .ok_or_else(|| vault_err("secret_service_key_missing"))
}

/// Canonical lookup path for Secret Service keyring attributes.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn canonical_vault_dir_key(data_dir: &Path) -> String {
    bistre_protocol::canonical_data_dir(data_dir)
        .to_string_lossy()
        .into_owned()
}

#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux Secret Service resolver."
)]
pub async fn resolve_vault_key(_data_dir: &Path) -> Option<VaultKey> {
    None
}

#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux interactive resolver."
)]
pub async fn resolve_vault_key_interactive(
    _data_dir: &Path,
) -> bistre_protocol::BistreResult<VaultKey> {
    Err(vault_err("no_vault_key"))
}

#[cfg(not(target_os = "linux"))]
pub(crate) fn delete_vault_key_blocking(_data_dir: &Path) {}

#[cfg(test)]
#[path = "vault_key_tests.rs"]
mod tests;
