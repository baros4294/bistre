//! End-to-end vault lifecycle tests for `InProcessEngine`:
//! - locked startup -> `has_api_key == false` -> runtime `unlock_vault` -> `has_api_key == true`
//! - key mismatch preserves vault file without silent rename and requires confirmed `reset_vault`
//! - corrupt JSON and future `x2:` prefixes open degraded without aborting
//! - `data_wipe::run_pending` executes before vault key resolution so post-wipe writes survive

use base64::Engine as _;
use bistre_core::{InProcessEngine, data_wipe};
use bistre_crypto::{LOCAL_VAULT_FILE, VaultKey};
use bistre_protocol::{ProviderDialect, VaultState};
use tempfile::TempDir;

fn key_bytes(byte: u8) -> VaultKey {
    VaultKey::from_slice(&[byte; 32]).expect("key")
}

fn key_b64(byte: u8) -> String {
    base64::engine::general_purpose::STANDARD.encode([byte; 32])
}

#[tokio::test]
async fn locked_startup_reports_unavailable_credentials_until_runtime_unlock() {
    let dir = TempDir::new().expect("tempdir");

    let provider_id = {
        let engine =
            InProcessEngine::open(dir.path(), Some(key_bytes(0x11))).expect("open unlocked");
        assert_eq!(
            engine.health().await.expect("health").vault_state,
            VaultState::Unlocked
        );
        let provider = engine
            .create_provider(
                "CustomVaultProvider".into(),
                ProviderDialect::Anthropic,
                "https://api.openai.com/v1".into(),
                "test-chat-model".into(),
                String::new(),
                String::new(),
                Some("sk-runtime-unlock-test".into()),
            )
            .await
            .expect("create provider with key");
        assert!(provider.has_api_key);
        provider.id
    };

    // Reopen without a key: vault is sealed and locked.
    let engine = InProcessEngine::open(dir.path(), None).expect("open locked");
    let health = engine.health().await.expect("health locked");
    assert_eq!(health.vault_state, VaultState::Locked);

    let providers = engine
        .list_providers()
        .await
        .expect("list providers while locked");
    let openai = providers
        .iter()
        .find(|p| p.id == provider_id)
        .expect("provider present");
    assert!(
        !openai.has_api_key,
        "locked vault must not report sealed API keys as available"
    );

    // Writing while locked fails closed.
    let err = engine
        .set_provider_api_key(openai.id.clone(), "sk-should-fail".into())
        .await
        .expect_err("write must fail while locked");
    assert!(
        err.to_string().contains("vault_unavailable"),
        "expected vault_unavailable error, got: {err}"
    );

    // Runtime unlock without restarting transitions vault to Unlocked.
    let state = engine
        .unlock_vault(Some(key_b64(0x11)))
        .await
        .expect("unlock_vault");
    assert_eq!(state, VaultState::Unlocked);
    assert_eq!(
        engine.health().await.expect("health unlocked").vault_state,
        VaultState::Unlocked
    );

    let providers_after = engine
        .list_providers()
        .await
        .expect("list providers after unlock");
    let openai_after = providers_after
        .iter()
        .find(|p| p.id == provider_id)
        .expect("provider present");
    assert!(
        openai_after.has_api_key,
        "provider must immediately report has_api_key=true after runtime unlock"
    );
    let keys = engine
        .get_provider_api_keys(openai_after.id.clone())
        .await
        .expect("read keys after unlock");
    assert_eq!(keys, vec!["sk-runtime-unlock-test".to_string()]);
}

#[tokio::test]
async fn key_mismatch_preserves_vault_and_requires_confirmed_reset() {
    let dir = TempDir::new().expect("tempdir");

    {
        let engine =
            InProcessEngine::open(dir.path(), Some(key_bytes(0x22))).expect("open initial");
        engine
            .create_provider(
                "Anthropic".into(),
                ProviderDialect::Anthropic,
                "https://api.anthropic.com".into(),
                "test-chat-model".into(),
                String::new(),
                String::new(),
                Some("sk-ant-mismatch-test".into()),
            )
            .await
            .expect("create provider");
    }

    // Reopen with wrong key -> KeyMismatch without silent rename.
    let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x33)))
        .expect("open with wrong key should not abort");
    assert_eq!(
        engine.health().await.expect("health").vault_state,
        VaultState::KeyMismatch
    );
    assert!(
        std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_ok(),
        "original vault file must be preserved on key mismatch"
    );
    let has_silent_archive = std::fs::read_dir(dir.path())
        .expect("read_dir")
        .filter_map(Result::ok)
        .any(|e| e.file_name().to_string_lossy().contains(".key-mismatch-"));
    assert!(!has_silent_archive, "must not silently rename on open");

    // Unconfirmed reset fails closed.
    assert!(
        engine
            .reset_vault(false, Some(key_b64(0x33)))
            .await
            .is_err()
    );

    // Confirmed reset archives the mismatched file and resets to Unlocked.
    let state = engine
        .reset_vault(true, Some(key_b64(0x33)))
        .await
        .expect("confirmed reset");
    assert_eq!(state, VaultState::Unlocked);
    let has_archive = std::fs::read_dir(dir.path())
        .expect("read_dir")
        .filter_map(Result::ok)
        .any(|e| e.file_name().to_string_lossy().contains(".key-mismatch-"));
    assert!(has_archive, "confirmed reset must archive old vault file");
}

#[tokio::test]
async fn corrupt_json_and_future_prefix_open_degraded_without_aborting() {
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
        let dir = TempDir::new().expect("tempdir");
        std::fs::write(dir.path().join(LOCAL_VAULT_FILE), content).expect("write vault");

        let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x44)))
            .expect("open degraded must not abort");
        assert_eq!(
            engine.health().await.expect("health").vault_state,
            VaultState::Corrupt,
            "case {label} should enter Corrupt"
        );

        let state = engine
            .reset_vault(true, Some(key_b64(0x44)))
            .await
            .expect("quarantine and reset");
        assert_eq!(state, VaultState::Unlocked);
    }
}

#[tokio::test]
async fn pending_data_wipe_clears_vault_before_reopen() {
    let dir = TempDir::new().expect("tempdir");
    {
        let engine =
            InProcessEngine::open(dir.path(), Some(key_bytes(0x55))).expect("open initial");
        engine.request_data_wipe().await.expect("request wipe");
        assert!(engine.data_wipe_pending().await.expect("wipe pending"));
    }

    assert!(std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_ok());
    assert!(data_wipe::run_pending(dir.path()).expect("run_pending"));
    assert!(std::fs::symlink_metadata(dir.path().join(LOCAL_VAULT_FILE)).is_err());
    assert!(std::fs::symlink_metadata(dir.path().join("bistre_vault.salt")).is_err());

    // After wipe, opening with a fresh key succeeds and persists cleanly.
    let engine = InProcessEngine::open(dir.path(), Some(key_bytes(0x66))).expect("open after wipe");
    assert_eq!(
        engine.health().await.expect("health").vault_state,
        VaultState::Unlocked
    );
    let provider = engine
        .create_provider(
            "Fresh".into(),
            ProviderDialect::Anthropic,
            "https://api.openai.com/v1".into(),
            "test-chat-model".into(),
            String::new(),
            String::new(),
            Some("sk-post-wipe-secret".into()),
        )
        .await
        .expect("create provider after wipe");
    assert!(provider.has_api_key);
}
