//! Interior-mutable local secret vault state machine (`LocalSecretVault`).

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, VaultState, lock_or_recover};
use zeroize::Zeroizing;

#[cfg(windows)]
use crate::{DPAPI_VAULT_FILE, dpapi, dpapi_protect_bytes, dpapi_unprotect_bytes};
use crate::{
    KEY_CHECK_ENTRY, KEY_CHECK_PLAIN, LOCAL_VAULT_FILE, RESERVED_PREFIX, VaultKey, sealed,
    write_atomic_restricted,
};

/// Maximum local vault JSON size (4 MiB) before failing closed as corrupt.
const MAX_VAULT_FILE_BYTES: usize = 4 * 1024 * 1024;
/// Maximum cached decrypted entries kept in memory (zeroized on eviction, write, lock, or drop).
const MAX_VAULT_READ_CACHE_ENTRIES: usize = 64;

#[derive(Default)]
struct VaultReadCache {
    file_stamp: Option<(u64, Option<SystemTime>)>,
    entries: HashMap<String, Option<Zeroizing<Vec<u8>>>>,
    present_keys: Option<HashSet<String>>,
}

impl std::fmt::Debug for VaultReadCache {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultReadCache")
            .field("entries", &self.entries.len())
            .finish_non_exhaustive()
    }
}

impl VaultReadCache {
    fn clear(&mut self) {
        self.file_stamp = None;
        self.entries.clear();
        self.present_keys = None;
    }
}

/// How [`LocalSecretVault`] protects entries at rest (interior-mutable state machine).
#[derive(Debug)]
pub enum VaultProtection {
    /// Windows DPAPI (`CryptProtectData` `CurrentUser`) per entry with `d1:` entry-name entropy.
    #[cfg(windows)]
    Dpapi,
    /// XChaCha20-Poly1305 per entry under a verified platform-held key (Linux/Android).
    Unlocked(VaultKey),
    /// No key source is currently available (locked keyring, transient Keystore error, or missing
    /// salt): reads and writes fail closed until unlocked.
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

    pub(crate) fn ensure_writable(&self) -> BistreResult<()> {
        match self {
            #[cfg(windows)]
            Self::Dpapi => Ok(()),
            Self::Unlocked(_) => Ok(()),
            Self::Locked { reason } => Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                reason.as_deref().unwrap_or("no_vault_key"),
            )),
            Self::KeyMismatch { reason } | Self::Corrupt { reason } => {
                Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("vault_unavailable"),
                ))
            }
        }
    }
}

/// Persistent node-local secret vault inside `<data_dir>` (ADR-0010).
#[derive(Debug)]
pub struct LocalSecretVault {
    vault_path: PathBuf,
    state: Mutex<VaultProtection>,
    read_cache: Mutex<VaultReadCache>,
}

impl Drop for LocalSecretVault {
    fn drop(&mut self) {
        lock_or_recover(&self.read_cache, "vault_cache").clear();
    }
}

enum MapRead {
    Ok(BTreeMap<String, String>),
    CorruptJson,
    IoErr,
}

impl LocalSecretVault {
    /// Opens the vault in `data_dir`. With `key`, verifies `KEY_CHECK_ENTRY` and rejects any
    /// unsealed or unprefixed entries fail-closed as [`VaultState::Corrupt`] (`vault_entry_corrupt`).
    /// Without a key, Windows uses DPAPI and Linux/Android open in [`VaultState::Locked`].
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

    /// Creates a fail-closed locked handle when lazy vault opening hits an unexpected I/O error.
    #[must_use]
    pub fn locked_unavailable(data_dir: impl AsRef<Path>, reason: &str) -> Self {
        Self {
            vault_path: data_dir.as_ref().join(LOCAL_VAULT_FILE),
            state: Mutex::new(VaultProtection::Locked {
                reason: Some(reason.to_owned()),
            }),
            read_cache: Mutex::new(VaultReadCache::default()),
        }
    }

    pub(crate) fn with_protection(dir: &Path, initial: VaultProtection) -> BistreResult<Self> {
        bistre_protocol::ensure_private_dir(dir)
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        let filename = match initial {
            #[cfg(windows)]
            VaultProtection::Dpapi => DPAPI_VAULT_FILE,
            VaultProtection::Unlocked(_)
            | VaultProtection::Locked { .. }
            | VaultProtection::KeyMismatch { .. }
            | VaultProtection::Corrupt { .. } => LOCAL_VAULT_FILE,
        };
        let vault = Self {
            vault_path: dir.join(filename),
            state: Mutex::new(initial),
            read_cache: Mutex::new(VaultReadCache::default()),
        };
        vault.initialize_state()?;
        Ok(vault)
    }

    pub fn clear_read_cache(&self) {
        lock_or_recover(&self.read_cache, "vault_cache").clear();
    }

    fn current_file_stamp(&self) -> Option<(u64, Option<SystemTime>)> {
        let Ok(meta) = std::fs::symlink_metadata(&self.vault_path) else {
            return None;
        };
        let modified = match meta.modified() {
            Ok(t) => Some(t),
            Err(_) => None,
        };
        Some((meta.len(), modified))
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
            match sealed::unseal(key, KEY_CHECK_ENTRY, check) {
                Ok(plain) if plain.as_slice() == KEY_CHECK_PLAIN => {}
                _ => {
                    return Ok(Some(VaultProtection::KeyMismatch {
                        reason: Some("vault_key_mismatch".to_owned()),
                    }));
                }
            }
        }
        for (name, value) in &map {
            if name.starts_with(RESERVED_PREFIX) || value.starts_with(sealed::SEALED_PREFIX) {
                continue;
            }
            if sealed::has_versioned_sealed_prefix(value) {
                return Ok(Some(VaultProtection::Corrupt {
                    reason: Some("vault_unsupported_version".to_owned()),
                }));
            }
            return Ok(Some(VaultProtection::Corrupt {
                reason: Some("vault_entry_corrupt".to_owned()),
            }));
        }
        if !map.contains_key(KEY_CHECK_ENTRY) {
            map.insert(
                KEY_CHECK_ENTRY.to_owned(),
                sealed::seal(key, KEY_CHECK_ENTRY, KEY_CHECK_PLAIN)?,
            );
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
        match dpapi::migrate_check_dpapi_with(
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

    pub fn state(&self) -> VaultState {
        self.lock_state().state()
    }

    pub fn state_detail(&self) -> (VaultState, Option<String>) {
        let guard = self.lock_state();
        (guard.state(), guard.detail())
    }

    /// Attempts to unlock a running vault at runtime with `key` without restarting the engine.
    pub fn unlock(&self, key: VaultKey) -> BistreResult<VaultState> {
        let mut guard = self.lock_state();
        match &*guard {
            #[cfg(windows)]
            VaultProtection::Dpapi => return Ok(VaultState::Unlocked),
            VaultProtection::Unlocked(active_key) => {
                let mut diff = 0_u8;
                for (&a, &b) in active_key.as_bytes().iter().zip(key.as_bytes()) {
                    diff |= a ^ b;
                }
                if diff == 0 {
                    return Ok(VaultState::Unlocked);
                }
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    "vault_key_mismatch",
                ));
            }
            VaultProtection::Locked { .. }
            | VaultProtection::KeyMismatch { .. }
            | VaultProtection::Corrupt { .. } => {}
        }
        if let Some(failed_state) = self.evaluate_sealed_key(&key)? {
            let detail = failed_state
                .detail()
                .unwrap_or_else(|| "vault_unavailable".to_owned());
            *guard = failed_state;
            self.clear_read_cache();
            return Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                detail,
            ));
        }
        *guard = VaultProtection::Unlocked(key);
        self.clear_read_cache();
        Ok(VaultState::Unlocked)
    }

    /// Archives/quarantines the current vault file on disk (requiring explicit user confirmation
    /// at the caller boundary) and initializes a fresh vault under `key` (or DPAPI on Windows).
    pub fn reset_with_archive(&self, key: Option<VaultKey>) -> BistreResult<VaultState> {
        let mut guard = self.lock_state();
        self.clear_read_cache();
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
        let stamp = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_or(0, |d| d.as_millis());
        let mut aside = self.vault_path.clone().into_os_string();
        aside.push(format!(".{label}-{stamp}"));
        std::fs::rename(&self.vault_path, PathBuf::from(aside)).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, "vault_set_aside")
        })
    }

    fn read_map_classified(&self) -> MapRead {
        let raw =
            match bistre_protocol::read_bounded_to_string(&self.vault_path, MAX_VAULT_FILE_BYTES) {
                Ok(raw) => raw,
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                    return MapRead::Ok(BTreeMap::new());
                }
                Err(err) if err.kind() == std::io::ErrorKind::InvalidData => {
                    return MapRead::CorruptJson;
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

    pub(crate) fn read_map(&self) -> BistreResult<BTreeMap<String, String>> {
        match self.read_map_classified() {
            MapRead::Ok(map) => Ok(map),
            MapRead::CorruptJson => Err(BistreError::with_detail(
                DiagnosticKey::CryptoVaultUnavailable,
                "vault_corrupt_json",
            )),
            MapRead::IoErr => Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable)),
        }
    }

    pub(crate) fn write_map(&self, map: &BTreeMap<String, String>) -> BistreResult<()> {
        let encoded = serde_json::to_string(map)
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        self.clear_read_cache();
        write_atomic_restricted(&self.vault_path, encoded.as_bytes())
    }

    pub(crate) fn lock_state(&self) -> std::sync::MutexGuard<'_, VaultProtection> {
        lock_or_recover(&self.state, "vault")
    }
}

pub(crate) fn reject_reserved(key: &str) -> BistreResult<()> {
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
        self.put_batch(&[(key, secret)])
    }

    /// Reads and unprotects `key` from the local vault.
    pub fn get(&self, key: &str) -> BistreResult<Option<Zeroizing<Vec<u8>>>> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        match &*guard {
            VaultProtection::Locked { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("no_vault_key"),
                ));
            }
            VaultProtection::KeyMismatch { reason } | VaultProtection::Corrupt { reason } => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::CryptoVaultUnavailable,
                    reason.as_deref().unwrap_or("vault_unavailable"),
                ));
            }
            #[cfg(windows)]
            VaultProtection::Dpapi => {}
            VaultProtection::Unlocked(_) => {}
        }
        let stamp = self.current_file_stamp();
        if let Some(stamp_val) = stamp {
            let cache = lock_or_recover(&self.read_cache, "vault_cache");
            if cache.file_stamp == Some(stamp_val)
                && let Some(cached) = cache.entries.get(key)
            {
                return Ok(cached.clone());
            }
        }
        let map = self.read_map()?;
        let result = match map.get(key) {
            None => None,
            Some(value) => {
                let plain = match &*guard {
                    #[cfg(windows)]
                    VaultProtection::Dpapi => {
                        dpapi::unprotect_entry_with(key, value, &dpapi_unprotect_bytes)?
                    }
                    VaultProtection::Unlocked(vault_key)
                        if value.starts_with(sealed::SEALED_PREFIX) =>
                    {
                        sealed::unseal(vault_key, key, value)?
                    }
                    VaultProtection::Unlocked(_) if sealed::has_versioned_sealed_prefix(value) => {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::CryptoVaultUnavailable,
                            "vault_unsupported_version",
                        ));
                    }
                    VaultProtection::Unlocked(_) => {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::CryptoVaultUnavailable,
                            "vault_entry_corrupt",
                        ));
                    }
                    VaultProtection::Locked { .. }
                    | VaultProtection::KeyMismatch { .. }
                    | VaultProtection::Corrupt { .. } => {
                        return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
                    }
                };
                Some(plain)
            }
        };
        if let (Some(before), Some(after)) = (stamp, self.current_file_stamp())
            && before == after
        {
            let mut cache = lock_or_recover(&self.read_cache, "vault_cache");
            if cache.file_stamp != Some(after) {
                cache.entries.clear();
                cache.file_stamp = Some(after);
            }
            if cache.entries.len() >= MAX_VAULT_READ_CACHE_ENTRIES
                && !cache.entries.contains_key(key)
            {
                cache.entries.clear();
            }
            cache.entries.insert(key.to_owned(), result.clone());
        }
        Ok(result)
    }

    /// Removes `key` from the local vault.
    /// Fails closed whenever the vault is `Locked`, `KeyMismatch`, or `Corrupt`.
    pub fn delete(&self, key: &str) -> BistreResult<()> {
        reject_reserved(key)?;
        let guard = self.lock_state();
        guard.ensure_writable()?;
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
        let prefix = match &*guard {
            VaultProtection::KeyMismatch { .. }
            | VaultProtection::Corrupt { .. }
            | VaultProtection::Locked { .. } => return Ok(false),
            #[cfg(windows)]
            VaultProtection::Dpapi => dpapi::DPAPI_PREFIX,
            VaultProtection::Unlocked(_) => sealed::SEALED_PREFIX,
        };
        let stamp = self.current_file_stamp();
        {
            let cache = lock_or_recover(&self.read_cache, "vault_cache");
            if cache.file_stamp == stamp
                && let Some(keys) = cache.present_keys.as_ref()
            {
                return Ok(keys.contains(key));
            }
        }
        let map = self.read_map()?;
        let keys: HashSet<String> = map
            .into_iter()
            .filter_map(|(k, v)| v.starts_with(prefix).then_some(k))
            .collect();
        let found = keys.contains(key);
        let mut cache = lock_or_recover(&self.read_cache, "vault_cache");
        if cache.file_stamp != stamp {
            cache.entries.clear();
            cache.file_stamp = stamp;
        }
        cache.present_keys = Some(keys);
        Ok(found)
    }
}
