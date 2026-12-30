//! Media-only models through a paid provider (`paid.test` resolves to a `MockServer`).

use base64::Engine as _;
use bistre_protocol::{DiagnosticKey, NodeRole, ProviderDialect};
use serde_json::json;

use super::*;
use crate::registry::{CatalogEntry, ModalitySet};
use crate::test_support::{MockServer, Scripted};
use crate::wallet_flow_tests::{TestResult, paid_chat, run_diagnostics, set_daily_ceiling};

const PNG: &[u8] = b"\x89PNG\r\n\x1a\ngenerated";
const MP4: &[u8] = b"\x00\x00\x00\x18ftypisom-video";

fn catalog(model: &str, rates: ModelRates) -> Vec<CatalogEntry> {
    vec![CatalogEntry {
        namespace: None,
        id: model.to_owned(),
        rates,
        extras: crate::registry::ModelExtras::default(),
    }]
}

fn writes(out: &[Modality]) -> ModalitySet {
    ModalitySet::of(out)
}

async fn reply_attachments(
    chat: &crate::wallet_flow_tests::PaidChat,
) -> Result<Vec<StoredAttachment>, Box<dyn std::error::Error>> {
    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    let reply = nodes
        .iter()
        .rev()
        .find(|n| n.role == NodeRole::Assistant)
        .ok_or("no reply")?;
    Ok(crate::attachments::parse_node_attachments(
        reply.provider_meta_json.as_deref(),
    ))
}

#[test]
fn a_model_that_writes_no_text_takes_its_media_route() {
    let rates = |out: &[Modality]| ModelRates {
        output_modalities: Some(writes(out)),
        ..ModelRates::default()
    };
    let route = |d, r: &ModelRates| MediaRoute::of(d, Some(r));
    let custom = ProviderDialect::CustomOpenAi;
    assert_eq!(
        route(custom, &rates(&[Modality::Image])),
        Some(MediaRoute::Image)
    );
    assert_eq!(
        route(custom, &rates(&[Modality::Video, Modality::Image])),
        Some(MediaRoute::Video)
    );
    assert_eq!(
        route(custom, &rates(&[Modality::Audio])),
        Some(MediaRoute::Speech)
    );
    assert_eq!(
        route(custom, &rates(&[Modality::Image, Modality::Text])),
        None
    );
    assert_eq!(MediaRoute::of(custom, Some(&ModelRates::default())), None);
    assert_eq!(MediaRoute::of(custom, None), None);
    // Gemini image models answer in chat; Gemini video and speech have their own APIs.
    let gemini = ProviderDialect::GoogleGemini;
    assert_eq!(route(gemini, &rates(&[Modality::Image])), None);
    assert_eq!(
        route(gemini, &rates(&[Modality::Video])),
        Some(MediaRoute::Video)
    );
    assert_eq!(
        route(ProviderDialect::Anthropic, &rates(&[Modality::Image])),
        None
    );
}

#[test]
fn a_speaking_openai_model_goes_through_chat_completions() {
    let provider = crate::test_support::provider(ProviderDialect::OpenAi, "");
    let speaks = ModelRates {
        output_modalities: Some(writes(&[Modality::Text, Modality::Audio])),
        ..ModelRates::default()
    };
    let wired = chat_wire_for(provider.clone(), Some(&speaks));
    assert_eq!(wired.dialect, ProviderDialect::CustomOpenAi);
    assert_eq!(wired.base_url, ProviderDialect::OpenAi.default_base_url());
    assert_eq!(
        chat_wire_for(provider, None).dialect,
        ProviderDialect::OpenAi
    );
}

#[tokio::test]
async fn an_image_model_reply_is_a_stored_picture_billed_at_the_catalog_price() -> TestResult {
    let reply =
        json!({"data": [{"b64_json": base64::engine::general_purpose::STANDARD.encode(PNG)}]});
    let server = MockServer::start(vec![Scripted::json(200, &reply)]).await?;
    let chat = paid_chat(&server, "painter").await?;
    chat.engine.pricing().publish(catalog(
        "painter",
        ModelRates {
            output_modalities: Some(writes(&[Modality::Image])),
            per_image_micros: Some(40_000),
            ..ModelRates::default()
        },
    ));
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "a red fox".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(diags.is_empty(), "{diags:?}");

    let requests = server.finish().await;
    let sent = requests.first().ok_or("no request")?;
    assert_eq!(sent.path, "/v1/images/generations");
    assert_eq!(sent.header("authorization"), Some("Bearer sk-test"));
    assert_eq!(sent.body_json()?.get("prompt"), Some(&json!("a red fox")));

    let atts = reply_attachments(&chat).await?;
    assert_eq!(atts.len(), 1);
    let att = atts.first().ok_or("no attachment")?;
    assert_eq!(att.mime_type, "image/png");
    let stored = crate::attachments::read_attachment_bytes(chat.dir.path(), att, 1024);
    assert_eq!(stored.as_deref(), Some(PNG));
    assert_eq!(
        chat.engine
            .thread_spend_micros(chat.thread_id.clone())
            .await?
            .as_micros(),
        40_000
    );
    Ok(())
}

/// An `OpenAI`-shaped provider without `/videos` is asked on the task API; the job is polled
/// until done, its file downloaded with the key, and the provider's own cost booked.
#[tokio::test]
async fn a_video_job_is_polled_downloaded_and_billed() -> TestResult {
    // The finished job names a file on the provider's own host (`paid.test`).
    let server = MockServer::start_with(|port| {
        let video_url = format!("http://paid.test:{port}/v1/files/v.mp4");
        vec![
            Scripted::status(404),
            Scripted::json(200, &json!({"id": "task-1", "status": "queued"})),
            Scripted::json(
                200,
                &json!({"id": "task-1", "status": "succeeded", "content": {"video_url": video_url}, "usage": {"cost": "0.5"}}),
            ),
            Scripted::bytes(MP4),
        ]
    })
    .await?;
    let chat = paid_chat(&server, "filmer").await?;
    chat.engine.pricing().publish(catalog(
        "filmer",
        ModelRates {
            output_modalities: Some(writes(&[Modality::Video])),
            per_video_second_micros: Some(100_000),
            max_video_seconds: Some(10),
            ..ModelRates::default()
        },
    ));
    set_daily_ceiling(&chat.engine, 5_000_000).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "waves at dusk".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(diags.is_empty(), "{diags:?}");

    let paths: Vec<_> = server
        .finish()
        .await
        .into_iter()
        .map(|r| {
            let auth = r.header("authorization").map(ToOwned::to_owned);
            (r.method, r.path, auth)
        })
        .collect();
    let key = Some("Bearer sk-test".to_owned());
    assert_eq!(
        paths,
        vec![
            ("POST".to_owned(), "/v1/videos".to_owned(), key.clone()),
            (
                "POST".to_owned(),
                "/v1/contents/generations/tasks".to_owned(),
                key.clone()
            ),
            (
                "GET".to_owned(),
                "/v1/contents/generations/tasks/task-1".to_owned(),
                key.clone()
            ),
            ("GET".to_owned(), "/v1/files/v.mp4".to_owned(), key),
        ]
    );
    let atts = reply_attachments(&chat).await?;
    assert_eq!(
        atts.first().map(|a| a.mime_type.as_str()),
        Some("video/mp4")
    );
    assert_eq!(
        chat.engine
            .thread_spend_micros(chat.thread_id.clone())
            .await?
            .as_micros(),
        500_000,
        "the provider's reported cost replaces the 1 USD bound"
    );
    Ok(())
}

/// A video job whose wait broke is kept, booked once: Try again on the same message polls
/// that job instead of paying for a new one, and the day's spend counts it once.
#[tokio::test]
async fn try_again_fetches_a_broken_video_job_instead_of_paying_again() -> TestResult {
    let server = MockServer::start_with(|port| {
        let video_url = format!("http://paid.test:{port}/v1/files/v.mp4");
        vec![
            Scripted::json(200, &json!({"id": "vid-1", "status": "queued"})),
            Scripted::status(500),
            Scripted::json(
                200,
                &json!({"id": "vid-1", "status": "completed", "urls": [video_url]}),
            ),
            Scripted::bytes(MP4),
        ]
    })
    .await?;
    let chat = paid_chat(&server, "filmer").await?;
    chat.engine.pricing().publish(catalog(
        "filmer",
        ModelRates {
            output_modalities: Some(writes(&[Modality::Video])),
            per_video_second_micros: Some(100_000),
            max_video_seconds: Some(10),
            ..ModelRates::default()
        },
    ));
    set_daily_ceiling(&chat.engine, 5_000_000).await?;
    let mut rx = chat.engine.subscribe_events();
    let user = chat
        .engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "waves at dusk".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(
        diags.iter().any(|(_, d)| d
            .as_deref()
            .is_some_and(|d| d.starts_with("media_http_500"))),
        "{diags:?}"
    );
    chat.engine
        .regenerate_reply(chat.thread_id.clone(), user.id)
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(diags.is_empty(), "{diags:?}");
    let paths: Vec<_> = server
        .finish()
        .await
        .into_iter()
        .map(|r| (r.method, r.path))
        .collect();
    let poll = ("GET".to_owned(), "/v1/videos/vid-1".to_owned());
    assert_eq!(
        paths,
        vec![
            ("POST".to_owned(), "/v1/videos".to_owned()),
            poll.clone(),
            poll,
            ("GET".to_owned(), "/v1/files/v.mp4".to_owned()),
        ]
    );
    assert_eq!(
        reply_attachments(&chat)
            .await?
            .first()
            .map(|a| a.mime_type.as_str()),
        Some("video/mp4")
    );
    assert_eq!(
        chat.engine
            .thread_spend_micros(chat.thread_id.clone())
            .await?
            .as_micros(),
        1_000_000,
        "the job is billed once, at its reservation"
    );
    Ok(())
}

#[tokio::test]
async fn an_unpriced_media_model_is_not_sent_under_a_cap() -> TestResult {
    let server = MockServer::start(vec![Scripted::status(500)]).await?;
    let chat = paid_chat(&server, "painter").await?;
    chat.engine.pricing().publish(catalog(
        "painter",
        ModelRates {
            output_modalities: Some(writes(&[Modality::Image])),
            ..ModelRates::default()
        },
    ));
    set_daily_ceiling(&chat.engine, 5_000_000).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "a fox".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::WalletPriceUnknown),
        "{diags:?}"
    );
    assert!(server.finish().await.is_empty(), "nothing was sent");
    Ok(())
}

/// A chat model that also draws: the request asks for images, and the streamed picture is
/// stored on the reply beside its text.
#[tokio::test]
async fn a_chat_reply_keeps_the_pictures_it_streamed() -> TestResult {
    let url = format!(
        "data:image/png;base64,{}",
        base64::engine::general_purpose::STANDARD.encode(PNG)
    );
    let text = json!({"choices": [{"delta": {"content": "Here you go."}}]});
    let image = json!({"choices": [{"delta": {"images": [{"type": "image_url", "image_url": {"url": url}}]}, "finish_reason": "stop"}]});
    let server = MockServer::start(vec![Scripted::sse(format!(
        "data: {text}\n\ndata: {image}\n\ndata: [DONE]\n\n"
    ))])
    .await?;
    let chat = paid_chat(&server, "chat-painter").await?;
    chat.engine.pricing().publish(catalog(
        "chat-painter",
        ModelRates {
            input_per_mtok: 1,
            output_per_mtok: 1,
            output_modalities: Some(writes(&[Modality::Text, Modality::Image])),
            ..ModelRates::default()
        },
    ));
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "draw a fox".to_owned())
        .await?;
    run_diagnostics(&mut rx, &chat.thread_id).await?;
    let body = server
        .finish()
        .await
        .first()
        .ok_or("no request")?
        .body_json()?;
    assert_eq!(body.get("modalities"), Some(&json!(["image", "text"])));
    let atts = reply_attachments(&chat).await?;
    assert_eq!(
        atts.first().map(|a| a.mime_type.as_str()),
        Some("image/png")
    );
    Ok(())
}

/// OpenAI-compatible image providers receive full `ImagePick` fields (`size`, `aspect_ratio`, `n`),
/// and Wallet Shield multiplies `per_image_micros` by the requested image count.
#[tokio::test]
async fn compat_image_model_applies_image_pick_and_scales_wallet_reservation_by_count() -> TestResult
{
    let b64_png = base64::engine::general_purpose::STANDARD.encode(PNG);
    let reply =
        json!({"data": [{"b64_json": b64_png}, {"b64_json": b64_png}, {"b64_json": b64_png}]});
    let server = MockServer::start(vec![Scripted::json(200, &reply)]).await?;
    let chat = paid_chat(&server, "painter").await?;
    chat.engine.pricing().publish(catalog(
        "painter",
        ModelRates {
            output_modalities: Some(writes(&[Modality::Image])),
            per_image_micros: Some(40_000),
            ..ModelRates::default()
        },
    ));
    chat.engine
        .set_kv_meta(
            MEDIA_OPTIONS_KEY.to_owned(),
            json!({
                "image": {
                    "aspect_ratio": "16:9",
                    "resolution": "2K",
                    "count": 3,
                    "watermark": false
                }
            })
            .to_string(),
        )
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "three foxes".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(diags.is_empty(), "{diags:?}");

    let reqs = server.finish().await;
    let body = reqs.first().ok_or("no request")?.body_json()?;
    assert_eq!(body.get("aspect_ratio"), Some(&json!("16:9")));
    assert_eq!(body.get("size"), Some(&json!("2K")));
    assert_eq!(body.get("n"), Some(&json!(3)));
    assert_eq!(body.get("watermark"), Some(&json!(false)));
    assert_eq!(
        chat.engine
            .thread_spend_micros(chat.thread_id.clone())
            .await?
            .as_micros(),
        120_000,
        "three requested images reserve and book 3x per_image_micros"
    );
    Ok(())
}

/// An uncataloged custom model with `outputKind: "image"` routes through `/images/generations`
/// and still fails closed under a daily cap when unpriced.
#[tokio::test]
async fn model_override_output_kind_routes_uncataloged_image_model_and_fails_closed() -> TestResult
{
    let server = MockServer::start(vec![Scripted::status(500)]).await?;
    let chat = paid_chat(&server, "custom-painter").await?;
    chat.engine
        .set_kv_meta(
            format!("provider.adv:{}", chat.provider_id),
            json!({
                "allowInsecureHttp": true,
                "modelOverrides": {
                    "custom-painter": { "outputKind": "image" }
                }
            })
            .to_string(),
        )
        .await?;
    let info = chat
        .engine
        .lookup_model_catalog_info(chat.provider_id.clone(), "custom-painter".to_owned())
        .await?
        .ok_or("override should synthesize catalog modality info")?;
    assert!(info.writes_images);
    assert!(!info.writes_text);

    set_daily_ceiling(&chat.engine, 5_000_000).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "a fox".to_owned())
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(
        diags
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::WalletPriceUnknown),
        "{diags:?}"
    );
    assert!(server.finish().await.is_empty());
    Ok(())
}

/// STT model discovery uses configured `DefaultModelsPrefs.stt_model_id` first, then catalog
/// audio-to-text metadata, then cached capability keywords, and finally `provider.default_model`.
#[tokio::test]
async fn stt_model_resolution_uses_prefs_then_catalog_metadata_never_hardcoded() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let prof = crate::test_support::provider(ProviderDialect::OpenAi, "https://paid.test/v1");
    engine
        .set_kv_meta(
            format!("provider.cached_models:{}", prof.id),
            json!({"models": [{"id": "test-chat-model"}, {"id": "test-audio-catalog"}]})
                .to_string(),
        )
        .await?;
    engine.pricing().publish(catalog(
        "test-audio-catalog",
        ModelRates {
            input_modalities: Some(writes(&[Modality::Audio])),
            output_modalities: Some(writes(&[Modality::Text])),
            ..ModelRates::default()
        },
    ));
    let snap = engine.pricing().snapshot();
    let from_catalog =
        crate::media::stt_billing::resolve_stt_model(&engine.storage, &prof, Some(&snap));
    assert_eq!(from_catalog.as_deref(), Some("test-audio-catalog"));

    engine
        .set_kv_meta(
            "settings.default_models".to_owned(),
            json!({"sttProviderId": prof.id, "sttModelId": "test-pinned-stt"}).to_string(),
        )
        .await?;
    let from_prefs =
        crate::media::stt_billing::resolve_stt_model(&engine.storage, &prof, Some(&snap));
    assert_eq!(from_prefs.as_deref(), Some("test-pinned-stt"));
    Ok(())
}

/// `OpenAI` `/audio/transcriptions` honors configured STT model, `KeyRing` 401 failover, custom
/// headers, and Wallet Shield audio-duration billing (settles on success, releases at `$0` on
/// HTTP 500, and fails closed when unpriced under a daily ceiling).
#[tokio::test]
async fn transcribe_ephemeral_wav_bills_duration_rotates_keys_and_releases_on_error() -> TestResult
{
    let server = MockServer::start(vec![
        Scripted::status(401),
        Scripted::json(
            200,
            &json!({"text": "spoken words", "usage": {"seconds": 2}}),
        ),
        Scripted::status(500),
        Scripted::status(500),
        Scripted::status(500),
    ])
    .await?;
    let chat = paid_chat(&server, "test-stt-model").await?;
    chat.engine
        .set_kv_meta(
            format!("provider.overrides:{}", chat.provider_id),
            json!({"headers_json": r#"{"X-Bistre-Stt":"active"}"#}).to_string(),
        )
        .await?;
    let prof = chat
        .engine
        .list_providers()
        .await?
        .into_iter()
        .find(|p| p.id == chat.provider_id)
        .ok_or("missing paid provider")?;
    let wav = crate::media::pcm_audio::wrap_pcm16_as_wav(&vec![0_u8; 64_000], 16_000);
    let rates = ModelRates {
        input_per_mtok: 1_000_000,
        output_per_mtok: 2_000_000,
        ..ModelRates::default()
    };
    let ring = crate::test_support::keys(&["sk-bad", "sk-good"]);

    let http = chat.engine.http_client()?;
    // 1. Success path: 401 rotates to second key, sends configured model & header, settles spend.
    let text = crate::media_fallback::transcribe_ephemeral_wav(
        &chat.engine.storage,
        &http,
        &prof,
        &ring,
        "test-stt-model",
        Some(rates.clone()),
        &wav,
    )
    .await?;
    assert_eq!(text, "spoken words");
    let spend_after_ok = chat.engine.storage.sum_wallet_spend_micros()?.as_micros();
    assert!(spend_after_ok > 0);

    // 2. Provider 500 error releases reservation cleanly (spend unchanged).
    let err = crate::media_fallback::transcribe_ephemeral_wav(
        &chat.engine.storage,
        &http,
        &prof,
        &ring,
        "test-stt-model",
        Some(rates),
        &wav,
    )
    .await;
    assert!(err.is_err());
    assert_eq!(
        chat.engine.storage.sum_wallet_spend_micros()?.as_micros(),
        spend_after_ok
    );

    // 3. Unpriced STT under a daily ceiling fails closed without touching the server.
    set_daily_ceiling(&chat.engine, 5_000_000).await?;
    let unpriced = crate::media_fallback::transcribe_ephemeral_wav(
        &chat.engine.storage,
        &http,
        &prof,
        &ring,
        "test-stt-model",
        None,
        &wav,
    )
    .await;
    assert_eq!(
        unpriced.err().map(|e| e.key),
        Some(DiagnosticKey::WalletPriceUnknown)
    );

    let reqs = server.finish().await;
    let first_req = reqs.first().ok_or("missing initial request")?;
    let ok_req = reqs.get(1).ok_or("missing failover request")?;
    let first_auth = first_req.header("authorization");
    let ok_auth = ok_req.header("authorization");
    assert_ne!(
        first_auth, ok_auth,
        "401 must fail over to the other key in the ring"
    );
    let mut used = [first_auth, ok_auth];
    used.sort_unstable();
    assert_eq!(used, [Some("Bearer sk-bad"), Some("Bearer sk-good")]);
    assert_eq!(ok_req.header("x-bistre-stt"), Some("active"));
    assert!(String::from_utf8_lossy(&ok_req.body).contains("test-stt-model"));
    Ok(())
}

/// Gemini STT disables thinking tokens (`thinkingBudget: 0`) by default and retries cleanly
/// without `generationConfig` when a model rejects `thinkingBudget: 0` with HTTP 400.
#[tokio::test]
async fn transcribe_gemini_audio_disables_thinking_and_falls_back_on_http_400() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::json(
            200,
            &json!({"candidates": [{"content": {"parts": [{"text": "fast gemini transcript"}]}}]}),
        ),
        Scripted::status(400),
        Scripted::json(
            200,
            &json!({"candidates": [{"content": {"parts": [{"text": "fallback gemini transcript"}]}}]}),
        ),
    ])
    .await?;
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), Some(crate::VaultKey::generate()?))?;
    let prof = engine
        .create_provider(
            "Gemini STT".to_owned(),
            ProviderDialect::GoogleGemini,
            server.base().to_owned(),
            "test-gemini-stt".to_owned(),
            "google".to_owned(),
            String::new(),
            Some("gk-test".to_owned()),
        )
        .await?;
    let wav = crate::media::pcm_audio::wrap_pcm16_as_wav(&vec![0_u8; 32_000], 16_000);
    let ring = crate::test_support::keys(&["gk-test"]);
    let http = engine.http_client()?;

    let first = crate::media_fallback::transcribe_ephemeral_wav(
        &engine.storage,
        &http,
        &prof,
        &ring,
        "test-gemini-stt",
        None,
        &wav,
    )
    .await?;
    assert_eq!(first, "fast gemini transcript");

    let second = crate::media_fallback::transcribe_ephemeral_wav(
        &engine.storage,
        &http,
        &prof,
        &ring,
        "test-gemini-stt",
        None,
        &wav,
    )
    .await?;
    assert_eq!(second, "fallback gemini transcript");

    let reqs = server.finish().await;
    assert_eq!(reqs.len(), 3);
    let first_req = reqs.first().ok_or("missing initial gemini stt request")?;
    let first_body: serde_json::Value =
        serde_json::from_str(std::str::from_utf8(&first_req.body)?)?;
    assert_eq!(
        first_body.pointer("/generationConfig/thinkingConfig/thinkingBudget"),
        Some(&json!(0))
    );
    let retry_req = reqs.get(2).ok_or("missing fallback gemini stt request")?;
    let retry_body: serde_json::Value =
        serde_json::from_str(std::str::from_utf8(&retry_req.body)?)?;
    assert!(retry_body.get("generationConfig").is_none());
    engine.shutdown().await?;
    Ok(())
}

/// On a single-threaded Tokio runtime, image attachment reads in `build_request` and generated
/// attachment writes in `produce` run on the blocking pool without panicking on `block_in_place`.
#[tokio::test(flavor = "current_thread")]
async fn current_thread_media_gen_reads_and_stores_attachments_off_worker() -> TestResult {
    let input_png = b"\x89PNG\r\n\x1a\ninput-sketch";
    let reply =
        json!({"data": [{"b64_json": base64::engine::general_purpose::STANDARD.encode(PNG)}]});
    let server = MockServer::start(vec![Scripted::json(200, &reply)]).await?;
    let chat = paid_chat(&server, "image-editor").await?;
    chat.engine.pricing().publish(catalog(
        "image-editor",
        ModelRates {
            input_modalities: Some(writes(&[Modality::Text, Modality::Image])),
            output_modalities: Some(writes(&[Modality::Image])),
            per_image_micros: Some(40_000),
            ..ModelRates::default()
        },
    ));
    let input_att = crate::attachments::store_attachment_bytes(
        chat.dir.path(),
        "sketch.png".to_owned(),
        "image/png".to_owned(),
        input_png,
    )?;
    let user = chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            "make it bluer".to_owned(),
            Some(json!({ "attachments": [input_att] }).to_string()),
        )
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .regenerate_reply(chat.thread_id.clone(), user.id)
        .await?;
    let diags = run_diagnostics(&mut rx, &chat.thread_id).await?;
    assert!(diags.is_empty(), "{diags:?}");

    let reqs = server.finish().await;
    let body = reqs.first().ok_or("no request")?.body_json()?;
    let expected_ref = format!(
        "data:image/png;base64,{}",
        base64::engine::general_purpose::STANDARD.encode(input_png)
    );
    assert_eq!(body.get("image"), Some(&json!(expected_ref)));
    let atts = reply_attachments(&chat).await?;
    assert_eq!(atts.len(), 1);
    let stored = crate::attachments::read_attachment_bytes(
        chat.dir.path(),
        atts.first().ok_or("missing reply attachment")?,
        1024,
    );
    assert_eq!(stored.as_deref(), Some(PNG));
    Ok(())
}

/// If `commit_reply` fails after generated blobs are written, only newly created blobs are
/// removed; pre-existing deduplicated blobs remain intact on disk.
#[tokio::test(flavor = "current_thread")]
async fn failed_commit_removes_newly_created_blobs_and_preserves_deduplicated_blobs() -> TestResult
{
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let existing_bytes = b"\x89PNG\r\n\x1a\npreexisting-dedup";
    let fresh_bytes = b"\x89PNG\r\n\x1a\nfresh-orphan";
    let existing_att = crate::attachments::store_attachment_bytes(
        dir.path(),
        "existing.png".to_owned(),
        "image/png".to_owned(),
        existing_bytes,
    )?;
    let existing_path = dir.path().join(&existing_att.blob_rel_path);
    let fresh_hash = blake3::hash(fresh_bytes).to_hex();
    let fresh_path = dir
        .path()
        .join("attachments")
        .join(format!("{fresh_hash}.png"));

    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let (events_tx, _) = broadcast::channel(8);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let provider =
        crate::test_support::provider(ProviderDialect::CustomOpenAi, "https://paid.test/v1");
    let keys = crate::test_support::keys(&["sk-test"]);
    let turn = MediaTurn {
        storage: &engine.storage,
        services: &services,
        events_tx: &events_tx,
        cancel_flag: &cancel_flag,
        thread_id: "nonexistent-thread",
        run_id: "run-orphan-check",
        parent_id: "nonexistent-parent",
        provider: &provider,
        keys: &keys,
        model: "painter",
        rates: ModelRates::default(),
    };
    let media = vec![
        GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: existing_bytes.to_vec(),
        },
        GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: fresh_bytes.to_vec(),
        },
        GeneratedMedia {
            mime_type: "image/png".to_owned(),
            bytes: fresh_bytes.to_vec(),
        },
    ];

    let res = persist_and_commit_reply(&turn, media, MoneyMicros::from_micros(40_000), true).await;
    assert!(res.is_err(), "commit_reply must fail for missing thread");
    assert_eq!(std::fs::read(&existing_path)?, existing_bytes);
    assert!(matches!(
        std::fs::metadata(&fresh_path),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    Ok(())
}

#[test]
fn store_attachment_bytes_hashed_tracks_creation_and_matches_store_generated() -> TestResult {
    let dir = tempfile::tempdir()?;
    let hash = blake3::hash(PNG).to_hex().to_string();
    let first = crate::attachments::store_attachment_bytes_hashed(
        dir.path(),
        "first.png".to_owned(),
        "image/png".to_owned(),
        PNG,
        hash.clone(),
    )?;
    let second = crate::attachments::store_attachment_bytes_hashed(
        dir.path(),
        "second.png".to_owned(),
        "image/png".to_owned(),
        PNG,
        hash.clone(),
    )?;
    assert!(first.created_path.is_some());
    assert!(second.created_path.is_none());
    assert_eq!(first.attachment.blake3_hex, hash);
    assert_eq!(
        first.attachment.blob_rel_path,
        second.attachment.blob_rel_path
    );

    let generated = store_generated(
        dir.path(),
        vec![GeneratedMedia {
            mime_type: "video/mp4".to_owned(),
            bytes: MP4.to_vec(),
        }],
    )?;
    let vid = generated.first().ok_or("missing generated video")?;
    let expected_hash = blake3::hash(MP4).to_hex().to_string();
    assert_eq!(vid.blake3_hex, expected_hash);
    assert_eq!(
        vid.name,
        format!("{}.mp4", expected_hash.get(..12).unwrap_or_default())
    );
    assert_eq!(
        crate::attachments::read_attachment_bytes(dir.path(), vid, 1024).as_deref(),
        Some(MP4)
    );
    Ok(())
}

/// On a single-threaded Tokio runtime, `build_request` (pure SQLite `list_branch` + `load_media_pick`
/// with no image attachments) and `media_gen::run` offload all SQLite work to the blocking pool
/// without starving the current-thread async worker.
#[test]
fn current_thread_build_request_and_run_offload_storage_without_starving_worker() -> TestResult {
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let reply =
            json!({"data": [{"b64_json": base64::engine::general_purpose::STANDARD.encode(PNG)}]});
        let server = MockServer::start(vec![Scripted::json(200, &reply)]).await?;
        let chat = paid_chat(&server, "painter-offload").await?;
        let user = chat
            .engine
            .append_node(
                chat.thread_id.clone(),
                None,
                NodeRole::User,
                "draw a pine tree".to_owned(),
                None,
            )
            .await?;
        let provider = chat
            .engine
            .storage
            .get_provider(&chat.provider_id)?
            .ok_or("missing provider")?;
        let services = chat
            .engine
            .stream_services(&Arc::new(tokio::sync::Notify::new()))?;
        let (events_tx, _) = broadcast::channel(8);
        let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
        let keys = crate::test_support::keys(&["sk-test"]);
        let turn = MediaTurn {
            storage: &chat.engine.storage,
            services: &services,
            events_tx: &events_tx,
            cancel_flag: &cancel_flag,
            thread_id: &chat.thread_id,
            run_id: "run-offload-check",
            parent_id: &user.id,
            provider: &provider,
            keys: &keys,
            model: "painter-offload",
            rates: ModelRates {
                output_modalities: Some(writes(&[Modality::Image])),
                per_image_micros: Some(40_000),
                ..ModelRates::default()
            },
        };

        let req = assert_future_runs_on_blocking_pool(build_request(&turn)).await??;
        assert_eq!(req.prompt, "draw a pine tree");

        let (cancelled, failed, cost) =
            assert_future_runs_on_blocking_pool(run(&turn, MediaRoute::Image)).await?;

        assert!(!cancelled);
        assert!(failed.is_none(), "{failed:?}");
        assert_eq!(cost.as_micros(), 40_000);
        assert_eq!(reply_attachments(&chat).await?.len(), 1);
        Ok(())
    })
}

#[tokio::test]
async fn pre_cancelled_media_turn_returns_stopped_with_zero_cost() -> TestResult {
    let server = MockServer::start(Vec::new()).await?;
    let chat = paid_chat(&server, "painter-cancelled").await?;
    let user = chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            "draw a mountain".to_owned(),
            None,
        )
        .await?;
    let provider = chat
        .engine
        .storage
        .get_provider(&chat.provider_id)?
        .ok_or("missing provider")?;
    let services = chat
        .engine
        .stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let (events_tx, _) = broadcast::channel(8);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    crate::providers::trigger_cancel(&cancel_flag);
    let keys = crate::test_support::keys(&["sk-test"]);
    let turn = MediaTurn {
        storage: &chat.engine.storage,
        services: &services,
        events_tx: &events_tx,
        cancel_flag: &cancel_flag,
        thread_id: &chat.thread_id,
        run_id: "run-pre-cancelled",
        parent_id: &user.id,
        provider: &provider,
        keys: &keys,
        model: "painter-cancelled",
        rates: ModelRates {
            output_modalities: Some(writes(&[Modality::Image])),
            per_image_micros: Some(40_000),
            ..ModelRates::default()
        },
    };

    let (cancelled, failed, cost) = run(&turn, MediaRoute::Image).await;
    assert!(cancelled);
    assert!(failed.is_none());
    assert_eq!(cost, MoneyMicros::ZERO);
    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    assert_eq!(nodes.len(), 1);
    Ok(())
}
