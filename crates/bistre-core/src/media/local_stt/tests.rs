//! Unit tests for local offline desktop STT catalog, model lifecycle, and idle-unload worker.

use std::collections::BTreeSet;

use bistre_protocol::DiagnosticKey;

use super::LocalSttError;
use super::catalog::{
    ModelTier, catalog_models, default_model_id, find_model, is_valid_model_id, model_rel_dir,
    model_rel_file,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn catalog_exposes_valid_curated_tiers_and_checksums() -> TestResult {
    let models = catalog_models();
    assert!(models.len() >= 2, "at least two curated tiers required");
    let mut ids = BTreeSet::new();
    let mut tiers = BTreeSet::new();

    for spec in models {
        assert!(is_valid_model_id(spec.id), "invalid model id: {}", spec.id);
        assert!(ids.insert(spec.id), "duplicate model id: {}", spec.id);
        tiers.insert(spec.tier as u8);
        assert_ne!(spec.display_label.trim(), "");
        assert!(spec.size_bytes > 0);
        assert!(spec.download_url.starts_with("https://huggingface.co/"));
        assert_eq!(spec.sha256.len(), 64);
        assert!(
            spec.sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
            "sha256 must be lowercase hex"
        );
    }

    assert!(tiers.len() >= 2, "catalog must span multiple model tiers");
    let default = find_model(default_model_id()).ok_or("default model missing")?;
    assert_eq!(default.tier, ModelTier::Fast);
    assert!(model_rel_dir(default.id).starts_with("models/stt"));
    assert!(model_rel_file(default).ends_with(default.filename));
    Ok(())
}

#[test]
fn model_id_validation_rejects_traversal_and_invalid_chars() {
    assert!(is_valid_model_id("whisper-base"));
    assert!(is_valid_model_id("whisper_large_v3_turbo_q5"));
    for bad in [
        "",
        "..",
        "../escape",
        "a/b",
        "a\\b",
        "UPPER",
        "has space",
        "model.bin",
    ] {
        assert!(!is_valid_model_id(bad), "must reject model id: {bad}");
    }
}

#[test]
fn error_mapping_produces_typed_diagnostic_keys() {
    assert_eq!(
        LocalSttError::ModelNotInstalled("m".to_owned())
            .into_bistre_error()
            .key,
        DiagnosticKey::ProviderModelRequired
    );
    assert_eq!(
        LocalSttError::ChecksumMismatch {
            model_id: "m".to_owned(),
            expected: "a".to_owned(),
            actual: "b".to_owned(),
        }
        .into_bistre_error()
        .key,
        DiagnosticKey::OtaIntegrityFailed
    );
    assert_eq!(
        LocalSttError::DownloadCancelled("m".to_owned())
            .into_bistre_error()
            .key,
        DiagnosticKey::ProviderStreamInterrupted
    );
    assert_eq!(
        LocalSttError::RuntimeUnavailable("bin".to_owned())
            .into_bistre_error()
            .key,
        DiagnosticKey::InternalError
    );
    assert_eq!(
        LocalSttError::UnsupportedPlatform.into_bistre_error().key,
        DiagnosticKey::InvalidInput
    );
    assert_ne!(LocalSttError::UnsupportedPlatform.to_string(), "");
}

#[cfg(any(target_os = "android", not(feature = "desktop-host")))]
#[tokio::test]
async fn android_stub_returns_unsupported_platform() -> TestResult {
    let dir = tempfile::tempdir()?;
    let mut mgr = super::LocalSttManager::new(dir.path().to_path_buf());
    assert!(mgr.status().models.is_empty());
    assert_eq!(
        mgr.select_model("whisper-base").err(),
        Some(LocalSttError::UnsupportedPlatform)
    );
    assert_eq!(
        mgr.download_model("whisper-base", |_| {}).await.err(),
        Some(LocalSttError::UnsupportedPlatform)
    );
    assert!(!mgr.cancel_download("whisper-base"));
    assert_eq!(
        mgr.remove_model("whisper-base").await.err(),
        Some(LocalSttError::UnsupportedPlatform)
    );
    mgr.unload().await;
    Ok(())
}

#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
mod desktop_tests {
    use std::path::Path;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use bistre_crypto::sha256_hex;
    use tokio::sync::Notify;

    use crate::http_clients::ota_client;
    use crate::media::local_stt::catalog::{model_rel_file, model_rel_part_file};
    use crate::media::local_stt::worker::{
        LoadedWorkerHandle, RuntimeFuture, SttRuntime, build_inference_multipart,
        normalize_audio_to_wav,
    };
    use crate::media::local_stt::{
        AudioSegment, DownloadProgress, LocalSttError, LocalSttManager, LocalSttModelSpec,
        LocalTranscriptionRequest, ModelInstallState, ModelTier, WhisperServerRuntime,
    };
    use crate::media::pcm_audio::wrap_pcm16_as_wav;
    use crate::test_support::{MockServer, Scripted, ScriptedBody};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[derive(Debug, Default)]
    struct MockRuntimeStats {
        loads: AtomicUsize,
        unloads: AtomicUsize,
        transcriptions: AtomicUsize,
    }

    #[derive(Debug)]
    struct MockHandle {
        model_id: String,
        stats: Arc<MockRuntimeStats>,
    }

    impl LoadedWorkerHandle for MockHandle {
        fn transcribe<'a>(
            &'a self,
            wav_bytes: &'a [u8],
            language: Option<&'a str>,
        ) -> RuntimeFuture<'a, Result<String, LocalSttError>> {
            let model_id = self.model_id.clone();
            let lang = language.unwrap_or("auto").to_owned();
            let len = wav_bytes.len();
            let stats = Arc::clone(&self.stats);
            Box::pin(async move {
                stats.transcriptions.fetch_add(1, Ordering::SeqCst);
                Ok(format!("transcript:{model_id}:{lang}:{len}"))
            })
        }

        fn shutdown(&mut self) -> RuntimeFuture<'_, ()> {
            let stats = Arc::clone(&self.stats);
            Box::pin(async move {
                stats.unloads.fetch_add(1, Ordering::SeqCst);
            })
        }
    }

    #[derive(Debug)]
    struct MockRuntime {
        stats: Arc<MockRuntimeStats>,
    }

    impl SttRuntime for MockRuntime {
        fn load_model<'a>(
            &'a self,
            model_id: &'a str,
            _model_path: &'a Path,
        ) -> RuntimeFuture<'a, Result<Box<dyn LoadedWorkerHandle>, LocalSttError>> {
            let id = model_id.to_owned();
            let stats = Arc::clone(&self.stats);
            Box::pin(async move {
                stats.loads.fetch_add(1, Ordering::SeqCst);
                Ok(Box::new(MockHandle {
                    model_id: id,
                    stats,
                }) as Box<dyn LoadedWorkerHandle>)
            })
        }
    }

    fn leak_str(s: String) -> &'static str {
        Box::leak(s.into_boxed_str())
    }

    fn make_test_spec(id: &'static str, url: String, payload: &[u8]) -> LocalSttModelSpec {
        LocalSttModelSpec {
            id,
            tier: ModelTier::Fast,
            display_label: "Test Whisper",
            filename: "ggml-test.bin",
            size_bytes: u64::try_from(payload.len()).unwrap_or(0),
            download_url: leak_str(url),
            sha256: leak_str(sha256_hex(payload)),
        }
    }

    #[tokio::test]
    async fn atomic_download_reports_progress_verifies_sha256_and_removes_cleanly() -> TestResult {
        let payload = vec![0x5A_u8; 24 * 1024];
        let server = MockServer::start(vec![Scripted::bytes(&payload)]).await?;
        let spec = make_test_spec(
            "test-fast",
            format!("{}/model.bin", server.base()),
            &payload,
        );

        let dir = tempfile::tempdir()?;
        let stats = Arc::new(MockRuntimeStats::default());
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::clone(&stats),
            }),
            Duration::from_secs(60),
        );

        let mut events: Vec<DownloadProgress> = Vec::new();
        let installed_path = mgr.download_model(spec.id, |p| events.push(p)).await?;

        let st = mgr.status();
        assert_eq!(st.total_disk_bytes, spec.size_bytes);
        let entry = st.models.first().ok_or("missing model status entry")?;
        assert_eq!(entry.state, ModelInstallState::Installed);
        assert_eq!(entry.installed_bytes, spec.size_bytes);
        assert!(
            events
                .iter()
                .any(|e| e.state == ModelInstallState::Downloading)
        );
        assert!(
            events
                .iter()
                .any(|e| e.state == ModelInstallState::Verifying)
        );
        assert_eq!(
            events.last().map(|e| (e.state, e.percent)),
            Some((ModelInstallState::Installed, 100))
        );
        assert!(std::fs::symlink_metadata(&installed_path).is_ok());
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_part_file(&spec))).is_err());

        let removed = mgr.remove_model(spec.id).await?;
        assert!(removed);
        assert_eq!(mgr.status().total_disk_bytes, 0);
        assert!(!mgr.remove_model(spec.id).await?);
        drop(server.finish().await);
        Ok(())
    }

    #[tokio::test]
    async fn download_resumes_from_partial_file_with_range_header() -> TestResult {
        let payload: Vec<u8> = (0_u8..=255).cycle().take(16 * 1024).collect();
        let split = 4 * 1024;
        let prefix = payload.get(..split).ok_or("prefix slice")?;
        let suffix = payload.get(split..).ok_or("suffix slice")?;
        let range_hdr = format!("bytes {split}-{}/{}", payload.len() - 1, payload.len());
        let server = MockServer::start(vec![Scripted {
            status: 206,
            headers: vec![
                (
                    "Content-Type".to_owned(),
                    "application/octet-stream".to_owned(),
                ),
                ("Content-Range".to_owned(), range_hdr),
            ],
            body: ScriptedBody::Full(suffix.to_vec()),
        }])
        .await?;
        let spec = make_test_spec(
            "test-resume",
            format!("{}/resume.bin", server.base()),
            &payload,
        );

        let dir = tempfile::tempdir()?;
        let part_path = dir.path().join(model_rel_part_file(&spec));
        if let Some(parent) = part_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&part_path, prefix)?;

        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );

        let installed = mgr.download_model(spec.id, |_| {}).await?;
        assert!(std::fs::symlink_metadata(&installed).is_ok());
        let (digest, len) = bistre_crypto::sha256_file(&installed)?;
        assert_eq!(len, spec.size_bytes);
        assert_eq!(digest, spec.sha256);

        let reqs = server.finish().await;
        let req = reqs.first().ok_or("expected one HTTP request")?;
        assert_eq!(
            req.header("range"),
            Some(format!("bytes={split}-").as_str())
        );
        Ok(())
    }

    #[tokio::test]
    async fn download_rejects_checksum_and_size_mismatch_without_leaving_corrupt_files()
    -> TestResult {
        let good_payload = b"valid ggml model bytes for checksum test".to_vec();
        let bad_payload = b"tampered ggml model bytes for checksum!".to_vec();
        let server = MockServer::start(vec![
            Scripted::bytes(&bad_payload),
            Scripted::bytes(b"short"),
        ])
        .await?;

        let mut bad_sha_spec = make_test_spec(
            "test-sha",
            format!("{}/bad_sha.bin", server.base()),
            &good_payload,
        );
        bad_sha_spec.size_bytes = u64::try_from(bad_payload.len()).unwrap_or(0);
        let bad_size_spec = make_test_spec(
            "test-size",
            format!("{}/bad_size.bin", server.base()),
            &good_payload,
        );

        let dir = tempfile::tempdir()?;
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![bad_sha_spec, bad_size_spec],
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );

        let sha_err = mgr
            .download_model(bad_sha_spec.id, |_| {})
            .await
            .err()
            .ok_or("checksum mismatch must fail")?;
        assert!(matches!(sha_err, LocalSttError::ChecksumMismatch { .. }));
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_file(&bad_sha_spec))).is_err());
        assert!(
            std::fs::symlink_metadata(dir.path().join(model_rel_part_file(&bad_sha_spec))).is_err()
        );

        let size_err = mgr
            .download_model(bad_size_spec.id, |_| {})
            .await
            .err()
            .ok_or("size mismatch must fail")?;
        assert!(matches!(size_err, LocalSttError::SizeMismatch { .. }));
        assert!(
            std::fs::symlink_metadata(dir.path().join(model_rel_file(&bad_size_spec))).is_err()
        );
        assert_eq!(mgr.status().total_disk_bytes, 0);
        drop(server.finish().await);
        Ok(())
    }

    #[tokio::test]
    async fn download_cancellation_aborts_stream_and_cleans_partial_file() -> TestResult {
        let prefix = vec![0xAB_u8; 4096];
        let full_len = 64 * 1024;
        let sent_notify = Arc::new(Notify::new());
        let server = MockServer::start(vec![
            Scripted::bytes(&prefix)
                .with_header("Content-Length", &full_len.to_string())
                .notify_on_sent(Arc::clone(&sent_notify)),
        ])
        .await?;

        let mut spec = make_test_spec(
            "test-cancel",
            format!("{}/slow.bin", server.base()),
            &prefix,
        );
        spec.size_bytes = full_len;

        let dir = tempfile::tempdir()?;
        let mgr = Arc::new(LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        ));

        let mgr_dl = Arc::clone(&mgr);
        let dl_task = crate::task_spawn::spawn_erased_value(async move {
            mgr_dl.download_model(spec.id, |_| {}).await
        });

        sent_notify.notified().await;
        assert!(mgr.cancel_download(spec.id));

        let err = dl_task
            .await?
            .err()
            .ok_or("cancelled download must return Err")?;
        assert_eq!(err, LocalSttError::DownloadCancelled(spec.id.to_owned()));
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_part_file(&spec))).is_err());
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_file(&spec))).is_err());
        assert_eq!(
            mgr.status().models.first().map(|m| m.state),
            Some(ModelInstallState::NotInstalled)
        );
        drop(server.finish().await);
        Ok(())
    }

    #[tokio::test]
    async fn lazy_load_transcribe_idle_unload_and_explicit_unload_lifecycle() -> TestResult {
        let payload = b"ggml-fake-weights".to_vec();
        let spec_a = make_test_spec("model-a", "https://example.com/a.bin".to_owned(), &payload);
        let spec_b = make_test_spec("model-b", "https://example.com/b.bin".to_owned(), &payload);

        let dir = tempfile::tempdir()?;
        for spec in [&spec_a, &spec_b] {
            let path = dir.path().join(model_rel_file(spec));
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            bistre_protocol::atomic_write_bytes_private(&path, &payload)?;
        }

        let stats = Arc::new(MockRuntimeStats::default());
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec_a, spec_b],
            None,
            Arc::new(MockRuntime {
                stats: Arc::clone(&stats),
            }),
            Duration::from_millis(80),
        );

        assert_eq!(stats.loads.load(Ordering::SeqCst), 0);
        assert_eq!(mgr.status().active_loaded_model_id, None);

        // First call lazy-loads model-a using raw 16 kHz mono PCM16.
        let pcm = vec![0_u8; 3200];
        let res1 = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(pcm.clone()),
                model_id: None,
                language: Some("en".to_owned()),
            })
            .await?;
        assert_eq!(res1.model_id, "model-a");
        assert!(res1.text.starts_with("transcript:model-a:en:"));
        assert_eq!(stats.loads.load(Ordering::SeqCst), 1);
        assert_eq!(
            mgr.status().active_loaded_model_id.as_deref(),
            Some("model-a")
        );

        // Switching to model-b unloads model-a first, then loads model-b.
        mgr.select_model("model-b")?;
        let wav = wrap_pcm16_as_wav(&pcm, 16_000);
        let res2 = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Wav(wav),
                model_id: None,
                language: None,
            })
            .await?;
        assert_eq!(res2.model_id, "model-b");
        assert_eq!(stats.loads.load(Ordering::SeqCst), 2);
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 1);

        // Idle timeout automatically unloads model-b.
        tokio::time::sleep(Duration::from_millis(180)).await;
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 2);
        assert_eq!(mgr.status().active_loaded_model_id, None);

        // Explicit unload after reload reclaims immediately.
        let _res3 = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(pcm),
                model_id: Some("model-a".to_owned()),
                language: None,
            })
            .await?;
        assert_eq!(stats.loads.load(Ordering::SeqCst), 3);
        mgr.unload().await;
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 3);
        assert_eq!(mgr.status().active_loaded_model_id, None);
        Ok(())
    }

    #[tokio::test]
    async fn transcribe_errors_on_missing_model_and_invalid_audio() -> TestResult {
        let dir = tempfile::tempdir()?;
        let mgr = LocalSttManager::new(dir.path().to_path_buf());
        let missing = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(vec![0_u8; 64]),
                model_id: None,
                language: None,
            })
            .await
            .err()
            .ok_or("missing model must fail")?;
        assert_eq!(
            missing,
            LocalSttError::ModelNotInstalled("whisper-base".to_owned())
        );

        assert!(matches!(
            normalize_audio_to_wav(&AudioSegment::Pcm16Mono16k(Vec::new())),
            Err(LocalSttError::InvalidAudio(_))
        ));
        assert!(matches!(
            normalize_audio_to_wav(&AudioSegment::Pcm16Mono16k(vec![1, 2, 3])),
            Err(LocalSttError::InvalidAudio(_))
        ));
        assert!(matches!(
            normalize_audio_to_wav(&AudioSegment::Wav(b"not-a-wav".to_vec())),
            Err(LocalSttError::InvalidAudio(_))
        ));
        let bad_rate_wav = wrap_pcm16_as_wav(&[0_u8; 64], 24_000);
        assert!(matches!(
            normalize_audio_to_wav(&AudioSegment::Wav(bad_rate_wav)),
            Err(LocalSttError::InvalidAudio(_))
        ));

        let multipart = build_inference_multipart("bnd", b"RIFF", Some("fr"));
        let mp_str = String::from_utf8_lossy(&multipart);
        assert!(mp_str.contains("name=\"response_format\""));
        assert!(mp_str.contains("name=\"language\"\r\n\r\nfr"));
        assert!(mp_str.contains("filename=\"segment.wav\""));
        let _runtime = WhisperServerRuntime::new(dir.path().to_path_buf());
        Ok(())
    }
}
