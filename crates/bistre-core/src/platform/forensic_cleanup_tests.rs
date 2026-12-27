use std::pin::Pin;
use std::sync::mpsc;
use std::task::{Context, Poll, Waker};
use std::time::Duration;

use bistre_protocol::ProviderDialect;
use bistre_protocol::token_count_wire::TokenCountCacheKey;
use serde_json::json;
use tempfile::tempdir;

use crate::{InProcessEngine, VaultKey};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn assert_offloaded_with_check<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
    while_blocked: impl FnOnce() -> TestResult,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let (started_tx, started_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let blocker = crate::task_spawn::spawn_blocking_erased(move || {
            assert!(started_tx.send(()).is_ok(), "blocker must signal start");
            assert!(
                release_rx.recv_timeout(Duration::from_secs(5)).is_ok(),
                "async side must release blocking pool"
            );
        });
        started_rx.recv_timeout(Duration::from_secs(5))?;

        let mut fut = Box::pin(make_fut());
        let mut cx = Context::from_waker(Waker::noop());
        let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
        let check_res = while_blocked();
        release_tx.send(())?;
        blocker.await?;
        check_res?;

        assert!(
            matches!(first_poll, Poll::Pending),
            "delete_provider_inner must offload to the blocking pool instead of running inline"
        );
        Ok(fut.await)
    })
}

#[test]
fn delete_provider_inner_offloads_storage_vault_and_cleanup_to_blocking_pool() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    let provider = engine.storage.create_provider(
        "Offload Delete",
        ProviderDialect::CustomOpenAi,
        "http://127.0.0.1:11434/v1",
        "test-local-model",
        "",
        "",
    )?;
    engine
        .vault()
        .put(&InProcessEngine::vault_key(&provider.id), b"sk-test-key")?;
    engine.storage.set_kv_meta(
        format!("provider.adv:{}", provider.id),
        r#"{"allowInsecureHttp":true}"#.to_owned(),
    )?;
    let refs = json!([
        {"provider_id": provider.id, "model_id": "test-local-model"},
        {"provider_id": "openai", "model_id": "test-chat-model", "custom_meta": {"pinned": true, "rank": 7}}
    ]);
    engine
        .storage
        .set_kv_meta("settings.favorite_models".to_owned(), refs.to_string())?;
    let mut settings = engine.storage.load_settings()?;
    settings.active_provider_id.clone_from(&provider.id);
    settings.active_model_id = "test-local-model".to_owned();
    engine.storage.save_settings(settings)?;

    let cache_key = TokenCountCacheKey::from_request(
        ProviderDialect::CustomOpenAi,
        &provider.id,
        "test-local-model",
        br#"{"model":"test-local-model"}"#,
    );
    engine.exact_token_cache.insert(cache_key.clone(), 42);

    assert_offloaded_with_check(
        || engine.delete_provider_inner(provider.id.clone()),
        || {
            assert_eq!(
                engine.exact_token_cache.get(&cache_key),
                Some(42),
                "cache invalidation must not happen inline before blocking pool runs"
            );
            Ok(())
        },
    )??;

    assert!(engine.storage.get_provider(&provider.id)?.is_none());
    assert!(
        !engine
            .vault()
            .contains(&InProcessEngine::vault_key(&provider.id))?
    );
    assert_eq!(engine.exact_token_cache.get(&cache_key), None);
    assert!(
        engine
            .storage
            .get_kv_meta(&format!("provider.adv:{}", provider.id))?
            .is_none()
    );
    let after_settings = engine.storage.load_settings()?;
    assert_eq!(after_settings.active_provider_id, "");
    assert_eq!(after_settings.active_model_id, "");
    let fav_raw = engine
        .storage
        .get_kv_meta("settings.favorite_models")?
        .ok_or("missing pruned favorite_models")?;
    let favs: Vec<serde_json::Value> = serde_json::from_str(&fav_raw)?;
    assert_eq!(favs.len(), 1);
    assert_eq!(
        favs.first().and_then(|v| v.get("custom_meta")),
        Some(&json!({"pinned": true, "rank": 7}))
    );
    Ok(())
}
