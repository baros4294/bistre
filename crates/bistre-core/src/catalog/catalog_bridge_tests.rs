use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::registry::{CatalogEntry, Modality, ModalitySet, ModelExtras, ModelRates};
use crate::{InProcessEngine, ProviderDialect, ProviderModelInfo};
use bistre_platform::http_clients;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_catalog_entry(id: &str) -> CatalogEntry {
    CatalogEntry {
        namespace: None,
        id: id.to_owned(),
        rates: ModelRates {
            input_per_mtok: 2_500_000,
            output_per_mtok: 10_000_000,
            context_tokens: Some(128_000),
            max_output_tokens: Some(16_384),
            reasoning: Some(true),
            input_modalities: Some(ModalitySet::of(&[
                Modality::Text,
                Modality::Image,
                Modality::File,
            ])),
            output_modalities: Some(ModalitySet::of(&[Modality::Text])),
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }
}

#[test]
fn provider_model_info_defaults_catalog_none() -> TestResult {
    let legacy_json = r#"{"id":"test-chat-model","display_name":"Test Chat"}"#;
    let decoded: ProviderModelInfo = serde_json::from_str(legacy_json)?;
    assert_eq!(decoded.id, "test-chat-model");
    assert_eq!(decoded.display_name, "Test Chat");
    assert_eq!(decoded.catalog, None);
    Ok(())
}

#[tokio::test]
async fn fetch_provider_models_enriches_known_catalog() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    engine
        .pricing()
        .publish(vec![sample_catalog_entry("test-vision-model")]);

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut req = [0_u8; 1024];
            let _read = sock.read(&mut req).await;
            let body = r#"{"data":[{"id":"test-vision-model"},{"id":"test-local-model"}]}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _write = sock.write_all(resp.as_bytes()).await;
        }
    });

    let custom = engine
        .create_provider(
            "Loopback Catalog".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "test-vision-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;

    let models = engine.fetch_provider_models(custom.id.clone()).await?;
    assert!(server.await.is_ok());

    let vision = models
        .iter()
        .find(|m| m.id == "test-vision-model")
        .ok_or("missing test-vision-model")?;
    let cat = vision.catalog.as_ref().ok_or("missing catalog metadata")?;
    assert_eq!(cat.context_window, Some(128_000));
    assert_eq!(cat.input_per_mtok_micros, Some(2_500_000));
    assert_eq!(cat.output_per_mtok_micros, Some(10_000_000));
    assert_eq!(cat.reasoning, Some(true));
    assert_eq!(cat.reads_images, Some(true));
    assert_eq!(cat.reads_pdf, Some(true));

    let local = models
        .iter()
        .find(|m| m.id == "test-local-model")
        .ok_or("missing test-local-model")?;
    assert_eq!(local.catalog, None);

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn resolve_model_catalog_batches_offline() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let mut settings = engine.load_settings().await?;
    settings.pricing_auto_refresh = false;
    engine.storage().save_settings(settings)?;
    engine
        .pricing()
        .publish(vec![sample_catalog_entry("test-reasoning-model")]);

    let resolved = engine
        .resolve_provider_model_catalog(
            "openai".to_owned(),
            vec![
                "test-reasoning-model".to_owned(),
                "test-local-model".to_owned(),
            ],
        )
        .await?;
    assert_eq!(resolved.len(), 1);
    let info = resolved
        .get("test-reasoning-model")
        .ok_or("missing resolved catalog info")?;
    assert_eq!(info.context_window, Some(128_000));
    assert_eq!(info.reasoning, Some(true));
    assert!(!resolved.contains_key("test-local-model"));

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn delete_provider_prunes_orphaned_prefs() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let custom = engine
        .create_provider(
            "Temp Provider".to_owned(),
            ProviderDialect::CustomOpenAi,
            "http://127.0.0.1:11434/v1".to_owned(),
            "test-local-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;

    let refs = serde_json::json!([
        {"provider_id": custom.id, "model_id": "test-local-model"},
        {"provider_id": "openai", "model_id": "test-chat-model"}
    ]);
    engine
        .set_kv_meta("settings.favorite_models".to_owned(), refs.to_string())
        .await?;
    engine
        .set_kv_meta("settings.recent_models".to_owned(), refs.to_string())
        .await?;

    engine.delete_provider(custom.id.clone()).await?;

    for key in ["settings.favorite_models", "settings.recent_models"] {
        let raw = engine
            .get_kv_meta(key.to_owned())
            .await?
            .ok_or("missing pruned kv key")?;
        let parsed: Vec<serde_json::Value> = serde_json::from_str(&raw)?;
        assert_eq!(parsed.len(), 1);
        assert_eq!(
            parsed
                .first()
                .and_then(|v| v.get("provider_id"))
                .and_then(serde_json::Value::as_str),
            Some("openai")
        );
    }

    engine.shutdown().await?;
    Ok(())
}

fn assert_runs_on_blocking_pool<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let (started_tx, started_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let blocker = crate::task_spawn::spawn_blocking_erased(move || {
            assert!(started_tx.send(()).is_ok(), "blocker must signal start");
            assert!(
                release_rx
                    .recv_timeout(std::time::Duration::from_secs(5))
                    .is_ok(),
                "async side must release blocking pool"
            );
        });
        started_rx.recv_timeout(std::time::Duration::from_secs(5))?;

        let mut fut = Box::pin(make_fut());
        let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
        let first_poll = std::pin::Pin::as_mut(&mut fut).poll(&mut cx);
        release_tx.send(())?;
        blocker.await?;

        assert!(
            matches!(first_poll, std::task::Poll::Pending),
            "catalog RPC completed inline on the async worker instead of offloading to the blocking pool"
        );
        Ok(fut.await)
    })
}

#[test]
fn fetch_lookup_model_catalog_offload_to_blocking_pool() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    engine
        .pricing()
        .publish(vec![sample_catalog_entry("test-vision-model")]);

    let missing_fetch = assert_runs_on_blocking_pool(|| {
        engine.fetch_provider_models_inner("missing-provider".to_owned())
    })?;
    let fetch_err = missing_fetch
        .err()
        .ok_or("expected StorageNotFound for missing provider")?;
    assert_eq!(
        fetch_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );

    let known = assert_runs_on_blocking_pool(|| {
        engine.lookup_model_catalog_info_inner("openai", "test-vision-model")
    })??
    .ok_or("expected catalog info for published model")?;
    assert_eq!(known.context_window, Some(128_000));
    assert_eq!(known.reasoning, Some(true));

    let missing_lookup = assert_runs_on_blocking_pool(|| {
        engine.lookup_model_catalog_info_inner("missing-provider", "test-vision-model")
    })?;
    let lookup_err = missing_lookup
        .err()
        .ok_or("expected not found for missing provider")?;
    assert_eq!(
        lookup_err.key,
        bistre_protocol::DiagnosticKey::StorageNotFound
    );
    Ok(())
}

#[tokio::test]
async fn lookup_model_catalog_info_exposes_modalities_tools_embeddings() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    engine.pricing().publish(vec![
        CatalogEntry {
            namespace: Some("openrouter".to_owned()),
            id: "vendor/omni-chat".to_owned(),
            rates: ModelRates {
                input_per_mtok: 2_000_000,
                output_per_mtok: 8_000_000,
                reasoning_per_mtok: Some(12_000_000),
                context_tokens: Some(200_000),
                max_output_tokens: Some(32_768),
                reasoning: Some(true),
                supports_tools: Some(true),
                input_modalities: Some(ModalitySet::of(&[
                    Modality::Text,
                    Modality::Image,
                    Modality::Audio,
                    Modality::Video,
                    Modality::File,
                ])),
                output_modalities: Some(ModalitySet::of(&[Modality::Text])),
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
        CatalogEntry {
            namespace: Some("openrouter".to_owned()),
            id: "vendor/embed-v1".to_owned(),
            rates: ModelRates {
                input_per_mtok: 100_000,
                output_per_mtok: 0,
                context_tokens: Some(8_192),
                input_modalities: Some(ModalitySet::of(&[Modality::Text])),
                output_modalities: Some(ModalitySet::of(&[Modality::Embedding])),
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
        CatalogEntry {
            namespace: Some("openrouter".to_owned()),
            id: "vendor/tts-v1".to_owned(),
            rates: ModelRates {
                input_modalities: Some(ModalitySet::of(&[Modality::Text])),
                output_modalities: Some(ModalitySet::of(&[Modality::Audio])),
                ..ModelRates::default()
            },
            extras: ModelExtras {
                voice: Some("alloy".to_owned()),
                ..ModelExtras::default()
            },
        },
        CatalogEntry {
            namespace: Some("openrouter".to_owned()),
            id: "vendor/video-v1".to_owned(),
            rates: ModelRates {
                input_modalities: Some(ModalitySet::of(&[Modality::Text, Modality::Image])),
                output_modalities: Some(ModalitySet::of(&[Modality::Video])),
                ..ModelRates::default()
            },
            extras: ModelExtras::default(),
        },
    ]);

    let omni = engine
        .lookup_model_catalog_info_inner("openai", "vendor/omni-chat")
        .await?
        .ok_or("missing omni-chat")?;
    assert_eq!(omni.reasoning, Some(true));
    assert_eq!(omni.supports_tools, Some(true));
    assert_eq!(omni.reasoning_per_mtok_micros, Some(12_000_000));
    assert_eq!(omni.reads_images, Some(true));
    assert_eq!(omni.reads_audio, Some(true));
    assert_eq!(omni.reads_video, Some(true));
    assert_eq!(omni.reads_pdf, Some(true));
    assert!(omni.writes_text);

    let embed = engine
        .lookup_model_catalog_info_inner("openai", "vendor/embed-v1")
        .await?
        .ok_or("missing embed-v1")?;
    assert!(embed.writes_embeddings);
    assert!(!embed.writes_text);
    assert_eq!(embed.context_window, Some(8_192));
    assert_eq!(embed.input_per_mtok_micros, Some(100_000));
    assert_eq!(embed.output_per_mtok_micros, None);

    let tts = engine
        .lookup_model_catalog_info_inner("openai", "vendor/tts-v1")
        .await?
        .ok_or("missing tts-v1")?;
    assert!(tts.writes_audio);
    assert!(!tts.writes_text);
    assert_eq!(tts.default_voice.as_deref(), Some("alloy"));

    let vid = engine
        .lookup_model_catalog_info_inner("openai", "vendor/video-v1")
        .await?
        .ok_or("missing video-v1")?;
    assert!(vid.writes_video);
    assert!(!vid.writes_text);

    engine.shutdown().await?;
    Ok(())
}
