//! Integration tests for `bistre-crypto` public cryptographic and vault boundaries.

use bistre_crypto::env_scrub::{SCRUBBED_ENV_SUFFIXES, SCRUBBED_EXACT_ENV_VARS};
use bistre_crypto::snapshot_cipher::{
    SNAPSHOT_MAGIC, decrypt_snapshot, derive_snapshot_key, encrypt_snapshot,
};
#[cfg(feature = "minisign")]
use bistre_crypto::verify_minisign_bytes;
use bistre_crypto::{LocalSecretVault, Sha256Stream, VaultKey, sha256_file, sha256_hex};
use bistre_protocol::{DiagnosticKey, atomic_write_bytes};
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn sha256_hex_stream_file_agree_chunks() -> TestResult {
    let dir = tempdir()?;
    let payload: Vec<u8> = (0_usize..140_000)
        .map(|i| u8::try_from(i % 251).unwrap_or(0))
        .collect();
    let path = dir.path().join("chunked.bin");
    atomic_write_bytes(&path, &payload)?;

    let direct = sha256_hex(&payload);
    let mut stream = Sha256Stream::new();
    for chunk in payload.chunks(4093) {
        stream.update(chunk);
    }
    let streamed = stream.finalize_hex();
    let (file_hex, file_size) = sha256_file(&path)?;

    assert_eq!(direct.len(), 64);
    assert_eq!(direct, streamed);
    assert_eq!(direct, file_hex);
    assert_eq!(file_size, u64::try_from(payload.len())?);
    Ok(())
}

#[cfg(feature = "minisign")]
#[test]
fn verify_minisign_rejects_malformed_key_sig() {
    let bad_pk = verify_minisign_bytes("not-base64-pk", b"manifest", "sig");
    assert_eq!(
        bad_pk.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::CryptoSignatureInvalid,
            Some("invalid_public_key".to_owned()),
        ))
    );

    // Valid minisign public key encoding format (test-only dummy key bytes, not a real signing key).
    let valid_pk = "RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3";
    let bad_sig = verify_minisign_bytes(valid_pk, b"manifest", "not-a-minisign-sig");
    assert_eq!(
        bad_sig.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::CryptoSignatureInvalid,
            Some("invalid_signature_format".to_owned()),
        ))
    );
}

#[test]
fn local_vault_reopens_rejects_wrong_key() -> TestResult {
    let dir = tempdir()?;
    let key = VaultKey::generate()?;
    let key_bytes = *key.as_bytes();
    let vault = LocalSecretVault::open(dir.path(), Some(key))?;
    vault.put("provider:test", b"secret-token-value")?;
    assert_eq!(
        vault.get("provider:test")?.as_deref().map(Vec::as_slice),
        Some(b"secret-token-value".as_slice())
    );
    drop(vault);

    let reopened = LocalSecretVault::open(dir.path(), Some(VaultKey::from_slice(&key_bytes)?))?;
    assert_eq!(
        reopened.get("provider:test")?.as_deref().map(Vec::as_slice),
        Some(b"secret-token-value".as_slice())
    );
    reopened.delete("provider:test")?;
    assert!(reopened.get("provider:test")?.is_none());
    drop(reopened);

    let wrong_key = VaultKey::generate()?;
    let vault_with_secret =
        LocalSecretVault::open(dir.path(), Some(VaultKey::from_slice(&key_bytes)?))?;
    vault_with_secret.put("provider:sealed", b"top-secret")?;
    drop(vault_with_secret);

    let wrong_open = LocalSecretVault::open(dir.path(), Some(wrong_key))?;
    assert_eq!(wrong_open.state(), bistre_crypto::VaultState::KeyMismatch);
    assert!(!wrong_open.contains("provider:sealed")?);
    assert!(wrong_open.get("provider:sealed").is_err());
    // Providing the right key at runtime unlocks the preserved vault without restart.
    assert_eq!(
        wrong_open.unlock(VaultKey::from_slice(&key_bytes)?)?,
        bistre_crypto::VaultState::Unlocked
    );
    assert_eq!(
        wrong_open
            .get("provider:sealed")?
            .as_deref()
            .map(Vec::as_slice),
        Some(b"top-secret".as_slice())
    );
    Ok(())
}

#[test]
fn snapshot_cipher_rejects_tamper_wrong_passphrase() -> TestResult {
    let passphrase = b"correct-horse-battery-staple";
    let plaintext = b"bistre-encrypted-snapshot-payload-v1";
    let envelope = encrypt_snapshot(passphrase, plaintext)?;
    assert!(envelope.starts_with(SNAPSHOT_MAGIC));

    let decrypted = decrypt_snapshot(passphrase, &envelope)?;
    assert_eq!(decrypted.as_slice(), plaintext);

    assert!(decrypt_snapshot(b"wrong-passphrase", &envelope).is_err());
    assert!(encrypt_snapshot(b"", plaintext).is_err());
    assert!(derive_snapshot_key(b"", &[1_u8; 16]).is_err());

    let mut tampered = envelope;
    if let Some(last) = tampered.last_mut() {
        *last ^= 0xFF;
    }
    assert!(decrypt_snapshot(passphrase, &tampered).is_err());

    assert!(SCRUBBED_EXACT_ENV_VARS.contains(&"BISTRE_VAULT_KEY"));
    assert!(SCRUBBED_ENV_SUFFIXES.contains(&"_API_KEY"));
    Ok(())
}

#[test]
fn open_regular_file_enforces_target_kind() -> TestResult {
    use bistre_crypto::fs_confinement::open_regular_file_nofollow;
    use std::io::Read;

    let dir = tempdir()?;
    let regular = dir.path().join("ok.bin");
    atomic_write_bytes(&regular, b"hello-sync")?;
    let (mut file, len) = open_regular_file_nofollow(&regular)?;
    let mut contents = [0_u8; 10];
    file.read_exact(&mut contents)?;
    assert_eq!(len, 10);
    assert_eq!(&contents, b"hello-sync");

    let missing_err = open_regular_file_nofollow(&dir.path().join("absent.bin"))
        .err()
        .map(|e| (e.key, e.detail_code));
    assert_eq!(
        missing_err,
        Some((
            DiagnosticKey::SyncFailed,
            Some("sync_att_missing".to_owned()),
        ))
    );

    let subdir = dir.path().join("nested_dir");
    std::fs::create_dir(&subdir)?;
    let dir_err = open_regular_file_nofollow(&subdir)
        .err()
        .map(|e| (e.key, e.detail_code));
    assert_eq!(
        dir_err,
        Some((
            DiagnosticKey::SyncFailed,
            Some("sync_att_not_file".to_owned()),
        ))
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::{PermissionsExt, symlink};
        use std::os::unix::net::UnixListener;

        let link = dir.path().join("link.bin");
        symlink(&regular, &link)?;
        let link_err = open_regular_file_nofollow(&link)
            .err()
            .map(|e| (e.key, e.detail_code));
        assert_eq!(
            link_err,
            Some((
                DiagnosticKey::SyncFailed,
                Some("sync_att_symlink".to_owned()),
            ))
        );

        let sock_path = dir.path().join("non_regular.sock");
        let _listener = UnixListener::bind(&sock_path)?;
        let sock_err = open_regular_file_nofollow(&sock_path)
            .err()
            .map(|e| (e.key, e.detail_code));
        assert_eq!(
            sock_err,
            Some((
                DiagnosticKey::SyncFailed,
                Some("sync_att_not_file".to_owned()),
            ))
        );

        let locked = dir.path().join("locked.bin");
        atomic_write_bytes(&locked, b"secret")?;
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000))?;
        let open_probe = std::fs::File::open(&locked);
        let unreadable_err = open_regular_file_nofollow(&locked)
            .err()
            .map(|e| (e.key, e.detail_code));
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o600))?;
        if open_probe.is_err() {
            assert_eq!(
                unreadable_err,
                Some((
                    DiagnosticKey::SyncFailed,
                    Some("sync_att_unreadable".to_owned()),
                ))
            );
        }
    }

    Ok(())
}

#[test]
fn final_path_resolves_opened_handle() -> TestResult {
    use bistre_crypto::fs_confinement::{
        ConfinedOpen, final_path_for_file, normalize_windows_verbatim, open_confined,
    };
    use std::path::Path;

    let dir = tempdir()?;
    let sub = dir.path().join("sub");
    std::fs::create_dir_all(&sub)?;
    let target = sub.join("hello.txt");
    atomic_write_bytes(&target, b"hello-confined")?;

    let (file, verified_rel) =
        open_confined(dir.path(), Path::new("sub/hello.txt"), ConfinedOpen::Read)?;
    let resolved = final_path_for_file(&file)?;
    let expected = normalize_windows_verbatim(std::fs::canonicalize(&target)?);
    assert_eq!(resolved, expected);
    assert_eq!(verified_rel, Path::new("sub").join("hello.txt"));
    Ok(())
}

#[test]
fn open_confined_rejects_workspace_symlinks() -> TestResult {
    use bistre_crypto::fs_confinement::{ConfinedOpen, open_confined};
    use std::io::ErrorKind;
    use std::path::Path;

    let dir = tempdir()?;
    let env_file = dir.path().join(".env");
    let sub = dir.path().join("real_sub");
    std::fs::create_dir_all(&sub)?;
    atomic_write_bytes(&env_file, b"SECRET=1")?;
    atomic_write_bytes(&sub.join("note.txt"), b"ok")?;

    let link_file = dir.path().join("readme_link.txt");
    let link_dir = dir.path().join("dir_link");
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&env_file, &link_file)?;
        std::os::unix::fs::symlink(&sub, &link_dir)?;
    }
    #[cfg(windows)]
    {
        if let Err(err) = std::os::windows::fs::symlink_file(&env_file, &link_file) {
            if err.raw_os_error() == Some(1314) {
                return Ok(());
            }
            return Err(err.into());
        }
        if let Err(err) = std::os::windows::fs::symlink_dir(&sub, &link_dir) {
            if err.raw_os_error() == Some(1314) {
                return Ok(());
            }
            return Err(err.into());
        }
    }

    let file_err = open_confined(dir.path(), Path::new("readme_link.txt"), ConfinedOpen::Read);
    assert_eq!(
        file_err.err().map(|e| e.kind()),
        Some(ErrorKind::PermissionDenied)
    );

    let dir_err = open_confined(
        dir.path(),
        Path::new("dir_link/note.txt"),
        ConfinedOpen::Read,
    );
    assert_eq!(
        dir_err.err().map(|e| e.kind()),
        Some(ErrorKind::PermissionDenied)
    );
    Ok(())
}

#[test]
fn resolve_confined_dir_canonicalizes_child_rejects_symlink_escape() -> TestResult {
    use bistre_crypto::fs_confinement::{normalize_windows_verbatim, resolve_confined_dir};
    use std::io::ErrorKind;
    use std::path::Path;

    let parent = tempdir()?;
    let outside = tempdir()?;
    let nested = parent.path().join("packages").join("api");
    std::fs::create_dir_all(&nested)?;

    let resolved = resolve_confined_dir(parent.path(), Path::new("packages/api"))?;
    let expected = normalize_windows_verbatim(std::fs::canonicalize(&nested)?);
    assert_eq!(resolved, expected);

    let escape_link = parent.path().join("escape");
    #[cfg(unix)]
    std::os::unix::fs::symlink(outside.path(), &escape_link)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(outside.path(), &escape_link) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let err = resolve_confined_dir(parent.path(), Path::new("escape"));
    assert_eq!(
        err.err().map(|e| e.kind()),
        Some(ErrorKind::PermissionDenied)
    );
    let abs_err = resolve_confined_dir(parent.path(), &escape_link);
    assert_eq!(
        abs_err.err().map(|e| e.kind()),
        Some(ErrorKind::PermissionDenied)
    );
    Ok(())
}

#[cfg(feature = "cap-fs")]
#[test]
fn rename_noreplace_in_dir_confines_moves_blocks_symlinks() -> TestResult {
    use bistre_crypto::fs_confinement::rename_noreplace_in_dir;
    use cap_std::ambient_authority;
    use cap_std::fs::Dir;
    use std::io::ErrorKind;
    use std::path::Path;

    let ws = tempdir()?;
    let outside = tempdir()?;
    atomic_write_bytes(&ws.path().join("src.txt"), b"payload")?;
    atomic_write_bytes(&ws.path().join("existing.txt"), b"keep")?;

    let dir = Dir::open_ambient_dir(ws.path(), ambient_authority())?;
    let clash = rename_noreplace_in_dir(&dir, Path::new("src.txt"), Path::new("existing.txt"));
    assert_eq!(
        clash.err().map(|e| e.kind()),
        Some(ErrorKind::AlreadyExists)
    );
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.path().join("existing.txt"), 16 * 1024 * 1024)?,
        "keep"
    );

    let escape_link = ws.path().join("escape_dir");
    #[cfg(unix)]
    std::os::unix::fs::symlink(outside.path(), &escape_link)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(outside.path(), &escape_link) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let escape_err = rename_noreplace_in_dir(
        &dir,
        Path::new("src.txt"),
        Path::new("escape_dir/moved.txt"),
    );
    assert_eq!(
        escape_err.err().map(|e| e.kind()),
        Some(ErrorKind::PermissionDenied)
    );
    assert!(std::fs::symlink_metadata(outside.path().join("moved.txt")).is_err());
    assert!(std::fs::symlink_metadata(ws.path().join("src.txt")).is_ok());

    rename_noreplace_in_dir(&dir, Path::new("src.txt"), Path::new("moved.txt"))?;
    assert!(std::fs::symlink_metadata(ws.path().join("src.txt")).is_err());
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.path().join("moved.txt"), 16 * 1024 * 1024)?,
        "payload"
    );
    Ok(())
}
