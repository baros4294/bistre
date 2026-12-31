//! End-to-end vault lifecycle tests for `InProcessEngine`:
//! - locked startup -> `has_api_key == false` -> runtime `unlock_vault` -> `has_api_key == true`
//! - key mismatch preserves vault file without silent rename and requires confirmed `reset_vault`
//! - corrupt JSON and future `x2:` prefixes open degraded without aborting
//! - `data_wipe::run_pending` executes before vault key resolution so post-wipe writes survive

use base64::Engine as _;
use bistre_core::{InProcessEngine, data_wipe};
use bistre_crypto::{LOCAL_VAULT_FILE, VaultKey};
use bistre_protocol::atomic_io::atomic_write_bytes;
use bistre_protocol::{EngineEvent, ProviderDialect, VaultState};
use tempfile::TempDir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn key_bytes(byte: u8) -> Result<VaultKey, Box<dyn std::error::Error>> {
    Ok(VaultKey::from_slice(&[byte; 32])?)
}

fn key_b64(byte: u8) -> String {
    base64::engine::general_purpose::STANDARD.encode([byte; 32])
}

fn has_file_containing(dir: &std::path::Path, needle: &str) -> Result<bool, std::io::Error> {
    for entry in std::fs::read_dir(dir)? {
        if entry?.file_name().to_string_lossy().contains(needle) {
            return Ok(true);
        }
    }
    Ok(false)
}

async fn create_test_provider(
    engine: &InProcessEngine,
    name: &str,
    base_url: &str,
    api_key: &str,
) -> Result<bistre_protocol::ProviderProfile, Box<dyn std::error::Error>> {
    Ok(engine
        .create_provider(
            name.into(),
            ProviderDialect::Anthropic,
            base_url.into(),
            "test-chat-model".into(),
            String::new(),
            String::new(),
            Some(api_key.into()),
        )
        .await?)
}

#[cfg(not(windows))]
#[tokio::test]
async fn locked_startup_reports_unavailable_creds() -> TestResult {
    let dir = TempDir::new()?;

    let provider_id = {
        let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x11)?))?;
        assert_eq!(engine.health().await?.vault_state, VaultState::Unlocked);
        let provider = create_test_provider(
            &engine,
            "CustomVaultProvider",
            "https://api.openai.com/v1",
            "sk-runtime-unlock-test",
        )
        .await?;
        assert!(provider.has_api_key);
        provider.id
    };

    // Reopen without a key: vault is sealed and locked.
    let engine = InProcessEngine::open(dir.path(), None)?;
    assert_eq!(engine.health().await?.vault_state, VaultState::Locked);

    let providers = engine.list_providers().await?;
    let openai = providers
        .iter()
        .find(|p| p.id == provider_id)
        .ok_or("provider present")?;
    assert!(
        !openai.has_api_key,
        "locked vault must not report sealed API keys as available"
    );

    // Writing while locked fails closed.
    let err = engine
        .set_provider_api_key(openai.id.clone(), "sk-should-fail".into())
        .await
        .err()
        .ok_or("write must fail while locked")?;
    assert!(
        err.to_string().contains("vault_unavailable"),
        "expected vault_unavailable error, got: {err}"
    );

    // Runtime unlock without restarting transitions vault to Unlocked.
    assert_eq!(
        engine.unlock_vault(Some(key_b64(0x11))).await?,
        VaultState::Unlocked
    );
    assert_eq!(engine.health().await?.vault_state, VaultState::Unlocked);

    let providers_after = engine.list_providers().await?;
    let openai_after = providers_after
        .iter()
        .find(|p| p.id == provider_id)
        .ok_or("provider present")?;
    assert!(
        openai_after.has_api_key,
        "provider must immediately report has_api_key=true after runtime unlock"
    );
    let keys = engine
        .get_provider_api_keys(openai_after.id.clone())
        .await?;
    assert_eq!(keys, vec!["sk-runtime-unlock-test".to_string()]);
    Ok(())
}

#[tokio::test]
async fn key_mismatch_preserves_vault_needs_reset() -> TestResult {
    let dir = TempDir::new()?;

    {
        let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x22)?))?;
        create_test_provider(
            &engine,
            "Anthropic",
            "https://api.anthropic.com",
            "sk-ant-mismatch-test",
        )
        .await?;
    }

    // Reopen with wrong key -> KeyMismatch without silent rename.
    let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x33)?))?;
    assert_eq!(engine.health().await?.vault_state, VaultState::KeyMismatch);
    assert!(
        std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_ok(),
        "original vault file must be preserved on key mismatch"
    );
    assert!(
        !has_file_containing(dir.path(), ".key-mismatch-")?,
        "must not silently rename on open"
    );

    // Unconfirmed reset fails closed.
    assert!(
        engine
            .reset_vault(false, Some(key_b64(0x33)))
            .await
            .is_err()
    );

    // Confirmed reset archives the mismatched file and resets to Unlocked.
    let mut events = engine.subscribe_events();
    assert_eq!(
        engine.reset_vault(true, Some(key_b64(0x33))).await?,
        VaultState::Unlocked
    );
    let event = events.try_recv()?;
    assert!(matches!(
        event,
        EngineEvent::ContextStateInvalidated {
            thread_id: None,
            domain,
        } if domain == "vault"
    ));
    assert!(
        has_file_containing(dir.path(), ".key-mismatch-")?,
        "confirmed reset must archive old vault file"
    );
    Ok(())
}

#[tokio::test]
async fn corrupt_json_future_prefix_open_degraded() -> TestResult {
    for (label, content) in [
        ("corrupt_json", "{not valid json"),
        (
            "future_check_prefix",
            r#"{"__bistre_vault_check__":"x2:future_payload"}"#,
        ),
        (
            "future_entry_prefix",
            r#"{"provider.openai":"x2:future_payload"}"#,
        ),
    ] {
        let dir = TempDir::new()?;
        atomic_write_bytes(&dir.path().join(LOCAL_VAULT_FILE), content.as_bytes())?;

        let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x44)?))?;
        assert_eq!(
            engine.health().await?.vault_state,
            VaultState::Corrupt,
            "case {label} should enter Corrupt"
        );

        assert_eq!(
            engine.reset_vault(true, Some(key_b64(0x44))).await?,
            VaultState::Unlocked
        );
    }
    Ok(())
}

#[tokio::test]
async fn pending_wipe_clears_vault_before_reopen() -> TestResult {
    let dir = TempDir::new()?;
    {
        let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x55)?))?;
        let seeded = create_test_provider(
            &engine,
            "BeforeWipe",
            "https://api.openai.com/v1",
            "sk-pre-wipe-secret",
        )
        .await?;
        assert!(seeded.has_api_key);
        engine.request_data_wipe().await?;
        assert!(engine.data_wipe_pending().await?);
    }

    assert!(std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_ok());
    assert!(data_wipe::run_pending(dir.path())?);
    assert!(std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_err());
    assert!(std::fs::symlink_metadata(dir.path().join("bistre_vault.salt")).is_err());

    // After wipe, opening with a fresh key succeeds and persists cleanly.
    let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x66)?))?;
    assert_eq!(engine.health().await?.vault_state, VaultState::Unlocked);
    let provider = create_test_provider(
        &engine,
        "Fresh",
        "https://api.openai.com/v1",
        "sk-post-wipe-secret",
    )
    .await?;
    assert!(provider.has_api_key);
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn corrupt_local_key_recovers_after_confirmed_reset() -> TestResult {
    for (label, corrupt_bytes) in [
        ("empty_key", &b""[..]),
        ("short_key", &b"too-short-key"[..]),
    ] {
        let dir = TempDir::new()?;
        let key_path = dir.path().join("bistre_vault.key");

        // Seed a vault sealed with a valid local key, then corrupt the key file.
        {
            let key = bistre_core::vault_key::resolve_vault_key(dir.path()).await;
            let engine = InProcessEngine::open(dir.path(), key)?;
            create_test_provider(
                &engine,
                "BeforeCorrupt",
                "https://api.openai.com/v1",
                "sk-before-corrupt",
            )
            .await?;
        }
        atomic_write_bytes(&key_path, corrupt_bytes)?;

        // Reopening with a corrupt key file resolves None and leaves the vault Locked.
        let startup_key = bistre_core::vault_key::resolve_vault_key(dir.path()).await;
        assert!(
            startup_key.is_none(),
            "case {label} should fail to resolve corrupt local key"
        );
        let engine = InProcessEngine::open(dir.path(), startup_key)?;
        assert_eq!(
            engine.health().await?.vault_state,
            VaultState::Locked,
            "case {label} should open Locked"
        );

        // Confirmed reset archives the old vault, deletes the corrupt key, and unlocks.
        assert_eq!(
            engine.reset_vault(true, None).await?,
            VaultState::Unlocked,
            "case {label} should unlock after confirmed reset"
        );
        assert_eq!(
            engine.health().await?.vault_state,
            VaultState::Unlocked,
            "case {label} health should report Unlocked after reset"
        );
        assert_eq!(
            bistre_protocol::read_bounded_bytes(&key_path, 16 * 1024 * 1024)?.len(),
            32,
            "case {label} should regenerate a 32-byte local key"
        );

        let provider = create_test_provider(
            &engine,
            "AfterReset",
            "https://api.openai.com/v1",
            "sk-after-reset-secret",
        )
        .await?;
        assert!(provider.has_api_key);
        drop(engine);

        // Reopen with the regenerated local key and verify secret round-trip persistence.
        let reopened_key = bistre_core::vault_key::resolve_vault_key(dir.path()).await;
        let reopened = InProcessEngine::open(dir.path(), reopened_key)?;
        assert_eq!(reopened.health().await?.vault_state, VaultState::Unlocked);
        let keys = reopened.get_provider_api_keys(provider.id).await?;
        assert_eq!(keys, vec!["sk-after-reset-secret".to_string()]);
    }
    Ok(())
}

#[tokio::test]
async fn cold_boot_snapshot_hydrates_configured_provider_preserves() -> TestResult {
    let dir = TempDir::new()?;
    let make_key = || -> Result<Option<VaultKey>, Box<dyn std::error::Error>> {
        if cfg!(windows) {
            Ok(None)
        } else {
            Ok(Some(key_bytes(0x55)?))
        }
    };

    // Fresh install: boot_snapshot reports unconfigured providers without creating a vault file.
    {
        let key = make_key()?;
        let has_key = key.is_some();
        let engine = InProcessEngine::open(dir.path(), key)?;
        let snap = engine.boot_snapshot(20).await?;
        assert_eq!(snap.health.vault_state, VaultState::Unlocked);
        assert!(
            snap.providers
                .iter()
                .all(|p| !p.has_api_key && p.key_hint.is_empty()),
            "fresh install must report unconfigured providers for onboarding"
        );
        assert!(
            !bistre_crypto::vault_file_exists_for_key(dir.path(), has_key),
            "fresh boot_snapshot must not eagerly create a vault file"
        );

        let saved = engine
            .set_provider_api_key("openai".to_owned(), "sk-cold-boot-configured".to_owned())
            .await?;
        assert!(saved.has_api_key);
        assert_ne!(saved.key_hint, "");
    }

    // Reopen fresh engine (lazy vault uninitialized) and call boot_snapshot directly.
    let reopened = InProcessEngine::open(dir.path(), make_key()?)?;
    let snap = reopened.boot_snapshot(20).await?;
    assert_eq!(snap.health.vault_state, VaultState::Unlocked);
    let openai = snap
        .providers
        .iter()
        .find(|p| p.id == "openai")
        .ok_or("openai provider present in boot_snapshot")?;
    assert!(
        openai.has_api_key,
        "cold boot_snapshot must hydrate configured provider API key from active vault"
    );
    assert_ne!(openai.key_hint, "");
    Ok(())
}

#[cfg(not(windows))]
#[tokio::test]
async fn concurrent_unlock_preserves_unlocked_vault() -> TestResult {
    let dir = TempDir::new()?;
    let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x77)?))?;
    let provider = create_test_provider(
        &engine,
        "ConcurrentVault",
        "https://api.openai.com/v1",
        "sk-concurrent-guard",
    )
    .await?;

    let (health_res, ok_unlock, bad_unlock) = tokio::join!(
        engine.health(),
        engine.unlock_vault(Some(key_b64(0x77))),
        engine.unlock_vault(Some(key_b64(0x88))),
    );
    assert_eq!(health_res?.vault_state, VaultState::Unlocked);
    assert_eq!(ok_unlock?, VaultState::Unlocked);
    assert!(bad_unlock.is_err());
    assert_eq!(engine.health().await?.vault_state, VaultState::Unlocked);

    let keys = engine.get_provider_api_keys(provider.id).await?;
    assert_eq!(keys, vec!["sk-concurrent-guard".to_string()]);
    Ok(())
}
