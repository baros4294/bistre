//! Resolves the key that seals the Linux secret vault (ADR-0010, `SECURITY.md`).
//!
//! - Android: the key is created and wrapped by the Android Keystore in the app's Kotlin host and
//!   handed to `init_runtime`, so this module is not consulted.
//! - Windows: DPAPI protects entries without a separate key.
//! - Linux: `BISTRE_VAULT_PASSPHRASE` (headless / systemd credentials) derives the key with
//!   Argon2id; otherwise the key lives in the Secret Service (`oo7`, D-Bus or the Flatpak portal).
//!   Without either, the vault stays read-only for old plaintext entries and refuses new writes.

use std::path::Path;

use bistre_crypto::VaultKey;

/// Environment variable holding a passphrase for headless Linux hosts without a Secret Service.
pub const VAULT_PASSPHRASE_ENV: &str = "BISTRE_VAULT_PASSPHRASE";

/// Returns the platform vault key for `data_dir`, or `None` when this platform needs none
/// (Windows) or no key source is available (logged; writes are then refused).
#[cfg(target_os = "linux")]
pub async fn resolve_vault_key(data_dir: &Path) -> Option<VaultKey> {
    if let Some(passphrase) = std::env::var_os(VAULT_PASSPHRASE_ENV).filter(|v| !v.is_empty()) {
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
    match secret_service_key(data_dir).await {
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

/// Deletes any stored Secret Service vault key for `data_dir` (both canonical and legacy raw paths)
/// during data wipe (`A-026`, `A-069`).
#[cfg(target_os = "linux")]
pub(crate) async fn delete_vault_key(data_dir: &Path) {
    let canonical = canonical_vault_dir_key(data_dir);
    let raw = data_dir.to_string_lossy().into_owned();
    let Ok(keyring) = oo7::Keyring::new().await else {
        tracing::debug!("Secret Service unavailable while clearing vault key during wipe");
        return;
    };
    if let Err(err) = keyring.unlock().await {
        tracing::debug!(error = %err, "Secret Service locked while clearing vault key during wipe");
        return;
    }
    for dir in [canonical.as_str(), raw.as_str()] {
        let attrs = [
            ("application", "bistre"),
            ("purpose", "vault-key"),
            ("data_dir", dir),
        ];
        if let Ok(items) = keyring.search_items(&attrs).await {
            for item in items {
                if let Err(err) = item.delete().await {
                    tracing::warn!(error = %err, "failed to delete Secret Service vault key");
                }
            }
        }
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
) -> bistre_protocol::BistreResult<Option<VaultKey>> {
    use bistre_protocol::{BistreError, DiagnosticKey};

    let fail = |detail: &'static str| {
        move |_| BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
    };
    let legacy_attrs = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", raw_dir),
    ];
    let legacy = keyring
        .search_items(&legacy_attrs)
        .await
        .map_err(fail("secret_service_search"))?;
    let Some(old_item) = legacy.first() else {
        return Ok(None);
    };
    old_item
        .unlock()
        .await
        .map_err(fail("secret_service_locked"))?;
    let secret = old_item
        .secret()
        .await
        .map_err(fail("secret_service_read"))?;
    let key = VaultKey::from_slice(secret.as_bytes())?;
    keyring
        .create_item(
            "Bistre secret vault key",
            canonical_attrs,
            oo7::Secret::blob(key.as_bytes()),
            true,
        )
        .await
        .map_err(fail("secret_service_store"))?;
    Ok(Some(key))
}

#[cfg(target_os = "linux")]
async fn secret_service_key(data_dir: &Path) -> bistre_protocol::BistreResult<VaultKey> {
    use bistre_protocol::{BistreError, DiagnosticKey};

    let fail = |detail: &'static str| {
        move |_| BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
    };
    let canonical_dir = canonical_vault_dir_key(data_dir);
    let raw_dir = data_dir.to_string_lossy().into_owned();
    let attributes = [
        ("application", "bistre"),
        ("purpose", "vault-key"),
        ("data_dir", canonical_dir.as_str()),
    ];
    let keyring = oo7::Keyring::new()
        .await
        .map_err(fail("secret_service_unavailable"))?;
    keyring
        .unlock()
        .await
        .map_err(fail("secret_service_locked"))?;
    let mut items = keyring
        .search_items(&attributes)
        .await
        .map_err(fail("secret_service_search"))?;
    // Legacy migration: fall back to uncanonicalized path if present and copy to canonical key (`A-069`).
    if items.is_empty()
        && raw_dir != canonical_dir
        && let Some(key) =
            migrate_legacy_secret_service_key(&keyring, &raw_dir, &attributes).await?
    {
        return Ok(key);
    }
    if items.is_empty() {
        let key = VaultKey::generate()?;
        keyring
            .create_item(
                "Bistre secret vault key",
                &attributes,
                oo7::Secret::blob(key.as_bytes()),
                true,
            )
            .await
            .map_err(fail("secret_service_store"))?;
        // Read back so two processes starting together converge on the stored key.
        items = keyring
            .search_items(&attributes)
            .await
            .map_err(fail("secret_service_search"))?;
    }
    let item = items.first().ok_or_else(|| {
        BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            "secret_service_store",
        )
    })?;
    item.unlock().await.map_err(fail("secret_service_locked"))?;
    let secret = item.secret().await.map_err(fail("secret_service_read"))?;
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
}
