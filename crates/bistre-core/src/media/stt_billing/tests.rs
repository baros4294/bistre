//! Tests for async `SttReservation`, offloaded/sync drop release, and off-worker dictation/fallback.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bistre_protocol::{
    NodeRecord, NodeRole, ProviderDialect, ProviderProfile, StoredAttachment, UsageMetrics,
};
use bistre_storage::StorageHandle;
use serde_json::json;

use super::SttReservation;
use crate::media::pcm_audio::wrap_pcm16_as_wav;
use crate::registry::ModelRates;
use crate::test_support::{MockServer, Scripted, provider as test_provider};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_provider(id: &str, base_url: &str) -> ProviderProfile {
    ProviderProfile {
        id: id.to_owned(),
        default_model: "test-stt-model".to_owned(),
        ..test_provider(ProviderDialect::OpenAi, base_url)
    }
}

fn sample_rates() -> ModelRates {
    ModelRates {
        input_per_mtok: 1_000_000,
        output_per_mtok: 2_000_000,
        ..ModelRates::default()
    }
}

fn spawn_ticker(done: Arc<AtomicBool>) -> (Arc<AtomicUsize>, tokio::task::JoinHandle<()>) {
    let ticks = Arc::new(AtomicUsize::new(0));
    let t = Arc::clone(&ticks);
    let handle = tokio::spawn(async move {
        while !done.load(Ordering::Relaxed) {
            tokio::task::yield_now().await;
            t.fetch_add(1, Ordering::Relaxed);
        }
    });
    (ticks, handle)
}

#[test]
fn stt_reservation_drop_releases_synchronously_outside_tokio() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("stt_sync.sqlite"))?;
    let provider = sample_provider("prov-remote", "https://api.example.com/v1");
    let wav = wrap_pcm16_as_wav(&vec![0_u8; 64_000], 16_000);

    let reservation = SttReservation::reserve(
        &storage,
        &provider,
        "test-stt-model",
        Some(sample_rates()),
        "audio/wav",
        &wav,
    )?;
    assert!(storage.sum_wallet_spend_micros()?.as_micros() > 0);

    drop(reservation);
    assert_eq!(storage.sum_wallet_spend_micros()?.as_micros(), 0);
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn stt_reservation_async_settle_and_offloaded_drop_release() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("stt_async.sqlite"))?;
    let provider = sample_provider("prov-remote", "https://api.example.com/v1");
    let wav = wrap_pcm16_as_wav(&vec![0_u8; 64_000], 16_000);

    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_ticker(Arc::clone(&done));
    let res = SttReservation::reserve_async(
        &storage,
        &provider,
        "test-stt-model",
        Some(sample_rates()),
        "audio/wav",
        &wav,
    )
    .await?;
    assert!(storage.sum_wallet_spend_micros()?.as_micros() > 0);
    res.settle_async(Some(2), &UsageMetrics::default(), "hello world")
        .await;
    done.store(true, Ordering::Relaxed);
    ticker.await?;
    assert!(ticks.load(Ordering::Relaxed) >= 1);
    let settled_spend = storage.sum_wallet_spend_micros()?.as_micros();
    assert!(settled_spend > 0);

    let dropped = SttReservation::reserve_async(
        &storage,
        &provider,
        "test-stt-model",
        Some(sample_rates()),
        "audio/wav",
        &wav,
    )
    .await?;
    assert!(storage.sum_wallet_spend_micros()?.as_micros() > settled_spend);
    drop(dropped);

    let mut released = false;
    for _ in 0..40 {
        if storage.sum_wallet_spend_micros()?.as_micros() == settled_spend {
            released = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(
        released,
        "drop-time spawn_blocking must release unsettled reservation"
    );
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn dictation_and_media_fallback_stay_responsive_on_current_thread() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::json(
            200,
            &json!({"text": "dictated words", "usage": {"seconds": 2}}),
        ),
        Scripted::json(
            200,
            &json!({"text": "fallback words", "usage": {"seconds": 2}}),
        ),
    ])
    .await?;
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open(dir.path(), Some(crate::VaultKey::generate()?))?;
    let provider = engine
        .create_provider(
            "STT OpenAI".to_owned(),
            ProviderDialect::OpenAi,
            server.base().to_owned(),
            "test-stt-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-stt-test".to_owned()),
        )
        .await?;
    let wav = wrap_pcm16_as_wav(&vec![0_u8; 64_000], 16_000);

    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_ticker(Arc::clone(&done));
    let dictated = engine.transcribe_dictation_audio_inner(wav.clone()).await?;
    done.store(true, Ordering::Relaxed);
    ticker.await?;
    assert_eq!(dictated, "dictated words");
    assert!(ticks.load(Ordering::Relaxed) >= 1);

    let att: StoredAttachment = crate::attachments::store_attachment_bytes(
        dir.path(),
        "voice.wav".to_owned(),
        "audio/wav".to_owned(),
        &wav,
    )?;
    let mut history = vec![NodeRecord {
        id: "n-audio".to_owned(),
        thread_id: "t-audio".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: "Listen".to_owned(),
        provider_meta_json: Some(json!({ "attachments": [att] }).to_string()),
        created_at_ms: 1,
    }];
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let target = ProviderProfile {
        dialect: ProviderDialect::Anthropic,
        base_url: "https://api.anthropic.com/v1".to_owned(),
        ..provider
    };
    let done2 = Arc::new(AtomicBool::new(false));
    let (ticks2, ticker2) = spawn_ticker(Arc::clone(&done2));
    crate::turn_context::apply_media_fallbacks(
        &engine.storage,
        &services,
        &target,
        None,
        &mut history,
    )
    .await;
    done2.store(true, Ordering::Relaxed);
    ticker2.await?;

    assert!(ticks2.load(Ordering::Relaxed) >= 1);
    assert!(
        history
            .first()
            .is_some_and(|n| n.content.contains("fallback words"))
    );
    let _reqs = server.finish().await;
    engine.shutdown().await?;
    Ok(())
}
