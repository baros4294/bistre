//! Authenticated client-side encryption for cross-device snapshot sync archives and HMAC-SHA256
//! signing helpers (used for AWS Signature Version 4).
//!
//! Wire format for encrypted snapshots:
//! `MAGIC ("BISTRE-SYNC\0", 12 bytes) || VERSION (u16 LE) || SALT (16 bytes) || NONCE (24 bytes) || CIPHERTEXT`
//!
//! The 54-byte header is bound as XChaCha20-Poly1305 associated data (AAD), so any modification to
//! the magic, version, salt, or nonce fails decryption before any plaintext is emitted.

use argon2::Argon2;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305, XNonce};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::sealed::{VAULT_KEY_LEN, VaultKey};

/// Magic prefix identifying an encrypted Bistre snapshot archive.
pub const SNAPSHOT_MAGIC: &[u8; 12] = b"BISTRE-SYNC\0";
/// Current encrypted snapshot envelope format version.
pub const SNAPSHOT_ENVELOPE_VERSION: u16 = 1;
/// Maximum encrypted or plaintext snapshot payload size accepted (`256 MiB`).
pub const MAX_SNAPSHOT_CIPHER_BYTES: usize = 256 * 1024 * 1024;

const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 24;
const HEADER_LEN: usize = 12 + 2 + SALT_LEN + NONCE_LEN;
const POLY1305_TAG_LEN: usize = 16;

fn sync_crypto_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::SyncFailed, detail)
}

/// Derives a 32-byte encryption key from `passphrase` and `salt` using Argon2id
/// (library defaults: 19 MiB memory, `t = 2`, `p = 1`).
pub fn derive_snapshot_key(passphrase: &[u8], salt: &[u8; SALT_LEN]) -> BistreResult<VaultKey> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    let mut out = Zeroizing::new([0_u8; VAULT_KEY_LEN]);
    Argon2::default()
        .hash_password_into(passphrase, salt, out.as_mut_slice())
        .map_err(|_| sync_crypto_err("sync_kdf_failed"))?;
    VaultKey::from_slice(out.as_slice()).map_err(|_| sync_crypto_err("sync_kdf_failed"))
}

/// Encrypts `plaintext` with a fresh random Argon2id salt and random 24-byte XChaCha20-Poly1305 nonce.
pub fn encrypt_snapshot(passphrase: &[u8], plaintext: &[u8]) -> BistreResult<Vec<u8>> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    if plaintext.len() > MAX_SNAPSHOT_CIPHER_BYTES {
        return Err(sync_crypto_err("sync_snapshot_too_large"));
    }
    let mut salt = [0_u8; SALT_LEN];
    let mut nonce = [0_u8; NONCE_LEN];
    getrandom::fill(&mut salt).map_err(|_| sync_crypto_err("sync_rng_unavailable"))?;
    getrandom::fill(&mut nonce).map_err(|_| sync_crypto_err("sync_rng_unavailable"))?;
    let key = derive_snapshot_key(passphrase, &salt)?;
    let cipher = XChaCha20Poly1305::new_from_slice(key.as_bytes())
        .map_err(|_| sync_crypto_err("sync_cipher_init"))?;

    let mut header = [0_u8; HEADER_LEN];
    let (h_magic, rest) = header.split_at_mut(12);
    let (h_ver, rest) = rest.split_at_mut(2);
    let (h_salt, h_nonce) = rest.split_at_mut(SALT_LEN);
    h_magic.copy_from_slice(SNAPSHOT_MAGIC);
    h_ver.copy_from_slice(&SNAPSHOT_ENVELOPE_VERSION.to_le_bytes());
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

    let mut out = Vec::with_capacity(HEADER_LEN + ciphertext.len());
    out.extend_from_slice(&header);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

/// Decrypts an envelope produced by [`encrypt_snapshot`], verifying magic, version, and AEAD tag.
pub fn decrypt_snapshot(passphrase: &[u8], envelope: &[u8]) -> BistreResult<Zeroizing<Vec<u8>>> {
    if passphrase.is_empty() {
        return Err(sync_crypto_err("sync_passphrase_empty"));
    }
    if envelope.len() < HEADER_LEN + POLY1305_TAG_LEN {
        return Err(sync_crypto_err("sync_envelope_truncated"));
    }
    if envelope.len() > MAX_SNAPSHOT_CIPHER_BYTES + HEADER_LEN + POLY1305_TAG_LEN {
        return Err(sync_crypto_err("sync_snapshot_too_large"));
    }
    let (header, ciphertext) = envelope.split_at(HEADER_LEN);
    let magic = header
        .get(..12)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?;
    if magic != SNAPSHOT_MAGIC {
        return Err(sync_crypto_err("sync_envelope_magic_invalid"));
    }
    let version_bytes: [u8; 2] = header
        .get(12..14)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
        .try_into()
        .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
    let version = u16::from_le_bytes(version_bytes);
    if version != SNAPSHOT_ENVELOPE_VERSION {
        return Err(sync_crypto_err("sync_envelope_unsupported_version"));
    }
    let salt: [u8; SALT_LEN] = header
        .get(14..30)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
        .try_into()
        .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;
    let nonce: [u8; NONCE_LEN] = header
        .get(30..HEADER_LEN)
        .ok_or_else(|| sync_crypto_err("sync_envelope_corrupt"))?
        .try_into()
        .map_err(|_| sync_crypto_err("sync_envelope_corrupt"))?;

    let key = derive_snapshot_key(passphrase, &salt)?;
    let cipher = XChaCha20Poly1305::new_from_slice(key.as_bytes())
        .map_err(|_| sync_crypto_err("sync_cipher_init"))?;
    let plain = cipher
        .decrypt(
            &XNonce::from(nonce),
            Payload {
                msg: ciphertext,
                aad: header,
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
    fn hmac_sha256_matches_rfc4231_test_vector_1() {
        let key = [0x0b_u8; 20];
        let mac = hmac_sha256(&key, b"Hi There");
        assert_eq!(
            hex::encode(mac),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        );
    }
}
