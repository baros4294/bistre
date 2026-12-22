use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::http_clients;
use crate::registry::{CatalogEntry, Modality, ModalitySet, ModelExtras, ModelRates};
use crate::{InProcessEngine, ProviderDialect, ProviderModelInfo};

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
fn provider_model_info_defaults_missing_catalog_to_none() -> TestResult {
    let legacy_json = r#"{"id":"test-chat-model","display_name":"Test Chat"}"#;
    let decoded: ProviderModelInfo = serde_json::from_str(legacy_json)?;
    assert_eq!(decoded.id, "test-chat-model");
    assert_eq!(decoded.display_name, "Test Chat");
    assert_eq!(decoded.catalog, None);
    Ok(())
}

#[tokio::test]
async fn fetch_provider_models_enriches_catalog_and_omits_unknown() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    engine
        .pricing
        .publish(vec![sample_catalog_entry("test-vision-model")]);

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = tokio::spawn(async move {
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
async fn resolve_provider_model_catalog_batches_offline_with_auto_refresh_off() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let mut settings = engine.load_settings().await?;
    settings.pricing_auto_refresh = false;
    engine.save_settings(settings).await?;
    engine
        .pricing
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
async fn delete_provider_prunes_orphaned_favorites_and_recents() -> TestResult {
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
