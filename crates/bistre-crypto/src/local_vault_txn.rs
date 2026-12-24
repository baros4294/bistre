//! Transactional batch, snapshot/rollback, and prefix-listing operations on [`LocalSecretVault`].

use std::collections::BTreeMap;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::local_vault::{LocalSecretVault, VaultProtection, reject_reserved};
use crate::{RESERVED_PREFIX, sealed};
#[cfg(windows)]
use crate::{dpapi, dpapi_protect_bytes};

/// Opaque sealed snapshot of a [`LocalSecretVault`] map for transactional rollback.
#[derive(Debug, Clone)]
pub struct VaultSnapshot(BTreeMap<String, String>);

pub(crate) fn seal_entry(
    protection: &VaultProtection,
    key: &str,
    secret: &[u8],
) -> BistreResult<String> {
    match protection {
        #[cfg(windows)]
        VaultProtection::Dpapi => dpapi::protect_entry_with(key, secret, &dpapi_protect_bytes),
        VaultProtection::Unlocked(vault_key) => sealed::seal(vault_key, key, secret),
        VaultProtection::Locked { reason }
        | VaultProtection::KeyMismatch { reason }
        | VaultProtection::Corrupt { reason } => Err(BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            reason.as_deref().unwrap_or("no_vault_key"),
        )),
    }
}

impl LocalSecretVault {
    /// Verifies that the vault has an active write protection backend and can read its backing map.
    pub fn ensure_writable(&self) -> BistreResult<()> {
        let guard = self.lock_state();
        match &*guard {
            #[cfg(windows)]
            VaultProtection::Dpapi => {}
            VaultProtection::Unlocked(_) => {}
            VaultProtection::Locked { reason }
            | VaultProtection::KeyMismatch { reason }
            | VaultProtection::Corrupt { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("no_vault_key"),
                ));
            }
        }
        self.read_map().map(|_| ())
    }

    /// Captures the current sealed vault map for rollback if a later multi-store commit step fails.
    pub fn snapshot_raw(&self) -> BistreResult<VaultSnapshot> {
        let _guard = self.lock_state();
        Ok(VaultSnapshot(self.read_map()?))
    }

    /// Atomically restores the sealed vault map captured by [`Self::snapshot_raw`].
    pub fn restore_snapshot(&self, snapshot: &VaultSnapshot) -> BistreResult<()> {
        let _guard = self.lock_state();
        self.write_map(&snapshot.0)
    }

    /// Atomically seals and commits all `(key, secret)` entries in a single vault map write.
    pub fn put_batch(&self, entries: &[(&str, &[u8])]) -> BistreResult<()> {
        if entries.is_empty() {
            return Ok(());
        }
        for (key, _) in entries {
            reject_reserved(key)?;
        }
        let guard = self.lock_state();
        let mut sealed_entries = Vec::with_capacity(entries.len());
        for (key, secret) in entries {
            sealed_entries.push(((*key).to_owned(), seal_entry(&guard, key, secret)?));
        }
        let mut map = self.read_map()?;
        for (key, value) in sealed_entries {
            map.insert(key, value);
        }
        self.write_map(&map)
    }

    /// Lists all non-reserved vault keys matching any prefix in `prefixes`.
    pub fn list_keys_with_prefixes(&self, prefixes: &[&str]) -> BistreResult<Vec<String>> {
        let guard = self.lock_state();
        if let VaultProtection::KeyMismatch { reason } | VaultProtection::Corrupt { reason } =
            &*guard
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                reason.as_deref().unwrap_or("vault_unavailable"),
            ));
        }
        let map = self.read_map()?;
        Ok(map
            .keys()
            .filter(|k| {
                !k.starts_with(RESERVED_PREFIX) && prefixes.iter().any(|p| k.starts_with(p))
            })
            .cloned()
            .collect())
    }
}
