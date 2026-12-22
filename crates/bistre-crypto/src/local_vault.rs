//! Interior-mutable local secret vault state machine (`LocalSecretVault`).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, VaultState, lock_or_recover};
use zeroize::Zeroizing;

use crate::{
    KEY_CHECK_ENTRY, KEY_CHECK_PLAIN, LOCAL_VAULT_FILE, RESERVED_PREFIX, VaultKey, pipe_identity,
    sealed, write_atomic_restricted,
};
#[cfg(windows)]
use crate::{dpapi, dpapi_protect_bytes, dpapi_unprotect_bytes};

/// How [`LocalSecretVault`] protects entries at rest (interior-mutable state machine).
#[derive(Debug)]
pub enum VaultProtection {
    /// Windows DPAPI (`CryptProtectData` `CurrentUser`) per entry with `d1:` entry-name entropy.
    #[cfg(windows)]
    Dpapi,
    /// XChaCha20-Poly1305 per entry under a verified platform-held key (Linux/Android).
    Unlocked(VaultKey),
    /// No key source is currently available (locked keyring, transient Keystore error, or missing
    /// salt): legacy plaintext entries stay readable, sealed entries are unreadable, and writes
    /// fail closed.
    Locked { reason: Option<String> },
    /// Provided key failed to authenticate `KEY_CHECK_ENTRY` (or DPAPI profile migration);
    /// existing vault file is preserved intact until unlocked with the right key or explicitly
    /// archived and reset.
    KeyMismatch { reason: Option<String> },
    /// Vault JSON is malformed or contains an unsupported future versioned prefix (`x2:`, `d2:`).
    /// Existing file is preserved intact until explicitly quarantined and reset.
    Corrupt { reason: Option<String> },
}

impl VaultProtection {
    fn state(&self) -> VaultState {
        match self {
            #[cfg(windows)]
            Self::Dpapi => VaultState::Unlocked,
            Self::Unlocked(_) => VaultState::Unlocked,
            Self::Locked { .. } => VaultState::Locked,
            Self::KeyMismatch { .. } => VaultState::KeyMismatch,
            Self::Corrupt { .. } => VaultState::Corrupt,
        }
    }

    fn detail(&self) -> Option<String> {
        match self {
            #[cfg(windows)]
            Self::Dpapi => None,
            Self::Unlocked(_) => None,
            Self::Locked { reason } | Self::KeyMismatch { reason } | Self::Corrupt { reason } => {
                reason.clone()
            }
        }
    }
}

/// Persistent node-local secret vault inside `<data_dir>` (ADR-0010).
#[derive(Debug)]
pub struct LocalSecretVault {
    vault_path: PathBuf,
    state: Mutex<VaultProtection>,
}

enum MapRead {
    Ok(BTreeMap<String, String>),
    CorruptJson,
    IoErr,
}

impl LocalSecretVault {
    /// Opens the vault in `data_dir`. With `key`, verifies `KEY_CHECK_ENTRY` and encrypts any
    /// legacy plaintext entries in place. Without a key, Windows uses DPAPI and Linux/Android
    /// open in [`VaultState::Locked`].
    ///
    /// Never silently renames a mismatched vault or aborts startup on malformed JSON or future
    /// versioned prefixes (`x2:`, `d2:`); instead transitions into [`VaultState::KeyMismatch`] or
    /// [`VaultState::Corrupt`] while keeping the file intact.
    pub fn open(data_dir: impl AsRef<Path>, key: Option<VaultKey>) -> BistreResult<Self> {
        let protection = match key {
            Some(key) => VaultProtection::Unlocked(key),
            #[cfg(windows)]
            None => VaultProtection::Dpapi,
            #[cfg(not(windows))]
            None => VaultProtection::Locked {
                reason: Some("no_vault_key".to_owned()),
            },
        };
        Self::with_protection(data_dir.as_ref(), protection)
    }

    pub(crate) fn with_protection(dir: &Path, initial: VaultProtection) -> BistreResult<Self> {
        bistre_protocol::ensure_private_dir(dir)
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        pipe_identity::restrict_path_owner_only(dir)
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        let filename = match initial {
            #[cfg(windows)]
            VaultProtection::Dpapi => "bistre_vault.dpapi.json",
            VaultProtection::Unlocked(_)
            | VaultProtection::Locked { .. }
            | VaultProtection::KeyMismatch { .. }
            | VaultProtection::Corrupt { .. } => LOCAL_VAULT_FILE,
        };
        let vault = Self {
            vault_path: dir.join(filename),
            state: Mutex::new(initial),
        };
        vault.initialize_state()?;
        Ok(vault)
    }

    fn initialize_state(&self) -> BistreResult<()> {
        let mut guard = self.lock_state();
        let next = match &*guard {
            VaultProtection::Unlocked(key) => self.evaluate_sealed_key(key)?,
            #[cfg(windows)]
            VaultProtection::Dpapi => self.evaluate_dpapi()?,
            VaultProtection::Locked { .. } => match self.read_map_classified() {
                MapRead::Ok(_) => None,
                MapRead::CorruptJson => Some(VaultProtection::Corrupt {
                    reason: Some("vault_corrupt_json".to_owned()),
                }),
                MapRead::IoErr => {
                    return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
                }
            },
            VaultProtection::KeyMismatch { .. } | VaultProtection::Corrupt { .. } => None,
        };
        if let Some(state) = next {
            *guard = state;
        }
        Ok(())
    }

    /// Evaluates `key` against the vault file on disk. Returns `Some(new_state)` if the vault
    /// must transition to `KeyMismatch` or `Corrupt`, or `None` if `key` is valid and ready.
    fn evaluate_sealed_key(&self, key: &VaultKey) -> BistreResult<Option<VaultProtection>> {
        let mut map = match self.read_map_classified() {
            MapRead::Ok(map) => map,
            MapRead::CorruptJson => {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_corrupt_json".to_owned()),
                }));
            }
            MapRead::IoErr => {
                return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
            }
        };
        if let Some(check) = map.get(KEY_CHECK_ENTRY) {
            if sealed::has_versioned_sealed_prefix(check)
                && !check.starts_with(sealed::SEALED_PREFIX)
            {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_unsupported_version".to_owned()),
                }));
            }
            if sealed::unseal(key, KEY_CHECK_ENTRY, check).is_err() {
                return Ok(Some(VaultProtection::KeyMismatch {
                    reason: Some("vault_key_mismatch".to_owned()),
                }));
            }
        }
        let mut changed = false;
        for (name, value) in &mut map {
            if value.starts_with(sealed::SEALED_PREFIX) {
                continue;
            }
            if sealed::has_versioned_sealed_prefix(value) {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_unsupported_version".to_owned()),
                }));
            }
            if name.starts_with(RESERVED_PREFIX) {
                continue;
            }
            let Ok(plain_bytes) = hex::decode(value.as_str()) else {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_entry_corrupt".to_owned()),
                }));
            };
            let plain = Zeroizing::new(plain_bytes);
            *value = sealed::seal(key, name, &plain)?;
            changed = true;
        }
        if !map.contains_key(KEY_CHECK_ENTRY) {
            map.insert(
                KEY_CHECK_ENTRY.to_owned(),
                sealed::seal(key, KEY_CHECK_ENTRY, KEY_CHECK_PLAIN)?,
            );
            changed = true;
        }
        if changed {
            self.write_map(&map)?;
        }
        Ok(None)
    }

    #[cfg(windows)]
    fn evaluate_dpapi(&self) -> BistreResult<Option<VaultProtection>> {
        let mut map = match self.read_map_classified() {
            MapRead::Ok(map) => map,
            MapRead::CorruptJson => {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_corrupt_json".to_owned()),
                }));
            }
            MapRead::IoErr => {
                return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
            }
        };
        match dpapi::migrate_and_check_dpapi_with(
            &mut map,
            &dpapi_protect_bytes,
            &dpapi_unprotect_bytes,
        )? {
            dpapi::DpapiCheckOutcome::Ready { changed } => {
                if changed {
                    self.write_map(&map)?;
                }
                Ok(None)
            }
            dpapi::DpapiCheckOutcome::KeyMismatch { reason } => {
                Ok(Some(VaultProtection::KeyMismatch {
                    reason: Some(reason.to_owned()),
                }))
            }
            dpapi::DpapiCheckOutcome::Corrupt { reason } => Ok(Some(VaultProtection::Corrupt {
                reason: Some(reason.to_owned()),
            })),
        }
    }

    /// Returns the current [`VaultState`].
    pub fn state(&self) -> VaultState {
        self.lock_state().state()
    }

    /// Returns the current [`VaultState`] and optional diagnostic detail code.
    pub fn state_detail(&self) -> (VaultState, Option<String>) {
        let guard = self.lock_state();
        (guard.state(), guard.detail())
    }

    /// Attempts to unlock a running vault at runtime with `key` without restarting the engine.
    pub fn unlock(&self, key: VaultKey) -> BistreResult<VaultState> {
        let mut guard = self.lock_state();
        if let Some(failed_state) = self.evaluate_sealed_key(&key)? {
            let detail = failed_state
                .detail()
                .unwrap_or_else(|| "vault_unavailable".to_owned());
            *guard = failed_state;
            return Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                detail,
            ));
        }
        *guard = VaultProtection::Unlocked(key);
        Ok(VaultState::Unlocked)
    }

    /// Archives/quarantines the current vault file on disk (requiring explicit user confirmation
    /// at the caller boundary) and initializes a fresh vault under `key` (or DPAPI on Windows).
    pub fn archive_and_reset(&self, key: Option<VaultKey>) -> BistreResult<VaultState> {
        let mut guard = self.lock_state();
        let suffix = match &*guard {
            VaultProtection::KeyMismatch { .. } => "key-mismatch",
            VaultProtection::Corrupt { .. } => "corrupt",
            _ => "archived",
        };
        self.archive_existing_file(suffix)?;
        let next = match key {
            Some(k) => {
                if let Some(failed) = self.evaluate_sealed_key(&k)? {
                    failed
                } else {
                    VaultProtection::Unlocked(k)
                }
            }
            #[cfg(windows)]
            None => {
                if let Some(failed) = self.evaluate_dpapi()? {
                    failed
                } else {
                    VaultProtection::Dpapi
                }
            }
            #[cfg(not(windows))]
            None => VaultProtection::Locked {
                reason: Some("no_vault_key".to_owned()),
            },
        };
        let state = next.state();
        *guard = next;
        Ok(state)
    }

    fn archive_existing_file(&self, label: &str) -> BistreResult<()> {
        if let Err(err) = std::fs::symlink_metadata(&self.vault_path) {
            if err.kind() == std::io::ErrorKind::NotFound {
                return Ok(());
            }
            return Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                "vault_set_aside",
            ));
        }
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_millis());
        let mut aside = self.vault_path.clone().into_os_string();
        aside.push(format!(".{label}-{stamp}"));
        std::fs::rename(&self.vault_path, PathBuf::from(aside)).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, "vault_set_aside")
        })
    }

    fn read_map_classified(&self) -> MapRead {
        let raw = match std::fs::read_to_string(&self.vault_path) {
            Ok(raw) => raw,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                return MapRead::Ok(BTreeMap::new());
            }
            Err(_) => return MapRead::IoErr,
        };
        if raw.trim().is_empty() {
            return MapRead::Ok(BTreeMap::new());
        }
        match serde_json::from_str::<BTreeMap<String, String>>(&raw) {
            Ok(map) => MapRead::Ok(map),
            Err(_) => MapRead::CorruptJson,
        }
    }

    fn read_map(&self) -> BistreResult<BTreeMap<String, String>> {
        match self.read_map_classified() {
            MapRead::Ok(map) => Ok(map),
            MapRead::CorruptJson => Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                "vault_corrupt_json",
            )),
            MapRead::IoErr => Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable)),
        }
    }

    fn write_map(&self, map: &BTreeMap<String, String>) -> BistreResult<()> {
        let encoded = serde_json::to_string_pretty(map)
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        write_atomic_restricted(&self.vault_path, encoded.as_bytes())
    }

    fn lock_state(&self) -> std::sync::MutexGuard<'_, VaultProtection> {
        lock_or_recover(&self.state, "vault")
    }
}

fn reject_reserved(key: &str) -> BistreResult<()> {
    if key.starts_with(RESERVED_PREFIX) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "reserved_vault_key",
        ));
    }
    Ok(())
}

impl LocalSecretVault {
    /// Stores `secret` under `key` using the active platform protection backend.
    /// Fails closed whenever the vault is `Locked`, `KeyMismatch`, or `Corrupt`.
    pub fn put(&self, key: &str, secret: &[u8]) -> BistreResult<()> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        let value = match &*guard {
            #[cfg(windows)]
            VaultProtection::Dpapi => dpapi::protect_entry_with(key, secret, &dpapi_protect_bytes)?,
            VaultProtection::Unlocked(vault_key) => sealed::seal(vault_key, key, secret)?,
            VaultProtection::Locked { reason }
            | VaultProtection::KeyMismatch { reason }
            | VaultProtection::Corrupt { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("no_vault_key"),
                ));
            }
        };
        let mut map = self.read_map()?;
        map.insert(key.to_owned(), value);
        self.write_map(&map)
    }

    /// Reads and unprotects `key` from the local vault.
    pub fn get(&self, key: &str) -> BistreResult<Option<Zeroizing<Vec<u8>>>> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        match &*guard {
            VaultProtection::KeyMismatch { reason } | VaultProtection::Corrupt { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("vault_unavailable"),
                ));
            }
            _ => {}
        }
        let map = self.read_map()?;
        let Some(value) = map.get(key) else {
            return Ok(None);
        };
        let plain = match &*guard {
            #[cfg(windows)]
            VaultProtection::Dpapi => {
                dpapi::unprotect_entry_with(key, value, &dpapi_unprotect_bytes)?
            }
            VaultProtection::Unlocked(vault_key) if value.starts_with(sealed::SEALED_PREFIX) => {
                sealed::unseal(vault_key, key, value)?
            }
            VaultProtection::Unlocked(_) if sealed::has_versioned_sealed_prefix(value) => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    "vault_unsupported_version",
                ));
            }
            VaultProtection::Locked { reason } if sealed::has_versioned_sealed_prefix(value) => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("no_vault_key"),
                ));
            }
            // Legacy plaintext written by an older version (migrated on the next keyed open).
            VaultProtection::Unlocked(_) | VaultProtection::Locked { .. } => Zeroizing::new(
                hex::decode(value)
                    .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
            ),
            VaultProtection::KeyMismatch { .. } | VaultProtection::Corrupt { .. } => {
                return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
            }
        };
        Ok(Some(plain))
    }

    /// Removes `key` from the local vault.
    pub fn delete(&self, key: &str) -> BistreResult<()> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        match &*guard {
            VaultProtection::KeyMismatch { reason } | VaultProtection::Corrupt { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("vault_unavailable"),
                ));
            }
            _ => {}
        }
        let mut map = self.read_map()?;
        if map.remove(key).is_some() {
            self.write_map(&map)?;
        }
        Ok(())
    }

    /// Whether `key` is stored and readable in the local vault.
    /// Returns `Ok(false)` for locked sealed entries and for `KeyMismatch`/`Corrupt` vaults.
    pub fn contains(&self, key: &str) -> BistreResult<bool> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        match &*guard {
            VaultProtection::KeyMismatch { .. } | VaultProtection::Corrupt { .. } => Ok(false),
            VaultProtection::Locked { .. } => {
                let MapRead::Ok(map) = self.read_map_classified() else {
                    return Ok(false);
                };
                Ok(map
                    .get(key)
                    .is_some_and(|v| !sealed::has_versioned_sealed_prefix(v)))
            }
            #[cfg(windows)]
            VaultProtection::Dpapi => {
                let map = self.read_map()?;
                Ok(map.get(key).is_some_and(|v| {
                    is_readable_entry(v, dpapi::DPAPI_PREFIX, dpapi::has_versioned_dpapi_prefix)
                }))
            }
            VaultProtection::Unlocked(_) => {
                let map = self.read_map()?;
                Ok(map.get(key).is_some_and(|v| {
                    is_readable_entry(
                        v,
                        sealed::SEALED_PREFIX,
                        sealed::has_versioned_sealed_prefix,
                    )
                }))
            }
        }
    }
}

fn is_readable_entry(value: &str, current_prefix: &str, has_versioned: fn(&str) -> bool) -> bool {
    value.starts_with(current_prefix) || !has_versioned(value)
}
