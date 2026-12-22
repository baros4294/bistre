//! Seeded deterministic fuzz and property tests for `snapshot_cipher` XChaCha20-Poly1305
//! envelopes, header AAD tampering, truncation bounds, and HMAC-SHA256.

use std::sync::LazyLock;

use bistre_crypto::sealed::Argon2Params;
use bistre_crypto::snapshot_cipher::{
    MAX_SNAPSHOT_CIPHER_BYTES, SNAPSHOT_ENVELOPE_VERSION, SNAPSHOT_ENVELOPE_VERSION_V1,
    SNAPSHOT_MAGIC, decrypt_snapshot, encrypt_snapshot, hmac_sha256, hmac_sha256_hex,
};
use bistre_protocol::{BistreResult, DiagnosticKey};
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};

const HEADER_LEN_V1: usize = 54;
const HEADER_LEN_V2: usize = 66;
const TAG_LEN: usize = 16;
const MIN_ENVELOPE_LEN_V1: usize = HEADER_LEN_V1 + TAG_LEN;
const FIXED_PASS: &[u8] = b"bistre-deterministic-sync-passphrase";
const FIXED_PLAIN: &[u8] = b"bistre-snapshot-payload-with-structured-metadata-0123456789";

static SAMPLE_ENVELOPE: LazyLock<BistreResult<Vec<u8>>> =
    LazyLock::new(|| encrypt_snapshot(FIXED_PASS, FIXED_PLAIN));

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_envelope() -> Result<&'static [u8], String> {
    SAMPLE_ENVELOPE
        .as_deref()
        .map_err(|err| format!("failed to build sample envelope: {err}"))
}

fn read_u16_le(bytes: &[u8], start: usize) -> Option<u16> {
    let slice = bytes.get(start..start + 2)?;
    let Ok(arr) = <[u8; 2]>::try_from(slice) else {
        return None;
    };
    Some(u16::from_le_bytes(arr))
}

fn read_u32_le(bytes: &[u8], start: usize) -> Option<u32> {
    let slice = bytes.get(start..start + 4)?;
    let Ok(arr) = <[u8; 4]>::try_from(slice) else {
        return None;
    };
    Some(u32::from_le_bytes(arr))
}

#[test]
fn envelope_header_and_empty_passphrase_fail_closed() -> TestResult {
    let envelope = sample_envelope()?;
    assert_eq!(envelope.len(), HEADER_LEN_V2 + FIXED_PLAIN.len() + TAG_LEN);
    assert!(envelope.starts_with(SNAPSHOT_MAGIC));
    let ver_bytes = envelope.get(12..14).ok_or("missing version bytes")?;
    assert_eq!(
        u16::from_le_bytes([
            *ver_bytes.first().ok_or("v0")?,
            *ver_bytes.get(1).ok_or("v1")?,
        ]),
        SNAPSHOT_ENVELOPE_VERSION
    );

    let empty_enc_err = encrypt_snapshot(b"", b"data").err().ok_or("expected err")?;
    assert_eq!(empty_enc_err.key, DiagnosticKey::SyncFailed);
    assert_eq!(
        empty_enc_err.detail_code.as_deref(),
        Some("sync_passphrase_empty")
    );

    let empty_dec_err = decrypt_snapshot(b"", envelope)
        .err()
        .ok_or("expected err")?;
    assert_eq!(
        empty_dec_err.detail_code.as_deref(),
        Some("sync_passphrase_empty")
    );

    let decrypted = decrypt_snapshot(FIXED_PASS, envelope)?;
    assert_eq!(decrypted.as_slice(), FIXED_PLAIN);
    assert_eq!(MAX_SNAPSHOT_CIPHER_BYTES, 256 * 1024 * 1024);
    Ok(())
}

#[test]
fn header_magic_version_salt_nonce_and_tag_bitflips_fail_closed() -> TestResult {
    let base = sample_envelope()?;
    // Flip a bit in magic (0..12)
    let mut bad_magic = base.to_vec();
    if let Some(b) = bad_magic.get_mut(5) {
        *b ^= 0x01;
    }
    let err = decrypt_snapshot(FIXED_PASS, &bad_magic)
        .err()
        .ok_or("expected magic err")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("sync_envelope_magic_invalid")
    );

    // Flip a bit in version (12..14): v2 ^ 0x02 = 0 (unsupported)
    let mut bad_ver = base.to_vec();
    if let Some(b) = bad_ver.get_mut(12) {
        *b ^= 0x02;
    }
    let err = decrypt_snapshot(FIXED_PASS, &bad_ver)
        .err()
        .ok_or("expected version err")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("sync_envelope_unsupported_version")
    );

    // Flip an out-of-bounds bit in KDF params (14..26): m_cost > 1 GiB
    let mut bad_kdf = base.to_vec();
    if let Some(b) = bad_kdf.get_mut(17) {
        *b ^= 0x01;
    }
    let err = decrypt_snapshot(FIXED_PASS, &bad_kdf)
        .err()
        .ok_or("expected kdf err")?;
    assert_eq!(err.detail_code.as_deref(), Some("sync_kdf_failed"));

    // Flip an in-bounds KDF param (14), salt (26..42), nonce (42..66), ciphertext, and AEAD tag
    for idx in [14_usize, 26, 41, 42, 65, HEADER_LEN_V2, base.len() - 1] {
        let mut tampered = base.to_vec();
        if let Some(b) = tampered.get_mut(idx) {
            *b ^= 0x01;
        }
        let err = decrypt_snapshot(FIXED_PASS, &tampered)
            .err()
            .ok_or("expected auth err")?;
        assert_eq!(err.detail_code.as_deref(), Some("sync_decrypt_auth_failed"));
    }
    Ok(())
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0x51A9_5C07),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn fuzzed_bitflip_anywhere_in_envelope_fails_authentication(
        offset in 0_usize..256,
        mask in 1_u8..=255,
    ) {
        let base = sample_envelope().map_err(TestCaseError::fail)?;
        let idx = offset % base.len();
        // Bound m_cost byte 2 (idx 16) and t_cost byte 0 (idx 18) mutations so fuzzing never
        // allocates up to 1 GiB or runs 63 Argon2 iterations on valid-but-huge KDF overrides.
        let effective_mask = if (idx == 16 && (mask & 0xF0) == 0) || (idx == 18 && mask < 0x40) {
            mask | 0x80
        } else {
            mask
        };
        let mut mutated = base.to_vec();
        if let Some(slot) = mutated.get_mut(idx) {
            *slot ^= effective_mask;
        }
        let err = decrypt_snapshot(FIXED_PASS, &mutated).err();
        prop_assert!(err.is_some());
        if let Some(e) = err {
            let expected = if idx < 12 {
                "sync_envelope_magic_invalid"
            } else if idx < 14 {
                if read_u16_le(&mutated, 12) == Some(SNAPSHOT_ENVELOPE_VERSION_V1) {
                    "sync_decrypt_auth_failed"
                } else {
                    "sync_envelope_unsupported_version"
                }
            } else if idx < 26 {
                let kdf = Argon2Params {
                    m_cost: read_u32_le(&mutated, 14).unwrap_or(0),
                    t_cost: read_u32_le(&mutated, 18).unwrap_or(0),
                    p_cost: read_u32_le(&mutated, 22).unwrap_or(0),
                };
                if kdf.validate() {
                    "sync_decrypt_auth_failed"
                } else {
                    "sync_kdf_failed"
                }
            } else {
                "sync_decrypt_auth_failed"
            };
            prop_assert_eq!(e.detail_code.as_deref(), Some(expected));
        }
    }

    #[test]
    fn arbitrary_untrusted_bytes_never_panic_and_fail_closed(
        raw in prop::collection::vec(any::<u8>(), 0..256),
    ) {
        let res = decrypt_snapshot(FIXED_PASS, &raw);
        prop_assert!(res.is_err());
        if let Err(err) = res {
            if raw.len() < MIN_ENVELOPE_LEN_V1 {
                prop_assert_eq!(err.detail_code.as_deref(), Some("sync_envelope_truncated"));
            } else if !raw.starts_with(SNAPSHOT_MAGIC) {
                prop_assert_eq!(err.detail_code.as_deref(), Some("sync_envelope_magic_invalid"));
            }
        }
    }

    #[test]
    fn hmac_sha256_is_deterministic_and_sensitive_to_key_and_payload(
        key in prop::collection::vec(any::<u8>(), 0..160),
        data in prop::collection::vec(any::<u8>(), 0..256),
        flip_byte in 1_u8..=255,
    ) {
        let mac_a = hmac_sha256(&key, &data);
        let mac_b = hmac_sha256(&key, &data);
        prop_assert_eq!(mac_a, mac_b);
        let hex_mac = hmac_sha256_hex(&key, &data);
        prop_assert_eq!(hex_mac.len(), 64);
        prop_assert_eq!(hex_mac, hex::encode(mac_a));

        let mut alt_data = data.clone();
        alt_data.push(flip_byte);
        prop_assert_ne!(hmac_sha256(&key, &alt_data), mac_a);
    }
}
