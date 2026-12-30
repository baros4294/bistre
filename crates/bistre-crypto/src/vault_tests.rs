use super::*;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[cfg(feature = "minisign")]
// Official minisign-verify 0.3.0 RFC test vector (payload = b"test").
const TEST_PK: &str = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3";
#[cfg(feature = "minisign")]
const TEST_SIG: &str = "untrusted comment: signature from minisign secret key\n\
RUQf6LRCGA9i559r3g7V1qNyJDApGip8MfqcadIgT9CuhV3EMhHoN1mGTkUidF/z7SrlQgXdy8ofjb7bNJJylDOocrCo8KLzZwo=\n\
trusted comment: timestamp:1633700835\tfile:test\tprehashed\n\
wLMDjy9FLAuxZ3q4NlEvkgtyhrr0gtTu6KC4KBJdITbbOeAi1zBIYo0v4iTgt8jJpIidRJnp94ABQkJAgAooBQ==";

#[cfg(feature = "minisign")]
#[test]
fn minisign_valid_signature_succeeds() {
    let res = verify_minisign_bytes(TEST_PK, b"test", TEST_SIG);
    assert!(res.is_ok());
}

#[cfg(feature = "minisign")]
#[test]
fn minisign_tampered_payload_fails() {
    let res = verify_minisign_bytes(TEST_PK, b"tampered", TEST_SIG);
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
}

#[cfg(feature = "minisign")]
#[test]
fn minisign_wrong_key_fails() {
    let wrong_pk = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO4";
    let res = verify_minisign_bytes(wrong_pk, b"test", TEST_SIG);
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
}

#[cfg(windows)]
#[test]
fn local_vault_persists_encrypts_windows() -> TestResult {
    let dir = tempdir()?;

    let secret = b"sk-test-local-vault-secret-987654";
    let vault = LocalSecretVault::open(dir.path(), None)?;

    assert!(vault.put("provider:openai", secret).is_ok());
    assert!(vault.contains("provider:openai")?);

    // Reopen fresh handle to verify durability across restarts.
    let reopened = LocalSecretVault::open(dir.path(), None)?;
    let decrypted = reopened.get("provider:openai")?;
    assert_eq!(
        decrypted.as_deref().map(Vec::as_slice),
        Some(secret.as_slice())
    );

    let raw = std::fs::read_to_string(dir.path().join("bistre_vault.dpapi.json"))?;
    assert!(!raw.contains("sk-test-local-vault-secret-987654"));
    assert!(!raw.contains(&hex::encode(secret)));

    assert!(reopened.delete("provider:openai").is_ok());
    assert_eq!(reopened.get("provider:openai")?, None);
    Ok(())
}

fn sealed_vault(dir: &Path, key: &[u8; 32]) -> Result<LocalSecretVault, BistreError> {
    LocalSecretVault::open(dir, Some(VaultKey::from_slice(key)?))
}

#[test]
fn sealed_vault_encrypts_survives_reopen() -> TestResult {
    let dir = tempdir()?;
    let secret = b"sk-test-sealed-secret-112233";
    let vault = sealed_vault(dir.path(), &[7_u8; 32])?;
    vault.put("provider:openai", secret)?;

    let raw = std::fs::read_to_string(dir.path().join("bistre_vault.local.json"));
    assert!(raw.as_ref().is_ok_and(|r| !r.contains(&hex::encode(secret))
        && !r.contains("sk-sealed-secret")
        && r.contains(sealed::SEALED_PREFIX)));

    let reopened = sealed_vault(dir.path(), &[7_u8; 32])?;
    let got = reopened.get("provider:openai")?;
    assert_eq!(got.as_deref().map(Vec::as_slice), Some(secret.as_slice()));
    assert!(vault.put(KEY_CHECK_ENTRY, b"x").is_err());
    Ok(())
}

#[test]
fn unprefixed_plaintext_entries_rejected_as_corrupt() -> TestResult {
    let dir = tempdir()?;
    let secret = b"sk-test-legacy-plaintext-445566";
    let legacy = format!("{{\"provider:openai\": \"{}\"}}", hex::encode(secret));
    assert!(
        bistre_protocol::atomic_io::atomic_write_bytes(
            &dir.path().join("bistre_vault.local.json"),
            legacy.as_bytes()
        )
        .is_ok()
    );

    let vault = sealed_vault(dir.path(), &[9_u8; 32])?;
    assert_eq!(vault.state(), VaultState::Corrupt);
    assert_eq!(
        vault.state_detail().1.as_deref(),
        Some("vault_entry_corrupt")
    );
    Ok(())
}

#[test]
fn key_mismatch_preserves_vault_until_reset() -> TestResult {
    let dir = tempdir()?;
    sealed_vault(dir.path(), &[1_u8; 32])?.put("provider:openai", b"sk-old")?;

    let mismatched = sealed_vault(dir.path(), &[2_u8; 32])?;
    assert_eq!(mismatched.state(), VaultState::KeyMismatch);
    assert!(!mismatched.contains("provider:openai")?);
    assert_eq!(
        mismatched
            .get("provider:openai")
            .err()
            .and_then(|e| e.detail_code),
        Some("vault_key_mismatch".to_owned())
    );
    assert_eq!(
        mismatched
            .delete("provider:openai")
            .err()
            .and_then(|e| e.detail_code),
        Some("vault_key_mismatch".to_owned())
    );
    assert!(mismatched.put("provider:openai", b"sk-new").is_err());
    let silently_renamed = std::fs::read_dir(dir.path())?
        .flatten()
        .any(|e| e.file_name().to_string_lossy().contains(".key-mismatch-"));
    assert!(!silently_renamed);

    let reset_state = mismatched.reset_with_archive(Some(VaultKey::from_slice(&[2_u8; 32])?))?;
    assert_eq!(reset_state, VaultState::Unlocked);
    let archived = std::fs::read_dir(dir.path())?
        .flatten()
        .any(|e| e.file_name().to_string_lossy().contains(".key-mismatch-"));
    assert!(archived);
    mismatched.put("provider:openai", b"sk-new")?;
    assert_eq!(
        mismatched
            .get("provider:openai")?
            .as_deref()
            .map(Vec::as_slice),
        Some(b"sk-new".as_slice())
    );

    // Archiving when no vault file exists yet is a clean no-op (NotFound -> Ok).
    let fresh_dir = tempdir()?;
    let fresh = LocalSecretVault::open(fresh_dir.path(), None)?;
    assert_eq!(
        fresh.reset_with_archive(Some(VaultKey::from_slice(&[8_u8; 32])?))?,
        VaultState::Unlocked
    );
    Ok(())
}

#[test]
fn locked_vault_hides_sealed_unlocks_runtime() -> TestResult {
    let dir = tempdir()?;
    let key = [5_u8; 32];
    sealed_vault(dir.path(), &key)?.put("provider:openai", b"sk-runtime")?;

    #[cfg(not(windows))]
    let locked = LocalSecretVault::open(dir.path(), None)?;
    #[cfg(windows)]
    let locked = LocalSecretVault::with_protection(
        dir.path(),
        VaultProtection::Locked {
            reason: Some("no_vault_key".to_owned()),
        },
    )?;
    assert_eq!(locked.state(), VaultState::Locked);
    assert!(!locked.contains("provider:openai")?);
    assert_eq!(
        locked
            .get("provider:openai")
            .err()
            .and_then(|e| e.detail_code),
        Some("no_vault_key".to_owned())
    );

    assert_eq!(
        locked.unlock(VaultKey::from_slice(&key)?)?,
        VaultState::Unlocked
    );
    assert!(locked.contains("provider:openai")?);
    assert_eq!(
        locked.get("provider:openai")?.as_deref().map(Vec::as_slice),
        Some(b"sk-runtime".as_slice())
    );

    // Unlocked vault rejects unprefixed and future-versioned entries.
    let mixed = format!(
        "{{\"provider:legacy\":\"{}\",\"provider:future\":\"x2:deadbeef\"}}",
        hex::encode(b"sk-legacy-hex")
    );
    bistre_protocol::atomic_io::atomic_write_bytes(
        &dir.path().join(LOCAL_VAULT_FILE),
        mixed.as_bytes(),
    )?;
    assert!(!locked.contains("provider:legacy")?);
    assert!(!locked.contains("provider:future")?);
    assert_eq!(
        locked
            .get("provider:legacy")
            .err()
            .and_then(|e| e.detail_code),
        Some("vault_entry_corrupt".to_owned())
    );
    assert_eq!(
        locked
            .get("provider:future")
            .err()
            .and_then(|e| e.detail_code),
        Some("vault_unsupported_version".to_owned())
    );
    Ok(())
}

#[test]
fn corrupt_json_future_prefix_keeps_open() -> TestResult {
    let dir_json = tempdir()?;
    bistre_protocol::atomic_io::atomic_write_bytes(
        &dir_json.path().join(LOCAL_VAULT_FILE),
        b"{not-valid-json",
    )?;
    let corrupt = sealed_vault(dir_json.path(), &[3_u8; 32])?;
    assert_eq!(corrupt.state(), VaultState::Corrupt);
    assert!(!corrupt.contains("provider:openai")?);
    assert!(corrupt.put("provider:openai", b"sk-x").is_err());
    assert_eq!(
        corrupt.reset_with_archive(Some(VaultKey::from_slice(&[3_u8; 32])?))?,
        VaultState::Unlocked
    );
    let quarantined = std::fs::read_dir(dir_json.path())?
        .flatten()
        .any(|e| e.file_name().to_string_lossy().contains(".corrupt-"));
    assert!(quarantined);

    let dir_ver = tempdir()?;
    bistre_protocol::atomic_io::atomic_write_bytes(
        &dir_ver.path().join(LOCAL_VAULT_FILE),
        br#"{"provider:openai":"x2:deadbeef"}"#,
    )?;
    let future = sealed_vault(dir_ver.path(), &[4_u8; 32])?;
    assert_eq!(future.state(), VaultState::Corrupt);
    assert_eq!(
        future.state_detail().1.as_deref(),
        Some("vault_unsupported_version")
    );
    assert!(!future.contains("provider:openai")?);
    Ok(())
}

#[test]
fn oversized_vault_file_fails_closed_as_corrupt() -> TestResult {
    let dir = tempdir()?;
    let bloated = vec![b' '; 4 * 1024 * 1024 + 64];
    bistre_protocol::atomic_io::atomic_write_bytes(&dir.path().join(LOCAL_VAULT_FILE), &bloated)?;
    let vault = sealed_vault(dir.path(), &[9_u8; 32])?;
    assert_eq!(vault.state(), VaultState::Corrupt);
    assert!(vault.put("provider:openai", b"sk-x").is_err());
    Ok(())
}

#[test]
fn vault_batch_snapshot_prefix_listing() -> TestResult {
    let dir = tempdir()?;
    let vault = sealed_vault(dir.path(), &[5_u8; 32])?;
    vault.ensure_writable()?;
    vault.put("provider:openai", b"sk-orig")?;
    let snap = vault.snapshot_raw()?;

    vault.put_batch(&[
        ("provider:openai", b"sk-updated"),
        ("mcp_env:srv1:API_TOKEN", b"tok-1"),
        ("mcp_bearer:srv2", b"bearer-2"),
        ("mcp_oauth:srv3", b"{\"access_token\":\"oa-3\"}"),
    ])?;
    assert_eq!(
        vault.list_keys_with_prefixes(&["mcp_env:", "mcp_bearer:", "mcp_oauth:"])?,
        vec![
            "mcp_bearer:srv2".to_owned(),
            "mcp_env:srv1:API_TOKEN".to_owned(),
            "mcp_oauth:srv3".to_owned(),
        ]
    );
    assert_eq!(
        vault
            .get("mcp_env:srv1:API_TOKEN")?
            .as_deref()
            .map(Vec::as_slice),
        Some(b"tok-1".as_slice())
    );

    vault.restore_snapshot(&snap)?;
    assert_eq!(
        vault.get("provider:openai")?.as_deref().map(Vec::as_slice),
        Some(b"sk-orig".as_slice())
    );
    assert_eq!(vault.get("mcp_env:srv1:API_TOKEN")?, None);

    #[cfg(not(windows))]
    {
        let unavail = LocalSecretVault::open(dir.path(), None)?;
        assert_eq!(
            unavail.ensure_writable().err().map(|e| e.key),
            Some(DiagnosticKey::CryptoVaultUnavailable)
        );
    }
    Ok(())
}

#[test]
fn locked_vault_delete_fails_closed_preserves_entries() -> TestResult {
    let dir = tempdir()?;
    let key = [6_u8; 32];
    sealed_vault(dir.path(), &key)?.put("provider:openai", b"sk-keep-intact")?;

    #[cfg(not(windows))]
    let locked = LocalSecretVault::open(dir.path(), None)?;
    #[cfg(windows)]
    let locked = LocalSecretVault::with_protection(
        dir.path(),
        VaultProtection::Locked {
            reason: Some("no_vault_key".to_owned()),
        },
    )?;
    assert_eq!(locked.state(), VaultState::Locked);

    let err_existing = locked.delete("provider:openai").err();
    assert_eq!(
        err_existing.as_ref().map(|e| e.key),
        Some(DiagnosticKey::CryptoVaultUnavailable)
    );
    assert_eq!(
        err_existing.and_then(|e| e.detail_code),
        Some("no_vault_key".to_owned())
    );

    let err_missing = locked.delete("provider:missing").err();
    assert_eq!(
        err_missing.as_ref().map(|e| e.key),
        Some(DiagnosticKey::CryptoVaultUnavailable)
    );
    assert_eq!(
        err_missing.and_then(|e| e.detail_code),
        Some("no_vault_key".to_owned())
    );

    let locked_no_reason =
        LocalSecretVault::with_protection(dir.path(), VaultProtection::Locked { reason: None })?;
    let err_default = locked_no_reason.delete("provider:openai").err();
    assert_eq!(
        err_default.as_ref().map(|e| e.key),
        Some(DiagnosticKey::CryptoVaultUnavailable)
    );
    assert_eq!(
        err_default.and_then(|e| e.detail_code),
        Some("no_vault_key".to_owned())
    );

    assert_eq!(
        locked.unlock(VaultKey::from_slice(&key)?)?,
        VaultState::Unlocked
    );
    assert_eq!(
        locked.get("provider:openai")?.as_deref().map(Vec::as_slice),
        Some(b"sk-keep-intact".as_slice())
    );
    locked.delete("provider:openai")?;
    assert_eq!(locked.get("provider:openai")?, None);
    Ok(())
}

#[test]
fn vault_file_exists_for_key_tracks_active_platform_vault() -> TestResult {
    let dir = tempdir()?;
    assert_eq!(vault_file_for_key(true), LOCAL_VAULT_FILE);
    #[cfg(windows)]
    assert_eq!(vault_file_for_key(false), DPAPI_VAULT_FILE);
    #[cfg(not(windows))]
    assert_eq!(vault_file_for_key(false), LOCAL_VAULT_FILE);

    assert!(!vault_file_exists_for_key(dir.path(), true));
    assert!(!vault_file_exists_for_key(dir.path(), false));

    let active_no_key = dir.path().join(vault_file_for_key(false));
    bistre_protocol::atomic_io::atomic_write_bytes(&active_no_key, b"{}")?;
    assert!(vault_file_exists_for_key(dir.path(), false));

    #[cfg(windows)]
    assert!(!vault_file_exists_for_key(dir.path(), true));

    bistre_protocol::atomic_io::atomic_write_bytes(&dir.path().join(LOCAL_VAULT_FILE), b"{}")?;
    assert!(vault_file_exists_for_key(dir.path(), true));
    Ok(())
}

#[test]
fn failed_unlock_preserves_active_unlocked_vault() -> TestResult {
    let dir = tempdir()?;
    let vault = sealed_vault(dir.path(), &[11_u8; 32])?;
    vault.put("provider:openai", b"sk-active-secret")?;

    let err = vault
        .unlock(VaultKey::from_slice(&[12_u8; 32])?)
        .err()
        .ok_or("expected unlock failure on wrong key")?;
    assert_eq!(err.key, DiagnosticKey::CryptoVaultUnavailable);
    assert_eq!(err.detail_code.as_deref(), Some("vault_key_mismatch"));
    assert_eq!(vault.state(), VaultState::Unlocked);
    assert_eq!(
        vault.get("provider:openai")?.as_deref().map(Vec::as_slice),
        Some(b"sk-active-secret".as_slice())
    );
    Ok(())
}

#[test]
fn failed_unlock_on_locked_vault_transitions_to_key_mismatch() -> TestResult {
    let dir = tempdir()?;
    sealed_vault(dir.path(), &[13_u8; 32])?.put("provider:openai", b"sk-locked-secret")?;

    #[cfg(not(windows))]
    let locked = LocalSecretVault::open(dir.path(), None)?;
    #[cfg(windows)]
    let locked = LocalSecretVault::with_protection(
        dir.path(),
        VaultProtection::Locked {
            reason: Some("no_vault_key".to_owned()),
        },
    )?;
    assert_eq!(locked.state(), VaultState::Locked);

    let err = locked
        .unlock(VaultKey::from_slice(&[14_u8; 32])?)
        .err()
        .ok_or("expected unlock failure on wrong key")?;
    assert_eq!(err.key, DiagnosticKey::CryptoVaultUnavailable);
    assert_eq!(err.detail_code.as_deref(), Some("vault_key_mismatch"));
    assert_eq!(locked.state(), VaultState::KeyMismatch);
    Ok(())
}
