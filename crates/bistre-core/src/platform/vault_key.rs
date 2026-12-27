//! Resolves the key that seals the local secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: wrapped by Android Keystore in Kotlin and handed to `init_runtime` / `unlock_vault`.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` derives the key via Argon2id; otherwise uses a
//!   `0600` owner-only key file inside `<data_dir>`.

use std::path::Path;

use bistre_crypto::VaultKey;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Environment variable holding a passphrase for headless Linux hosts.
pub const VAULT_PASSPHRASE_ENV: &str = "BISTRE_VAULT_PASSPHRASE";

#[cfg(target_os = "linux")]
const LOCAL_KEY_FILE: &str = "bistre_vault.key";
#[cfg(target_os = "linux")]
const MAX_LOCAL_KEY_FILE_BYTES: usize = bistre_crypto::sealed::VAULT_KEY_LEN;

fn vault_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
}

#[cfg(target_os = "linux")]
fn load_or_create_local_key_file(data_dir: &Path) -> BistreResult<VaultKey> {
    let key_path = data_dir.join(LOCAL_KEY_FILE);
    match bistre_protocol::read_bounded_bytes(&key_path, MAX_LOCAL_KEY_FILE_BYTES) {
        Ok(raw) => VaultKey::from_slice(&raw),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            if bistre_crypto::local_vault_exists(data_dir) {
                return Err(vault_err("vault_key_missing"));
            }
            let key = VaultKey::generate()?;
            bistre_protocol::ensure_private_dir(data_dir)
                .map_err(|_| vault_err("vault_dir_create_failed"))?;
            bistre_protocol::atomic_write_bytes_private(&key_path, key.as_bytes())
                .map_err(|_| vault_err("vault_key_write_failed"))?;
            Ok(key)
        }
        Err(err) if err.kind() == std::io::ErrorKind::InvalidData => {
            Err(vault_err("vault_key_invalid"))
        }
        Err(_) => Err(vault_err("vault_key_read_failed")),
    }
}

#[cfg(target_os = "linux")]
async fn resolve_key_linux(data_dir: &Path) -> BistreResult<VaultKey> {
    if let Some(passphrase) = std::env::var_os(VAULT_PASSPHRASE_ENV).filter(|v| !v.is_empty()) {
        let passphrase = zeroize::Zeroizing::new(passphrase.into_encoded_bytes());
        let dir = data_dir.to_path_buf();
        return crate::off_worker::blocking(move || {
            bistre_crypto::sealed::passphrase_vault_key(&dir, &passphrase)
        })
        .await;
    }
    let dir = data_dir.to_path_buf();
    crate::off_worker::blocking(move || load_or_create_local_key_file(&dir)).await
}

/// Resolves the vault key on Linux (passphrase env or `0600` key file); returns `None` on
/// non-Linux platforms where DPAPI or Android Keystore manages sealing.
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key(data_dir: &Path) -> Option<VaultKey> {
    match resolve_key_linux(data_dir).await {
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

/// Resolves the vault key interactively (propagating errors on failure).
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key_interactive(data_dir: &Path) -> BistreResult<VaultKey> {
    resolve_key_linux(data_dir).await
}

/// Deletes the local vault key file on Linux during data wipe / vault reset.
#[cfg(target_os = "linux")]
pub(crate) fn delete_vault_key_blocking(data_dir: &Path) {
    let key_path = data_dir.join(LOCAL_KEY_FILE);
    if let Err(err) = std::fs::remove_file(&key_path)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::warn!(error = %err, "failed to remove local vault key file");
    }
}

#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux vault key resolver."
)]
pub async fn resolve_vault_key(_data_dir: &Path) -> Option<VaultKey> {
    None
}

#[cfg(not(target_os = "linux"))]
#[expect(
    clippy::unused_async,
    reason = "Same async signature as the Linux interactive resolver."
)]
pub async fn resolve_vault_key_interactive(_data_dir: &Path) -> BistreResult<VaultKey> {
    Err(vault_err("no_vault_key"))
}

#[cfg(not(target_os = "linux"))]
pub(crate) fn delete_vault_key_blocking(_data_dir: &Path) {}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn resolves_and_persists_local_key_file() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let first = resolve_vault_key_interactive(dir.path()).await?;
        let second = resolve_vault_key_interactive(dir.path()).await?;
        assert_eq!(first.as_bytes(), second.as_bytes());
        delete_vault_key_blocking(dir.path());
        Ok(())
    }

    #[test]
    fn oversized_local_key_file_fails_closed() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let bloated = vec![0x42_u8; MAX_LOCAL_KEY_FILE_BYTES + 16];
        bistre_protocol::atomic_write_bytes(&dir.path().join(LOCAL_KEY_FILE), &bloated)?;
        let err = load_or_create_local_key_file(dir.path()).err();
        assert_eq!(
            err.and_then(|e| e.detail_code),
            Some("vault_key_invalid".to_owned())
        );
        Ok(())
    }
}
