//! Authenticated client-side encryption for cross-device snapshot sync archives and HMAC-SHA256
//! signing helpers (used for AWS Signature Version 4).
//!
//! Wire format for encrypted snapshots:
//! - v1 (54-byte AAD header, pinned Argon2id v1 `m=19456,t=2,p=1`):
//!   `MAGIC ("BISTRE-SYNC\0", 12) || VERSION=1 (u16 LE) || SALT (16) || NONCE (24) || CIPHERTEXT`
//! - v2 (66-byte AAD header, explicit KDF params authenticated in AAD):
//!   `MAGIC ("BISTRE-SYNC\0", 12) || VERSION=2 (u16 LE) || M_COST (u32 LE) || T_COST (u32 LE) || P_COST (u32 LE) || SALT (16) || NONCE (24) || CIPHERTEXT`
//!
//! The entire header is bound as XChaCha20-Poly1305 associated data (AAD), so any modification to
//! the magic, version, KDF parameters, salt, or nonce fails decryption before any plaintext is emitted.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305, XNonce};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::sealed::{Argon2Params, VaultKey};

/// Magic prefix identifying an encrypted Bistre snapshot archive.
pub const SNAPSHOT_MAGIC: &[u8; 12] = b"BISTRE-SYNC\0";
/// Legacy encrypted snapshot envelope format version (pinned Argon2id v1 parameters).
pub const SNAPSHOT_ENVELOPE_VERSION_V1: u16 = 1;
/// Current encrypted snapshot envelope format version (explicit KDF parameters in AAD).
pub const SNAPSHOT_ENVELOPE_VERSION: u16 = 2;
/// Maximum encrypted or plaintext snapshot payload size accepted (`256 MiB`).
pub const MAX_SNAPSHOT_CIPHER_BYTES: usize = 256 * 1024 * 1024;

const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 24;
const HEADER_LEN_V1: usize = 12 + 2 + SALT_LEN + NONCE_LEN;
const HEADER_LEN_V2: usize = 12 + 2 + 4 + 4 + 4 + SALT_LEN + NONCE_LEN;
const POLY1305_TAG_LEN: usize = 16;
const MAX_ENVELOPE_BYTES: usize = MAX_SNAPSHOT_CIPHER_BYTES + HEADER_LEN_V2 + POLY1305_TAG_LEN;

fn sync_crypto_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::SyncFailed, detail)
}

fn check_max_len(len: usize, max_bytes: usize) -> BistreResult<()> {
    if len > max_bytes {
        return Err(sync_crypto_err("sync_snapshot_too_large"));
    }
    Ok(())
}

/// Derives a 32-byte encryption key from `passphrase` and `salt` using explicit pinned Argon2id
/// parameters (`Version::V0x13`).
pub fn derive_snapshot_key_with_params(
    passphrase: &[u8],
    salt: &[u8; SALT_LEN],
    params: Argon2Params,
) -> BistreResult<VaultKey> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    params
        .derive_key(passphrase, salt)
        .map_err(|_| sync_crypto_err("sync_kdf_failed"))
}

/// Derives a 32-byte encryption key from `passphrase` and `salt` using pinned Argon2id v1
/// parameters (`m=19456`, `t=2`, `p=1`, `Version::V0x13`).
pub fn derive_snapshot_key(passphrase: &[u8], salt: &[u8; SALT_LEN]) -> BistreResult<VaultKey> {
    derive_snapshot_key_with_params(passphrase, salt, Argon2Params::v1())
}

/// Encrypts `plaintext` into a `BISTRE-SYNC` v2 envelope with pinned Argon2id parameters stored
/// in the authenticated AAD header and a fresh random 16-byte salt and 24-byte nonce.
pub fn encrypt_snapshot(passphrase: &[u8], plaintext: &[u8]) -> BistreResult<Vec<u8>> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    check_max_len(plaintext.len(), MAX_SNAPSHOT_CIPHER_BYTES)?;
    let mut salt = [0_u8; SALT_LEN];
    let mut nonce = [0_u8; NONCE_LEN];
    getrandom::fill(&mut salt).map_err(|_| sync_crypto_err("sync_rng_unavailable"))?;
    getrandom::fill(&mut nonce).map_err(|_| sync_crypto_err("sync_rng_unavailable"))?;
    let kdf = Argon2Params::v1();
    let key = derive_snapshot_key(passphrase, &salt)?;
    let cipher = XChaCha20Poly1305::new_from_slice(key.as_bytes())
        .map_err(|_| sync_crypto_err("sync_cipher_init"))?;

    let mut header = [0_u8; HEADER_LEN_V2];
    let (h_magic, rest) = header.split_at_mut(12);
    let (h_ver, rest) = rest.split_at_mut(2);
    let (h_m, rest) = rest.split_at_mut(4);
    let (h_t, rest) = rest.split_at_mut(4);
    let (h_p, rest) = rest.split_at_mut(4);
    let (h_salt, h_nonce) = rest.split_at_mut(SALT_LEN);
    h_magic.copy_from_slice(SNAPSHOT_MAGIC);
    h_ver.copy_from_slice(&SNAPSHOT_ENVELOPE_VERSION.to_le_bytes());
    h_m.copy_from_slice(&kdf.m_cost.to_le_bytes());
    h_t.copy_from_slice(&kdf.t_cost.to_le_bytes());
    h_p.copy_from_slice(&kdf.p_cost.to_le_bytes());
    h_salt.copy_from_slice(&salt);
    h_nonce.copy_from_slice(&nonce);

    let ciphertext = cipher
        .encrypt(
            &XNonce::from(nonce),
            Payload {
                msg: plaintext,
                aad: &header,
            },
        )
        .map_err(|_| sync_crypto_err("sync_encrypt_failed"))?;

    let mut out = Vec::with_capacity(HEADER_LEN_V2 + ciphertext.len());
    out.extend_from_slice(&header);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

fn read_u32_le(slice: &[u8], range: core::ops::Range<usize>) -> BistreResult<u32> {
    let bytes: [u8; 4] = slice
        .get(range)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
        .try_into()
        .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
    Ok(u32::from_le_bytes(bytes))
}

struct ParsedEnvelope<'a> {
    kdf: Argon2Params,
    salt: [u8; SALT_LEN],
    nonce: [u8; NONCE_LEN],
    header: &'a [u8],
    ciphertext: &'a [u8],
}

fn parse_envelope_header(envelope: &[u8]) -> BistreResult<ParsedEnvelope<'_>> {
    if envelope.len() < HEADER_LEN_V1 + POLY1305_TAG_LEN {
        return Err(sync_crypto_err("sync_envelope_truncated"));
    }
    check_max_len(envelope.len(), MAX_ENVELOPE_BYTES)?;
    let magic = envelope
        .get(..12)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?;
    if magic != SNAPSHOT_MAGIC {
        return Err(sync_crypto_err("sync_envelope_magic_invalid"));
    }
    let version_bytes: [u8; 2] = envelope
        .get(12..14)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
        .try_into()
        .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
    let version = u16::from_le_bytes(version_bytes);
    match version {
        SNAPSHOT_ENVELOPE_VERSION_V1 => {
            let (header, ciphertext) = envelope.split_at(HEADER_LEN_V1);
            let salt: [u8; SALT_LEN] = header
                .get(14..30)
                .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
                .try_into()
                .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
            let nonce: [u8; NONCE_LEN] = header
                .get(30..HEADER_LEN_V1)
                .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
                .try_into()
                .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
            Ok(ParsedEnvelope {
                kdf: Argon2Params::v1(),
                salt,
                nonce,
                header,
                ciphertext,
            })
        }
        SNAPSHOT_ENVELOPE_VERSION => {
            if envelope.len() < HEADER_LEN_V2 + POLY1305_TAG_LEN {
                return Err(sync_crypto_err("sync_envelope_truncated"));
            }
            let (header, ciphertext) = envelope.split_at(HEADER_LEN_V2);
            let kdf = Argon2Params {
                m_cost: read_u32_le(header, 14..18)?,
                t_cost: read_u32_le(header, 18..22)?,
                p_cost: read_u32_le(header, 22..26)?,
            };
            if !kdf.validate() {
                return Err(sync_crypto_err("sync_kdf_failed"));
            }
            let salt: [u8; SALT_LEN] = header
                .get(26..42)
                .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
                .try_into()
                .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
            let nonce: [u8; NONCE_LEN] = header
                .get(42..HEADER_LEN_V2)
                .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
                .try_into()
                .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
            Ok(ParsedEnvelope {
                kdf,
                salt,
                nonce,
                header,
                ciphertext,
            })
        }
        _ => Err(sync_crypto_err("sync_envelope_unsupported_version")),
    }
}

/// Decrypts a `BISTRE-SYNC` v1 or v2 envelope, verifying magic, version, KDF parameters, and AEAD tag.
pub fn decrypt_snapshot(passphrase: &[u8], envelope: &[u8]) -> BistreResult<Zeroizing<Vec<u8>>> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    let parsed = parse_envelope_header(envelope)?;
    let key = derive_snapshot_key_with_params(passphrase, &parsed.salt, parsed.kdf)?;
    let cipher = XChaCha20Poly1305::new_from_slice(key.as_bytes())
        .map_err(|_| sync_crypto_err("sync_cipher_init"))?;
    let plain = cipher
        .decrypt(
            &XNonce::from(parsed.nonce),
            Payload {
                msg: parsed.ciphertext,
                aad: parsed.header,
            },
        )
        .map_err(|_| sync_crypto_err("sync_decrypt_auth_failed"))?;
    Ok(Zeroizing::new(plain))
}

/// Computes RFC 2104 HMAC-SHA256 over `data` using `key` (pure Rust on top of `sha2::Sha256`).
pub fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    const BLOCK_LEN: usize = 64;
    let mut key_block = Zeroizing::new([0_u8; BLOCK_LEN]);
    if key.len() > BLOCK_LEN {
        let mut h = Sha256::new();
        h.update(key);
        let digest = h.finalize();
        if let Some(prefix) = key_block.get_mut(..digest.len()) {
            prefix.copy_from_slice(&digest);
        }
    } else if let Some(prefix) = key_block.get_mut(..key.len()) {
        prefix.copy_from_slice(key);
    }

    let mut inner_pad = Zeroizing::new([0x36_u8; BLOCK_LEN]);
    let mut outer_pad = Zeroizing::new([0x5c_u8; BLOCK_LEN]);
    for ((inner_byte, outer_byte), key_byte) in inner_pad
        .iter_mut()
        .zip(outer_pad.iter_mut())
        .zip(key_block.iter())
    {
        *inner_byte ^= *key_byte;
        *outer_byte ^= *key_byte;
    }

    let mut inner = Sha256::new();
    inner.update(inner_pad.as_slice());
    inner.update(data);
    let inner_digest = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(outer_pad.as_slice());
    outer.update(inner_digest);
    let final_digest = outer.finalize();
    let mut out = [0_u8; 32];
    out.copy_from_slice(&final_digest);
    out
}

/// Computes lowercase hex-encoded HMAC-SHA256 over `data` using `key`.
pub fn hmac_sha256_hex(key: &[u8], data: &[u8]) -> String {
    hex::encode(hmac_sha256(key, data))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_encrypt_decrypt_round_trip_and_hides_plaintext()
    -> Result<(), Box<dyn std::error::Error>> {
        let secret_text = b"Sensitive chat message and sk-test-api-key-12345";
        let encrypted = encrypt_snapshot(b"correct-horse-battery", secret_text)?;
        assert!(encrypted.starts_with(SNAPSHOT_MAGIC));
        assert!(
            !encrypted
                .windows(b"Sensitive chat".len())
                .any(|w| w == b"Sensitive chat"),
            "ciphertext must not contain readable plaintext"
        );
        assert!(
            !encrypted
                .windows(b"sk-test-api-key".len())
                .any(|w| w == b"sk-test-api-key"),
            "ciphertext must not contain readable API keys"
        );

        let decrypted = decrypt_snapshot(b"correct-horse-battery", &encrypted)?;
        assert_eq!(decrypted.as_slice(), secret_text.as_slice());

        // Wrong passphrase must fail authentication.
        let wrong = decrypt_snapshot(b"wrong-passphrase", &encrypted);
        assert!(wrong.is_err());

        // Tampered ciphertext byte must fail authentication.
        let mut tampered = encrypted.clone();
        if let Some(last) = tampered.last_mut() {
            *last ^= 0xff;
        }
        assert!(decrypt_snapshot(b"correct-horse-battery", &tampered).is_err());

        // Tampered header version must fail.
        let mut bad_ver = encrypted;
        if let Some(v) = bad_ver.get_mut(12) {
            *v = 99;
        }
        assert!(decrypt_snapshot(b"correct-horse-battery", &bad_ver).is_err());
        Ok(())
    }

    #[test]
    fn snapshot_size_bounds_and_truncated_envelope_checks() -> Result<(), Box<dyn std::error::Error>>
    {
        assert_eq!(MAX_SNAPSHOT_CIPHER_BYTES, 268_435_456);
        assert_eq!(MAX_ENVELOPE_BYTES, 268_435_456 + 66 + 16);
        assert!(check_max_len(10, 10).is_ok());
        assert!(check_max_len(11, 10).is_err());
        assert!(check_max_len(12, 10).is_err());

        let empty_enc = encrypt_snapshot(b"empty-pass", b"")?;
        assert_eq!(empty_enc.len(), HEADER_LEN_V2 + POLY1305_TAG_LEN);
        let empty_dec = decrypt_snapshot(b"empty-pass", &empty_enc)?;
        assert!(empty_dec.is_empty());

        let Some(one_short) = empty_enc.get(..HEADER_LEN_V2 + POLY1305_TAG_LEN - 1) else {
            return Err("expected 82-byte empty v2 envelope".into());
        };
        let Err(err_short) = decrypt_snapshot(b"empty-pass", one_short) else {
            return Err("one-byte-short envelope must fail".into());
        };
        assert_eq!(
            err_short.detail_code.as_deref(),
            Some("sync_envelope_truncated")
        );

        let Err(err_tiny) = decrypt_snapshot(b"empty-pass", &[0_u8; 10]) else {
            return Err("tiny envelope must fail".into());
        };
        assert_eq!(
            err_tiny.detail_code.as_deref(),
            Some("sync_envelope_truncated")
        );
        Ok(())
    }

    #[test]
    fn snapshot_v1_backward_compat_and_v2_kdf_aad_tamper_detection()
    -> Result<(), Box<dyn std::error::Error>> {
        // Construct a legacy v1 envelope using pinned Argon2id v1 parameters.
        let passphrase = b"legacy-v1-passphrase";
        let plaintext = b"legacy-v1-snapshot-payload";
        let mut salt = [0_u8; SALT_LEN];
        let mut nonce = [0_u8; NONCE_LEN];
        getrandom::fill(&mut salt).map_err(|e| e.to_string())?;
        getrandom::fill(&mut nonce).map_err(|e| e.to_string())?;
        let key = derive_snapshot_key(passphrase, &salt)?;
        let cipher = XChaCha20Poly1305::new_from_slice(key.as_bytes())?;
        let mut header_v1 = [0_u8; HEADER_LEN_V1];
        let (h_magic, rest) = header_v1.split_at_mut(12);
        let (h_ver, rest) = rest.split_at_mut(2);
        let (h_salt, h_nonce) = rest.split_at_mut(SALT_LEN);
        h_magic.copy_from_slice(SNAPSHOT_MAGIC);
        h_ver.copy_from_slice(&SNAPSHOT_ENVELOPE_VERSION_V1.to_le_bytes());
        h_salt.copy_from_slice(&salt);
        h_nonce.copy_from_slice(&nonce);
        let ct = cipher.encrypt(
            &XNonce::from(nonce),
            Payload {
                msg: plaintext,
                aad: &header_v1,
            },
        )?;
        let mut v1_env = Vec::with_capacity(HEADER_LEN_V1 + ct.len());
        v1_env.extend_from_slice(&header_v1);
        v1_env.extend_from_slice(&ct);

        let dec_v1 = decrypt_snapshot(passphrase, &v1_env)?;
        assert_eq!(dec_v1.as_slice(), plaintext);

        // Empty v1 envelope (exact minimum HEADER_LEN_V1 + POLY1305_TAG_LEN) must succeed;
        // 1 byte shorter must fail as truncated.
        let empty_v1_ct = cipher.encrypt(
            &XNonce::from(nonce),
            Payload {
                msg: b"",
                aad: &header_v1,
            },
        )?;
        let mut empty_v1 = Vec::with_capacity(HEADER_LEN_V1 + empty_v1_ct.len());
        empty_v1.extend_from_slice(&header_v1);
        empty_v1.extend_from_slice(&empty_v1_ct);
        assert_eq!(empty_v1.len(), HEADER_LEN_V1 + POLY1305_TAG_LEN);
        assert!(decrypt_snapshot(passphrase, &empty_v1)?.is_empty());
        let short_v1_err = decrypt_snapshot(
            passphrase,
            empty_v1
                .get(..HEADER_LEN_V1 + POLY1305_TAG_LEN - 1)
                .ok_or("short v1 slice")?,
        )
        .err()
        .ok_or("short v1 must fail")?;
        assert_eq!(
            short_v1_err.detail_code.as_deref(),
            Some("sync_envelope_truncated")
        );

        // Encrypt v2 and verify tampering with m_cost in header fails authentication.
        let v2_env = encrypt_snapshot(passphrase, plaintext)?;
        let ver_bytes: [u8; 2] = v2_env
            .get(12..14)
            .ok_or("missing v2 version header")?
            .try_into()?;
        assert_eq!(u16::from_le_bytes(ver_bytes), SNAPSHOT_ENVELOPE_VERSION);
        let mut tampered_kdf = v2_env;
        if let Some(byte) = tampered_kdf.get_mut(14) {
            *byte ^= 0x01;
        }
        assert!(decrypt_snapshot(passphrase, &tampered_kdf).is_err());
        Ok(())
    }

    #[test]
    fn hmac_sha256_matches_rfc4231_test_vector_1() {
        let key = [0x0b_u8; 20];
        let mac = hmac_sha256(&key, b"Hi There");
        assert_eq!(
            hex::encode(mac),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        );
    }

    #[test]
    fn hmac_sha256_handles_block_size_and_oversized_keys() {
        let long_key = [0xaa_u8; 131];
        let mac_long = hmac_sha256(
            &long_key,
            b"Test Using Larger Than Block-Size Key - Hash Key First",
        );
        assert_eq!(
            hex::encode(mac_long),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );

        let block_key = [0xaa_u8; 64];
        let mac_block = hmac_sha256(&block_key, b"Exact 64-byte block-size key");
        assert_eq!(
            hex::encode(mac_block),
            "14e93047fa91d18209e224bdf4842df76b05baac498b3f2875e7144762d4f53a"
        );
    }
}
