//! Resolves the key that seals the Linux secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: wrapped by Android Keystore in Kotlin and handed to `init_runtime` / `unlock_vault`.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` derives the key via Argon2id; otherwise Secret Service (`zbus` v5).

use std::path::Path;

#[cfg(any(not(target_os = "linux"), test))]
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

/// Canonical lookup path for Secret Service keyring attributes.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn canonical_vault_dir_key(data_dir: &Path) -> String {
    crate::ipc_client::canonical_data_dir(data_dir)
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
