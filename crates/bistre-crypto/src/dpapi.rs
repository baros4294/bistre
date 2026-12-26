//! Windows DPAPI (`CryptProtectData` / `CryptUnprotectData`) protection with versioned `d1:`
//! entry-name `pOptionalEntropy`, `KEY_CHECK_ENTRY` verification, and fail-closed rejection of
//! unprefixed or unsupported version entries (ADR-0010).

#[cfg(any(windows, test))]
use std::collections::BTreeMap;

#[cfg(any(windows, test))]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
#[cfg(any(windows, test))]
use zeroize::Zeroizing;

#[cfg(any(windows, test))]
use crate::{KEY_CHECK_ENTRY, KEY_CHECK_PLAIN, RESERVED_PREFIX};

/// Prefix marking a DPAPI entry bound to its entry name via `pOptionalEntropy`.
pub const DPAPI_PREFIX: &str = "d1:";

/// Returns `true` when `value` carries any versioned DPAPI prefix matching `d<digits>:`.
pub fn has_versioned_dpapi_prefix(value: &str) -> bool {
    let Some(rest) = value.strip_prefix('d') else {
        return false;
    };
    let Some((digits, _)) = rest.split_once(':') else {
        return false;
    };
    !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
}

/// Outcome of validating a DPAPI vault map on open.
#[cfg(any(windows, test))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum DpapiCheckOutcome {
    /// Vault is healthy; `changed` indicates whether `KEY_CHECK_ENTRY` was initialized and must be persisted.
    Ready { changed: bool },
    /// Existing DPAPI entries could not be unprotected (e.g. Windows user profile migration).
    KeyMismatch { reason: &'static str },
    /// Vault contains an unsupported future `d<N>:` prefix or malformed hex ciphertext.
    Corrupt { reason: &'static str },
}

#[cfg(any(windows, test))]
fn unprotect_entry<U>(value: &str, name: &str, unprotect: &U) -> BistreResult<Zeroizing<Vec<u8>>>
where
    U: Fn(&[u8], Option<&[u8]>) -> BistreResult<Zeroizing<Vec<u8>>>,
{
    if let Some(hex_blob) = value.strip_prefix(DPAPI_PREFIX) {
        let bytes = hex::decode(hex_blob).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::CryptoVaultUnavailable, "vault_entry_corrupt")
        })?;
        return unprotect(&bytes, Some(name.as_bytes()));
    }
    if has_versioned_dpapi_prefix(value) {
        return Err(BistreError::with_detail(
            DiagnosticKey::CryptoVaultUnavailable,
            "vault_unsupported_version",
        ));
    }
    Err(BistreError::with_detail(
        DiagnosticKey::CryptoVaultUnavailable,
        "vault_entry_corrupt",
    ))
}

/// Protects a single DPAPI entry using `DPAPI_PREFIX` (`d1:`) and `name.as_bytes()` as
/// `pOptionalEntropy`.
#[cfg(any(windows, test))]
pub(crate) fn protect_entry_with<P>(name: &str, plain: &[u8], protect: &P) -> BistreResult<String>
where
    P: Fn(&[u8], Option<&[u8]>) -> BistreResult<Vec<u8>>,
{
    let cipher = protect(plain, Some(name.as_bytes()))?;
    Ok(format!("{DPAPI_PREFIX}{}", hex::encode(cipher)))
}

/// Unprotects a single `d1:` DPAPI entry using entry-name `pOptionalEntropy`. Rejects
/// unsupported `d<N>:` prefixes with `vault_unsupported_version` and unprefixed or malformed
/// entries with `vault_entry_corrupt`.
#[cfg(any(windows, test))]
pub(crate) fn unprotect_entry_with<U>(
    name: &str,
    value: &str,
    unprotect: &U,
) -> BistreResult<Zeroizing<Vec<u8>>>
where
    U: Fn(&[u8], Option<&[u8]>) -> BistreResult<Zeroizing<Vec<u8>>>,
{
    unprotect_entry(value, name, unprotect)
}

/// Verifies `KEY_CHECK_ENTRY`, rejects non-`d1:` entries fail-closed (`vault_unsupported_version`
/// for future `d<N>:` prefixes or `vault_entry_corrupt` for unprefixed entries), and writes
/// `KEY_CHECK_ENTRY` when missing.
#[cfg(any(windows, test))]
pub(crate) fn migrate_check_dpapi_with<P, U>(
    map: &mut BTreeMap<String, String>,
    protect: &P,
    unprotect: &U,
) -> BistreResult<DpapiCheckOutcome>
where
    P: Fn(&[u8], Option<&[u8]>) -> BistreResult<Vec<u8>>,
    U: Fn(&[u8], Option<&[u8]>) -> BistreResult<Zeroizing<Vec<u8>>>,
{
    if let Some(check) = map.get(KEY_CHECK_ENTRY) {
        if has_versioned_dpapi_prefix(check) && !check.starts_with(DPAPI_PREFIX) {
            return Ok(DpapiCheckOutcome::Corrupt {
                reason: "vault_unsupported_version",
            });
        }
        match unprotect_entry(check, KEY_CHECK_ENTRY, unprotect) {
            Ok(plain) if plain.as_slice() == KEY_CHECK_PLAIN => {}
            Ok(_) | Err(_) => {
                return Ok(DpapiCheckOutcome::KeyMismatch {
                    reason: "dpapi_key_mismatch",
                });
            }
        }
    }

    for (name, value) in map.iter() {
        if name.starts_with(RESERVED_PREFIX) || value.starts_with(DPAPI_PREFIX) {
            continue;
        }
        if has_versioned_dpapi_prefix(value) {
            return Ok(DpapiCheckOutcome::Corrupt {
                reason: "vault_unsupported_version",
            });
        }
        return Ok(DpapiCheckOutcome::Corrupt {
            reason: "vault_entry_corrupt",
        });
    }

    let mut changed = false;
    if !map.contains_key(KEY_CHECK_ENTRY) {
        map.insert(
            KEY_CHECK_ENTRY.to_owned(),
            protect_entry_with(KEY_CHECK_ENTRY, KEY_CHECK_PLAIN, protect)?,
        );
        changed = true;
    }

    Ok(DpapiCheckOutcome::Ready { changed })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mock_protect(profile: u8, plain: &[u8], entropy: Option<&[u8]>) -> BistreResult<Vec<u8>> {
        let ent = entropy.unwrap_or(&[]);
        let ent_len = u16::try_from(ent.len())
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        let mut out = Vec::with_capacity(1 + 2 + ent.len() + plain.len());
        out.push(profile);
        out.extend_from_slice(&ent_len.to_le_bytes());
        out.extend_from_slice(ent);
        out.extend_from_slice(plain);
        Ok(out)
    }

    fn mock_unprotect(
        profile: u8,
        cipher: &[u8],
        entropy: Option<&[u8]>,
    ) -> BistreResult<Zeroizing<Vec<u8>>> {
        let ent = entropy.unwrap_or(&[]);
        let Some(&stored_profile) = cipher.first() else {
            return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
        };
        if stored_profile != profile {
            return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
        }
        let len_bytes: [u8; 2] = cipher
            .get(1..3)
            .ok_or_else(|| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?
            .try_into()
            .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        let ent_len = usize::from(u16::from_le_bytes(len_bytes));
        let stored_ent = cipher
            .get(3..3 + ent_len)
            .ok_or_else(|| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        if stored_ent != ent {
            return Err(BistreError::new(DiagnosticKey::CryptoVaultUnavailable));
        }
        let plain = cipher
            .get(3 + ent_len..)
            .ok_or_else(|| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?;
        Ok(Zeroizing::new(plain.to_vec()))
    }

    #[test]
    fn dpapi_validates_d1_binds_entry_entropy() -> Result<(), Box<dyn std::error::Error>> {
        let protected = protect_entry_with("provider:openai", b"sk-win-v2", &|p, e| {
            mock_protect(1, p, e)
        })?;
        let mut map = BTreeMap::from([("provider:openai".to_owned(), protected)]);

        let outcome =
            migrate_check_dpapi_with(&mut map, &|p, e| mock_protect(1, p, e), &|c, e| {
                mock_unprotect(1, c, e)
            })?;
        assert_eq!(outcome, DpapiCheckOutcome::Ready { changed: true });

        let entry = map.get("provider:openai").ok_or("d1 entry must exist")?;
        assert!(entry.starts_with(DPAPI_PREFIX));
        let check = map
            .get(KEY_CHECK_ENTRY)
            .ok_or("check entry must be written")?;
        assert!(check.starts_with(DPAPI_PREFIX));

        // Reading with matching entry name succeeds; moving ciphertext to another name fails.
        let got = unprotect_entry_with("provider:openai", entry, &|c, e| mock_unprotect(1, c, e))?;
        assert_eq!(got.as_slice(), b"sk-win-v2");
        assert!(
            unprotect_entry_with("provider:other", entry, &|c, e| mock_unprotect(1, c, e)).is_err()
        );

        // Unprefixed legacy entries are rejected as corrupt.
        let mut unprefixed =
            BTreeMap::from([("provider:legacy".to_owned(), "deadbeef".to_owned())]);
        let bad =
            migrate_check_dpapi_with(&mut unprefixed, &|p, e| mock_protect(1, p, e), &|c, e| {
                mock_unprotect(1, c, e)
            })?;
        assert_eq!(
            bad,
            DpapiCheckOutcome::Corrupt {
                reason: "vault_entry_corrupt"
            }
        );

        // Re-running on an initialized map with both KEY_CHECK_ENTRY and a d1: entry is a no-op.
        let noop = migrate_check_dpapi_with(&mut map, &|p, e| mock_protect(1, p, e), &|c, e| {
            mock_unprotect(1, c, e)
        })?;
        assert_eq!(noop, DpapiCheckOutcome::Ready { changed: false });

        // Check entry that unprotects cleanly but yields wrong plaintext must still report KeyMismatch.
        let mut wrong_check_map = BTreeMap::from([(
            KEY_CHECK_ENTRY.to_owned(),
            protect_entry_with(KEY_CHECK_ENTRY, b"wrong-sentinel", &|p, e| {
                mock_protect(1, p, e)
            })?,
        )]);
        let wrong_check = migrate_check_dpapi_with(
            &mut wrong_check_map,
            &|p, e| mock_protect(1, p, e),
            &|c, e| mock_unprotect(1, c, e),
        )?;
        assert_eq!(
            wrong_check,
            DpapiCheckOutcome::KeyMismatch {
                reason: "dpapi_key_mismatch"
            }
        );

        // Simulated Windows profile migration (profile 2 cannot unprotect profile 1's check entry).
        let mismatch =
            migrate_check_dpapi_with(&mut map, &|p, e| mock_protect(2, p, e), &|c, e| {
                mock_unprotect(2, c, e)
            })?;
        assert_eq!(
            mismatch,
            DpapiCheckOutcome::KeyMismatch {
                reason: "dpapi_key_mismatch"
            }
        );
        Ok(())
    }

    #[test]
    fn dpapi_detects_unknown_future_version_prefix() -> Result<(), Box<dyn std::error::Error>> {
        assert!(has_versioned_dpapi_prefix("d1:aabb"));
        assert!(has_versioned_dpapi_prefix("d2:aabb"));
        assert!(!has_versioned_dpapi_prefix("d:aabb"));
        assert!(!has_versioned_dpapi_prefix("d1a:aabb"));
        assert!(!has_versioned_dpapi_prefix("deadbeef"));

        let mut map = BTreeMap::from([("provider:future".to_owned(), "d2:001122".to_owned())]);
        let outcome =
            migrate_check_dpapi_with(&mut map, &|p, e| mock_protect(1, p, e), &|c, e| {
                mock_unprotect(1, c, e)
            })?;
        assert_eq!(
            outcome,
            DpapiCheckOutcome::Corrupt {
                reason: "vault_unsupported_version"
            }
        );
        Ok(())
    }
}
