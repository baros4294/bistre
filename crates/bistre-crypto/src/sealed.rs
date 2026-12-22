//! Envelope encryption for the Linux/Android secret vault (ADR-0010).
//!
//! Each vault entry is sealed with XChaCha20-Poly1305 under a 32-byte [`VaultKey`], using a
//! fresh random 24-byte nonce and the entry's name as associated data, so a ciphertext cannot be
//! moved to another entry. The key itself never touches the vault file: it comes from the Android
//! Keystore (a Keystore-wrapped data key), the Linux Secret Service, or an Argon2id derivation of
//! `BISTRE_VAULT_PASSPHRASE` with a per-data-directory salt ([`passphrase_vault_key`]).

use core::fmt;
use std::path::Path;

use argon2::{Algorithm, Argon2, Params, Version};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

/// Prefix marking a sealed (encrypted) vault entry; entries without it are legacy plaintext.
pub const SEALED_PREFIX: &str = "x1:";

/// Length of a vault data key in bytes.
pub const VAULT_KEY_LEN: usize = 32;

/// Pinned Argon2id v1 memory cost in KiB (19 MiB, matches `argon2 0.6` defaults).
pub const ARGON2_V1_M_COST: u32 = 19_456;
/// Pinned Argon2id v1 time cost (iterations).
pub const ARGON2_V1_T_COST: u32 = 2;
/// Pinned Argon2id v1 parallelism (lanes).
pub const ARGON2_V1_P_COST: u32 = 1;

const MAX_ARGON2_M_COST: u32 = 1_048_576; // 1 GiB upper bound to prevent DoS
const MIN_ARGON2_M_COST: u32 = 8;
const MAX_ARGON2_T_COST: u32 = 64;
const MAX_ARGON2_P_COST: u32 = 16;

const NONCE_LEN: usize = 24;
const SALT_LEN: usize = 16;
const SALT_HEADER_V1_PREFIX: &str = "v1:argon2id:";

/// Salt file kept beside the vault for passphrase-derived keys (not secret, `0600`).
pub const PASSPHRASE_SALT_FILE: &str = "bistre_vault.salt";

/// Explicit Argon2id KDF parameters (`Version::V0x13`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Argon2Params {
    pub m_cost: u32,
    pub t_cost: u32,
    pub p_cost: u32,
}

impl Argon2Params {
    /// Pinned v1 Argon2id parameters (`m=19456`, `t=2`, `p=1`, `Version::V0x13`).
    #[must_use]
    pub const fn v1() -> Self {
        Self {
            m_cost: ARGON2_V1_M_COST,
            t_cost: ARGON2_V1_T_COST,
            p_cost: ARGON2_V1_P_COST,
        }
    }

    /// Validates that parameter costs are within safe bounds.
    pub const fn validate(self) -> bool {
        self.m_cost >= MIN_ARGON2_M_COST
            && self.m_cost <= MAX_ARGON2_M_COST
            && self.t_cost >= 1
            && self.t_cost <= MAX_ARGON2_T_COST
            && self.p_cost >= 1
            && self.p_cost <= MAX_ARGON2_P_COST
    }

    /// Derives a 32-byte key from `passphrase` and `salt` using pinned Argon2id `V0x13`.
    pub fn derive_key(self, passphrase: &[u8], salt: &[u8]) -> BistreResult<VaultKey> {
        if !self.validate() {
            return Err(vault_err("vault_kdf_params_invalid"));
        }
        let params = Params::new(self.m_cost, self.t_cost, self.p_cost, Some(VAULT_KEY_LEN))
            .map_err(|_| vault_err("vault_kdf_params_invalid"))?;
        let mut out = Zeroizing::new([0_u8; VAULT_KEY_LEN]);
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
            .hash_password_into(passphrase, salt, out.as_mut_slice())
            .map_err(|_| vault_err("vault_passphrase_kdf"))?;
        Ok(VaultKey(out))
    }
}

/// Returns `true` when `value` carries any versioned sealed prefix matching `x<digits>:`.
pub fn has_versioned_sealed_prefix(value: &str) -> bool {
    let Some(rest) = value.strip_prefix('x') else {
        return false;
    };
    let Some((digits, _)) = rest.split_once(':') else {
        return false;
    };
    !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
}

fn vault_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, detail)
}

/// 32-byte vault data key, zeroized on drop and never printed.
pub struct VaultKey(Zeroizing<[u8; VAULT_KEY_LEN]>);

impl fmt::Debug for VaultKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("VaultKey(..)")
    }
}

impl VaultKey {
    /// Generates a fresh random key from the OS CSPRNG.
    pub fn generate() -> BistreResult<Self> {
        let mut bytes = Zeroizing::new([0_u8; VAULT_KEY_LEN]);
        getrandom::fill(bytes.as_mut_slice()).map_err(|_| vault_err("rng_unavailable"))?;
        Ok(Self(bytes))
    }

    /// Wraps exactly [`VAULT_KEY_LEN`] key bytes handed over by a platform key store.
    pub fn from_slice(bytes: &[u8]) -> BistreResult<Self> {
        let array: [u8; VAULT_KEY_LEN] = bytes
            .try_into()
            .map_err(|_| vault_err("vault_key_length"))?;
        Ok(Self(Zeroizing::new(array)))
    }

    /// Raw key bytes, for handing to a platform key store only.
    pub fn as_bytes(&self) -> &[u8; VAULT_KEY_LEN] {
        &self.0
    }

    fn cipher(&self) -> BistreResult<XChaCha20Poly1305> {
        XChaCha20Poly1305::new_from_slice(self.0.as_slice())
            .map_err(|_| vault_err("vault_key_length"))
    }
}

/// Seals `plain` for the vault entry `name` into a `x1:<hex(nonce || ciphertext)>` string.
pub fn seal(key: &VaultKey, name: &str, plain: &[u8]) -> BistreResult<String> {
    let mut nonce = [0_u8; NONCE_LEN];
    getrandom::fill(&mut nonce).map_err(|_| vault_err("rng_unavailable"))?;
    let sealed = key
        .cipher()?
        .encrypt(
            &XNonce::from(nonce),
            Payload {
                msg: plain,
                aad: name.as_bytes(),
            },
        )
        .map_err(|_| vault_err("vault_seal_failed"))?;
    let mut blob = Vec::with_capacity(NONCE_LEN + sealed.len());
    blob.extend_from_slice(&nonce);
    blob.extend_from_slice(&sealed);
    Ok(format!("{SEALED_PREFIX}{}", hex::encode(blob)))
}

/// Opens a value produced by [`seal`] for the same entry `name`; a wrong key, a tampered value,
/// or a value moved from another entry fails authentication.
pub fn unseal(key: &VaultKey, name: &str, value: &str) -> BistreResult<Zeroizing<Vec<u8>>> {
    let hex_blob = value
        .strip_prefix(SEALED_PREFIX)
        .ok_or_else(|| vault_err("vault_entry_not_sealed"))?;
    let blob = hex::decode(hex_blob).map_err(|_| vault_err("vault_entry_corrupt"))?;
    if blob.len() < NONCE_LEN {
        return Err(vault_err("vault_entry_corrupt"));
    }
    let (nonce, sealed) = blob.split_at(NONCE_LEN);
    let nonce: [u8; NONCE_LEN] = nonce
        .try_into()
        .map_err(|_| vault_err("vault_entry_corrupt"))?;
    let plain = key
        .cipher()?
        .decrypt(
            &XNonce::from(nonce),
            Payload {
                msg: sealed,
                aad: name.as_bytes(),
            },
        )
        .map_err(|_| vault_err("vault_key_mismatch"))?;
    Ok(Zeroizing::new(plain))
}

/// Derives the vault key from a passphrase with pinned Argon2id (`Version::V0x13`) and the data
/// directory's salt file (`bistre_vault.salt`), storing explicit KDF parameters in a versioned
/// header on first creation. Refuses to mint a new salt if `bistre_vault.local.json` already
/// exists on disk.
pub fn passphrase_vault_key(data_dir: &Path, passphrase: &[u8]) -> BistreResult<VaultKey> {
    if passphrase.is_empty() {
        return Err(vault_err("vault_passphrase_empty"));
    }
    let (params, salt) = load_or_create_salt(data_dir)?;
    params.derive_key(passphrase, &salt)
}

fn parse_kdf_kv(token: &str, expected_key: &str) -> BistreResult<u32> {
    let (k, v) = token
        .split_once('=')
        .ok_or_else(|| vault_err("vault_salt_corrupt"))?;
    if k != expected_key {
        return Err(vault_err("vault_salt_corrupt"));
    }
    v.parse::<u32>()
        .map_err(|_| vault_err("vault_salt_corrupt"))
}

/// Parses either a versioned `v1:argon2id:m=<m>,t=<t>,p=<p>:<hex_salt>` file or a legacy
/// 16-byte hex salt file (defaulting to pinned v1 Argon2id parameters).
pub fn parse_salt_file(raw: &str) -> BistreResult<(Argon2Params, [u8; SALT_LEN])> {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix(SALT_HEADER_V1_PREFIX) {
        let (param_str, hex_salt) = rest
            .split_once(':')
            .ok_or_else(|| vault_err("vault_salt_corrupt"))?;
        let mut parts = param_str.split(',');
        let m_cost = parse_kdf_kv(
            parts
                .next()
                .ok_or_else(|| vault_err("vault_salt_corrupt"))?,
            "m",
        )?;
        let t_cost = parse_kdf_kv(
            parts
                .next()
                .ok_or_else(|| vault_err("vault_salt_corrupt"))?,
            "t",
        )?;
        let p_cost = parse_kdf_kv(
            parts
                .next()
                .ok_or_else(|| vault_err("vault_salt_corrupt"))?,
            "p",
        )?;
        if parts.next().is_some() {
            return Err(vault_err("vault_salt_corrupt"));
        }
        let params = Argon2Params {
            m_cost,
            t_cost,
            p_cost,
        };
        if !params.validate() {
            return Err(vault_err("vault_salt_corrupt"));
        }
        let salt: [u8; SALT_LEN] = hex::decode(hex_salt)
            .map_err(|_| vault_err("vault_salt_corrupt"))?
            .try_into()
            .map_err(|_| vault_err("vault_salt_corrupt"))?;
        return Ok((params, salt));
    }
    let bytes = hex::decode(trimmed).map_err(|_| vault_err("vault_salt_corrupt"))?;
    let salt: [u8; SALT_LEN] = bytes
        .try_into()
        .map_err(|_| vault_err("vault_salt_corrupt"))?;
    Ok((Argon2Params::v1(), salt))
}

fn format_salt_file(params: Argon2Params, salt: &[u8; SALT_LEN]) -> String {
    format!(
        "{SALT_HEADER_V1_PREFIX}m={},t={},p={}:{}",
        params.m_cost,
        params.t_cost,
        params.p_cost,
        hex::encode(salt),
    )
}

fn load_or_create_salt(data_dir: &Path) -> BistreResult<(Argon2Params, [u8; SALT_LEN])> {
    let path = data_dir.join(PASSPHRASE_SALT_FILE);
    match std::fs::read_to_string(&path) {
        Ok(raw) => parse_salt_file(&raw),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            if crate::local_vault_exists(data_dir) {
                return Err(vault_err("vault_salt_missing"));
            }
            let mut salt = [0_u8; SALT_LEN];
            getrandom::fill(&mut salt).map_err(|_| vault_err("rng_unavailable"))?;
            let params = Argon2Params::v1();
            let encoded = format_salt_file(params, &salt);
            crate::write_atomic_restricted(&path, encoded.as_bytes())?;
            Ok((params, salt))
        }
        Err(_) => Err(vault_err("vault_salt_unreadable")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seal_round_trips_and_binds_the_entry_name() -> Result<(), Box<dyn std::error::Error>> {
        let key = VaultKey::generate()?;
        let sealed = seal(&key, "provider:openai", b"sk-secret")?;
        assert!(sealed.starts_with(SEALED_PREFIX));
        assert!(!sealed.contains(&hex::encode(b"sk-secret")));
        let opened = unseal(&key, "provider:openai", &sealed)?;
        assert_eq!(opened.as_slice(), b"sk-secret".as_slice());
        // Moving the ciphertext to another entry or using another key fails.
        assert!(unseal(&key, "provider:anthropic", &sealed).is_err());
        let other = VaultKey::generate()?;
        assert!(unseal(&other, "provider:openai", &sealed).is_err());
        Ok(())
    }

    #[test]
    fn passphrase_keys_are_stable_per_salt_and_differ_by_passphrase()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let a = passphrase_vault_key(dir.path(), b"correct horse");
        let b = passphrase_vault_key(dir.path(), b"correct horse");
        let c = passphrase_vault_key(dir.path(), b"wrong horse");
        assert!(a.is_ok() && b.is_ok() && c.is_ok());
        if let (Ok(a), Ok(b), Ok(c)) = (a, b, c) {
            assert_eq!(a.as_bytes(), b.as_bytes());
            assert_ne!(a.as_bytes(), c.as_bytes());
        }
        assert!(passphrase_vault_key(dir.path(), b"").is_err());
        assert!(VaultKey::from_slice(&[0_u8; 31]).is_err());
        Ok(())
    }

    #[test]
    fn failed_vault_rename_cleans_up_temp_file_and_acl_helper_succeeds()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let blocking_dir = dir.path().join("blocked_vault.json");
        std::fs::create_dir_all(&blocking_dir)?;
        bistre_protocol::atomic_write_bytes(&blocking_dir.join("keep"), b"x")?;

        let res = crate::write_atomic_restricted(&blocking_dir, b"{}");
        assert!(res.is_err());
        let leftovers: Vec<_> = std::fs::read_dir(dir.path())?
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(
            leftovers.is_empty(),
            "A-143: temp file must not be stranded"
        );

        let ok_file = dir.path().join("private.dat");
        crate::write_atomic_restricted(&ok_file, b"ok")?;
        crate::pipe_identity::restrict_path_owner_only(&ok_file)?;
        assert_eq!(std::fs::read(&ok_file)?, b"ok");
        Ok(())
    }

    #[test]
    fn keyless_vault_reads_legacy_entries_but_never_writes_plaintext()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let legacy = format!("{{\"provider:openai\": \"{}\"}}", hex::encode(b"sk-legacy"));
        assert!(
            bistre_protocol::atomic_io::atomic_write_bytes(
                &dir.path().join("bistre_vault.local.json"),
                legacy.as_bytes()
            )
            .is_ok()
        );
        let vault = crate::LocalSecretVault::with_protection(
            dir.path(),
            crate::VaultProtection::Locked {
                reason: Some("no_vault_key".to_owned()),
            },
        )?;
        let got = vault.get("provider:openai")?;
        assert_eq!(
            got.as_deref().map(Vec::as_slice),
            Some(b"sk-legacy".as_slice())
        );
        assert!(vault.contains("provider:openai")?);
        let refused = vault.put("provider:anthropic", b"sk-new");
        assert!(refused.is_err_and(|e| e.detail_code.as_deref() == Some("no_vault_key")));
        assert!(vault.delete("provider:openai").is_ok());
        Ok(())
    }

    #[test]
    fn pinned_v1_argon2_matches_default_and_salt_file_supports_versioned_and_legacy()
    -> Result<(), Box<dyn std::error::Error>> {
        let mut salt = [0_u8; SALT_LEN];
        getrandom::fill(&mut salt).map_err(|e| e.to_string())?;
        let pinned = Argon2Params::v1().derive_key(b"passphrase", &salt)?;
        let mut default_out = Zeroizing::new([0_u8; VAULT_KEY_LEN]);
        Argon2::default()
            .hash_password_into(b"passphrase", &salt, default_out.as_mut_slice())
            .map_err(|e| e.to_string())?;
        assert_eq!(pinned.as_bytes(), default_out.as_slice());

        // Exercise every bound check in Argon2Params::validate.
        assert!(Argon2Params::v1().validate());
        for bad in [
            Argon2Params {
                m_cost: MIN_ARGON2_M_COST - 1,
                ..Argon2Params::v1()
            },
            Argon2Params {
                m_cost: MAX_ARGON2_M_COST + 1,
                ..Argon2Params::v1()
            },
            Argon2Params {
                t_cost: 0,
                ..Argon2Params::v1()
            },
            Argon2Params {
                t_cost: MAX_ARGON2_T_COST + 1,
                ..Argon2Params::v1()
            },
            Argon2Params {
                p_cost: 0,
                ..Argon2Params::v1()
            },
            Argon2Params {
                p_cost: MAX_ARGON2_P_COST + 1,
                ..Argon2Params::v1()
            },
        ] {
            assert!(!bad.validate(), "expected invalid params: {bad:?}");
        }

        let legacy_hex = hex::encode(salt);
        let (legacy_params, legacy_salt) = parse_salt_file(&legacy_hex)?;
        assert_eq!(legacy_params, Argon2Params::v1());
        assert_eq!(legacy_salt, salt);

        let versioned = format_salt_file(Argon2Params::v1(), &salt);
        assert!(versioned.starts_with("v1:argon2id:m=19456,t=2,p=1:"));
        let (parsed_params, parsed_salt) = parse_salt_file(&versioned)?;
        assert_eq!(parsed_params, Argon2Params::v1());
        assert_eq!(parsed_salt, salt);

        assert!(has_versioned_sealed_prefix("x1:abcd"));
        assert!(has_versioned_sealed_prefix("x2:abcd"));
        assert!(has_versioned_sealed_prefix("x12:abcd"));
        assert!(!has_versioned_sealed_prefix("x:abcd"));
        assert!(!has_versioned_sealed_prefix("deadbeef"));
        Ok(())
    }

    #[test]
    fn missing_salt_refuses_to_mint_when_vault_already_exists()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        bistre_protocol::atomic_io::atomic_write_bytes(
            &dir.path().join(crate::LOCAL_VAULT_FILE),
            b"{}",
        )?;
        let err = passphrase_vault_key(dir.path(), b"correct horse")
            .err()
            .ok_or("missing salt with existing vault must fail closed")?;
        assert_eq!(err.detail_code.as_deref(), Some("vault_salt_missing"));
        assert!(std::fs::symlink_metadata(dir.path().join(PASSPHRASE_SALT_FILE)).is_err());
        Ok(())
    }
}
