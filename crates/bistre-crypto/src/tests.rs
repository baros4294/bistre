use super::*;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

// Official minisign-verify 0.3.0 RFC test vector (payload = b"test").
const TEST_PK: &str = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3";
const TEST_SIG: &str = "untrusted comment: signature from minisign secret key\n\
RUQf6LRCGA9i559r3g7V1qNyJDApGip8MfqcadIgT9CuhV3EMhHoN1mGTkUidF/z7SrlQgXdy8ofjb7bNJJylDOocrCo8KLzZwo=\n\
trusted comment: timestamp:1633700835\tfile:test\tprehashed\n\
wLMDjy9FLAuxZ3q4NlEvkgtyhrr0gtTu6KC4KBJdITbbOeAi1zBIYo0v4iTgt8jJpIidRJnp94ABQkJAgAooBQ==";

#[test]
fn minisign_valid_signature_succeeds() {
    let res = verify_minisign_bytes(TEST_PK, b"test", TEST_SIG);
    assert!(res.is_ok());
}

#[test]
fn minisign_tampered_payload_fails() {
    let res = verify_minisign_bytes(TEST_PK, b"tampered", TEST_SIG);
    assert_eq!(
        res.err().map(|e| e.key),
        Some(DiagnosticKey::CryptoSignatureInvalid)
    );
}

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
fn local_secret_vault_persists_and_encrypts_on_windows() -> TestResult {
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
fn sealed_vault_encrypts_at_rest_and_survives_reopen() -> TestResult {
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
fn plaintext_entries_from_older_versions_are_encrypted_on_open() -> TestResult {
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
    let got = vault.get("provider:openai")?;
    assert_eq!(got.as_deref().map(Vec::as_slice), Some(secret.as_slice()));
    let raw = std::fs::read_to_string(dir.path().join("bistre_vault.local.json"));
    assert!(raw.is_ok_and(|r| !r.contains(&hex::encode(secret))));
    Ok(())
}

#[test]
fn a_changed_key_sets_the_old_vault_aside_instead_of_failing() -> TestResult {
    let dir = tempdir()?;
    sealed_vault(dir.path(), &[1_u8; 32])?.put("provider:openai", b"sk-old")?;

    let second = sealed_vault(dir.path(), &[2_u8; 32])?;
    assert_eq!(second.get("provider:openai")?, None);
    let set_aside = std::fs::read_dir(dir.path()).map(|entries| {
        entries
            .flatten()
            .any(|e| e.file_name().to_string_lossy().contains(".key-mismatch-"))
    });
    assert!(set_aside.is_ok_and(|found| found));
    second.put("provider:openai", b"sk-new")?;
    Ok(())
}

#[test]
fn vault_batch_write_snapshot_rollback_and_prefix_listing() -> TestResult {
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
