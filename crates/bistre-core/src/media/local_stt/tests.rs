//! Unit tests for local offline desktop STT catalog, model lifecycle, and idle-unload worker.

use std::collections::BTreeSet;

use bistre_protocol::DiagnosticKey;

use super::LocalSttError;
use super::catalog::{
    ModelTier, RuntimeArchiveKind, catalog_models, catalog_runtimes, current_runtime_spec,
    default_model_id, find_model, find_runtime, is_valid_model_id, model_rel_dir, model_rel_file,
    whisper_server_bin_name,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn catalog_exposes_valid_curated_tiers_checksums() -> TestResult {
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
fn catalog_exposes_valid_curated_runtimes() -> TestResult {
    let runtimes = catalog_runtimes();
    assert_eq!(runtimes.len(), 4);
    for spec in runtimes {
        assert!(
            spec.download_url
                .starts_with("https://github.com/ggml-org/whisper.cpp/releases/download/b5907/")
        );
        assert!(spec.size_bytes > 0);
        assert_eq!(spec.sha256.len(), 64);
        assert!(
            spec.sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
            "runtime sha256 must be lowercase hex"
        );
    }
    let linux_x64 = find_runtime("linux", "x86_64").ok_or("linux x86_64 runtime missing")?;
    assert_eq!(linux_x64.archive_kind, RuntimeArchiveKind::TarGz);
    assert_eq!(linux_x64.size_bytes, 10_413_708);
    let win_x64 = find_runtime("windows", "x86_64").ok_or("windows x86_64 runtime missing")?;
    assert_eq!(win_x64.archive_kind, RuntimeArchiveKind::Zip);
    assert_eq!(win_x64.size_bytes, 9_168_428);
    assert!(find_runtime("linux", "aarch64").is_some());
    assert!(find_runtime("windows", "aarch64").is_some());
    assert!(find_runtime("android", "aarch64").is_none());
    if matches!(std::env::consts::OS, "linux" | "windows")
        && matches!(std::env::consts::ARCH, "x86_64" | "aarch64")
    {
        assert!(current_runtime_spec().is_some());
    }
    assert!(whisper_server_bin_name().starts_with("whisper-server"));
    Ok(())
}

#[test]
fn model_id_validation_rejects_traversal_invalid_chars() {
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
    assert!(!mgr.status().runtime_installed);
    assert_eq!(
        mgr.ensure_runtime_installed().await.err(),
        Some(LocalSttError::UnsupportedPlatform)
    );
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
    use std::io::Write as _;
    use std::path::Path;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use bistre_crypto::sha256_hex;
    use flate2::Compression;
    use flate2::write::GzEncoder;
    use tokio::sync::Notify;

    use crate::media::local_stt::catalog::{
        LocalSttRuntimeSpec, MODELS_STT_RUNTIMES_REL_DIR, RuntimeArchiveKind, model_rel_file,
        model_rel_part_file, whisper_server_bin_name,
    };
    use crate::media::local_stt::runtime::{
        RUNTIME_MANIFEST_FILENAME, RuntimeManifest, extract_runtime_archive,
        is_managed_runtime_installed, runtime_binary_path, runtime_dir_path,
        validate_and_flatten_archive_entry,
    };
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
    use bistre_platform::http_clients::ota_client;
    use bistre_platform::mini_zip::MiniZipWriter;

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

    fn seed_dummy_runtime(
        data_dir: &Path,
    ) -> Result<LocalSttRuntimeSpec, Box<dyn std::error::Error>> {
        let rt_spec = LocalSttRuntimeSpec {
            os: std::env::consts::OS,
            arch: std::env::consts::ARCH,
            archive_kind: if cfg!(windows) {
                RuntimeArchiveKind::Zip
            } else {
                RuntimeArchiveKind::TarGz
            },
            filename: "dummy-runtime.tar.gz",
            size_bytes: 26,
            download_url: "https://example.com/dummy-runtime.tar.gz",
            sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        };
        let rt_dir = runtime_dir_path(data_dir, &rt_spec);
        std::fs::create_dir_all(&rt_dir)?;
        let bin_name = whisper_server_bin_name();
        bistre_protocol::atomic_write_bytes_private(
            &rt_dir.join(bin_name),
            b"fake-whisper-server-binary",
        )?;
        let manifest = RuntimeManifest {
            sha256: rt_spec.sha256.to_owned(),
            files: vec![bin_name.to_owned()],
        };
        let manifest_bytes = serde_json::to_vec(&manifest)?;
        bistre_protocol::atomic_write_bytes_private(
            &rt_dir.join(RUNTIME_MANIFEST_FILENAME),
            &manifest_bytes,
        )?;
        Ok(rt_spec)
    }

    fn build_test_tar_gz(
        entries: &[(&str, u8, &[u8], Option<&str>)],
    ) -> Result<Vec<u8>, std::io::Error> {
        let mut tar_bytes = Vec::new();
        for (name, typeflag, payload, linkname) in entries {
            let mut header = [0_u8; 512];
            let name_bytes = name.as_bytes();
            let copy_len = name_bytes.len().min(100);
            if let (Some(dst), Some(src)) = (header.get_mut(..copy_len), name_bytes.get(..copy_len))
            {
                dst.copy_from_slice(src);
            }
            header[100..108].copy_from_slice(b"0000755\0");
            header[108..116].copy_from_slice(b"0000000\0");
            header[116..124].copy_from_slice(b"0000000\0");
            let size_octal = format!("{:011o}\0", payload.len());
            header[124..136].copy_from_slice(size_octal.as_bytes());
            header[136..148].copy_from_slice(b"00000000000\0");
            header[148..156].fill(b' ');
            header[156] = *typeflag;
            if let Some(target) = linkname {
                let tb = target.as_bytes();
                let tlen = tb.len().min(100);
                if let (Some(dst), Some(src)) = (header.get_mut(157..157 + tlen), tb.get(..tlen)) {
                    dst.copy_from_slice(src);
                }
            }
            header[257..263].copy_from_slice(b"ustar\0");
            header[263..265].copy_from_slice(b"00");
            let chksum: u64 = header.iter().map(|&b| u64::from(b)).sum();
            let chk_str = format!("{chksum:06o}\0 ");
            header[148..156].copy_from_slice(chk_str.as_bytes());
            tar_bytes.extend_from_slice(&header);
            tar_bytes.extend_from_slice(payload);
            let pad = (512 - (payload.len() % 512)) % 512;
            tar_bytes.resize(tar_bytes.len() + pad, 0);
        }
        tar_bytes.resize(tar_bytes.len() + 1024, 0);
        let mut enc = GzEncoder::new(Vec::new(), Compression::fast());
        enc.write_all(&tar_bytes)?;
        enc.finish()
    }

    fn build_test_zip(entries: &[(&str, &[u8])]) -> Result<Vec<u8>, std::io::Error> {
        let mut cursor = std::io::Cursor::new(Vec::new());
        let mut zip = MiniZipWriter::new(&mut cursor);
        for (name, payload) in entries {
            zip.start_file(*name, true)?;
            zip.write_all(payload)?;
        }
        zip.finish()?;
        Ok(cursor.into_inner())
    }

    fn make_test_runtime_spec(
        url: String,
        kind: RuntimeArchiveKind,
        filename: &'static str,
        archive_bytes: &[u8],
    ) -> LocalSttRuntimeSpec {
        LocalSttRuntimeSpec {
            os: std::env::consts::OS,
            arch: std::env::consts::ARCH,
            archive_kind: kind,
            filename,
            size_bytes: u64::try_from(archive_bytes.len()).unwrap_or(0),
            download_url: leak_str(url),
            sha256: leak_str(sha256_hex(archive_bytes)),
        }
    }

    #[tokio::test]
    async fn atomic_download_reports_progress_verifies_sha256_removes_cleanly() -> TestResult {
        let payload = vec![0x5A_u8; 24 * 1024];
        let server = MockServer::start(vec![Scripted::bytes(&payload)]).await?;
        let spec = make_test_spec(
            "test-fast",
            format!("{}/model.bin", server.base()),
            &payload,
        );

        let dir = tempfile::tempdir()?;
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let stats = Arc::new(MockRuntimeStats::default());
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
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
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let part_path = dir.path().join(model_rel_part_file(&spec));
        if let Some(parent) = part_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&part_path, prefix)?;

        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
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
    async fn download_rejects_checksum_size_mismatch_without_leaving() -> TestResult {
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
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![bad_sha_spec, bad_size_spec],
            Some(rt_spec),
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
    async fn download_cancellation_aborts_stream_cleans_partial_file() -> TestResult {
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
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let mgr = Arc::new(LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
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
    async fn lazy_load_transcribe_idle_unload_explicit_unload_lifecycle() -> TestResult {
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
    async fn transcribe_errors_on_missing_model_invalid_audio() -> TestResult {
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

    #[test]
    fn runtime_tar_gz_extraction_flattens_prefixes_sets_unix_mode() -> TestResult {
        let dir = tempfile::tempdir()?;
        let archive_path = dir.path().join("whisper.tar.gz");
        let bin_dir = dir.path().join("bin");
        let archive = build_test_tar_gz(&[
            ("whisper-bin/bin/", b'5', b"", None),
            ("whisper-bin/bin/whisper-server", b'0', b"ELF-bin", None),
            (
                "whisper-bin/lib/libwhisper.so.1.7.6",
                b'0',
                b"ELF-so-payload",
                None,
            ),
            (
                "whisper-bin/lib/libwhisper.so.1",
                b'2',
                b"",
                Some("libwhisper.so.1.7.6"),
            ),
            ("whisper-bin/README.md", b'0', b"ignored-readme", None),
        ])?;
        bistre_protocol::atomic_write_bytes_private(&archive_path, &archive)?;

        let extracted =
            extract_runtime_archive(&archive_path, RuntimeArchiveKind::TarGz, &bin_dir)?;
        assert_eq!(extracted.len(), 3);
        assert_eq!(
            bistre_protocol::read_bounded_bytes(&bin_dir.join("whisper-server"), 16 * 1024 * 1024)?,
            b"ELF-bin"
        );
        assert_eq!(
            bistre_protocol::read_bounded_bytes(
                &bin_dir.join("libwhisper.so.1.7.6"),
                16 * 1024 * 1024
            )?,
            b"ELF-so-payload"
        );
        assert_eq!(
            bistre_protocol::read_bounded_bytes(
                &bin_dir.join("libwhisper.so.1"),
                16 * 1024 * 1024
            )?,
            b"ELF-so-payload"
        );
        assert!(std::fs::symlink_metadata(bin_dir.join("README.md")).is_err());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt as _;
            let mode = std::fs::metadata(bin_dir.join("whisper-server"))?
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o755);
        }
        Ok(())
    }

    #[test]
    fn runtime_zip_extraction_flattens_prefixes_installs_exe_dlls() -> TestResult {
        let dir = tempfile::tempdir()?;
        let archive_path = dir.path().join("whisper.zip");
        let bin_dir = dir.path().join("bin");
        let archive = build_test_zip(&[
            ("Release/whisper-server.exe", b"MZ-server-exe"),
            ("Release/whisper.dll", b"MZ-whisper-dll"),
            ("Release/ggml-cpu.dll", b"MZ-ggml-dll"),
            ("Release/LICENSE", b"MIT"),
        ])?;
        bistre_protocol::atomic_write_bytes_private(&archive_path, &archive)?;

        let extracted = extract_runtime_archive(&archive_path, RuntimeArchiveKind::Zip, &bin_dir)?;
        assert_eq!(extracted.len(), 3);
        assert_eq!(
            bistre_protocol::read_bounded_bytes(
                &bin_dir.join("whisper-server.exe"),
                16 * 1024 * 1024
            )?,
            b"MZ-server-exe"
        );
        assert_eq!(
            bistre_protocol::read_bounded_bytes(&bin_dir.join("whisper.dll"), 16 * 1024 * 1024)?,
            b"MZ-whisper-dll"
        );
        assert_eq!(
            bistre_protocol::read_bounded_bytes(&bin_dir.join("ggml-cpu.dll"), 16 * 1024 * 1024)?,
            b"MZ-ggml-dll"
        );
        assert!(std::fs::symlink_metadata(bin_dir.join("LICENSE")).is_err());
        Ok(())
    }

    #[test]
    fn runtime_archive_extraction_rejects_path_traversal_absolute_paths() -> TestResult {
        let dir = tempfile::tempdir()?;
        let bin_dir = dir.path().join("bin");

        for bad in [
            "../whisper-server",
            "bin/../../escape/whisper-server",
            "/etc/whisper-server",
            "C:\\Windows\\whisper-server.exe",
            "Release/CON",
        ] {
            assert!(
                validate_and_flatten_archive_entry(bad).is_err(),
                "must reject unsafe archive path: {bad}"
            );
        }

        let bad_tar = dir.path().join("evil.tar.gz");
        bistre_protocol::atomic_write_bytes_private(
            &bad_tar,
            &build_test_tar_gz(&[("../escape/whisper-server", b'0', b"evil", None)])?,
        )?;
        assert!(matches!(
            extract_runtime_archive(&bad_tar, RuntimeArchiveKind::TarGz, &bin_dir),
            Err(LocalSttError::RuntimeUnavailable(_))
        ));

        let bad_zip = dir.path().join("evil.zip");
        bistre_protocol::atomic_write_bytes_private(
            &bad_zip,
            &build_test_zip(&[("/abs/whisper-server.exe", b"evil")])?,
        )?;
        assert!(matches!(
            extract_runtime_archive(&bad_zip, RuntimeArchiveKind::Zip, &bin_dir),
            Err(LocalSttError::RuntimeUnavailable(_))
        ));
        assert!(std::fs::symlink_metadata(dir.path().join("escape")).is_err());
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_ld_library_path_prepends_managed_bin_dir() {
        use crate::media::local_stt::worker::prepend_ld_library_path;
        use std::ffi::OsString;

        let bin_dir = Path::new("/tmp/bistre/models/stt/bin");
        assert_eq!(
            prepend_ld_library_path(bin_dir, None),
            OsString::from("/tmp/bistre/models/stt/bin")
        );
        assert_eq!(
            prepend_ld_library_path(bin_dir, Some(OsString::new())),
            OsString::from("/tmp/bistre/models/stt/bin")
        );
        assert_eq!(
            prepend_ld_library_path(bin_dir, Some(OsString::from("/usr/local/lib:/opt/lib"))),
            OsString::from("/tmp/bistre/models/stt/bin:/usr/local/lib:/opt/lib")
        );
    }

    #[tokio::test]
    async fn download_model_auto_provisions_runtime_updates_status() -> TestResult {
        let model_payload = vec![0x3C_u8; 8 * 1024];
        let (kind, archive_name, archive_bytes) = if cfg!(windows) {
            (
                RuntimeArchiveKind::Zip,
                "whisper-bin-x64.zip",
                build_test_zip(&[
                    ("Release/whisper-server.exe", b"MZ-runtime"),
                    ("Release/whisper.dll", b"MZ-dll"),
                ])?,
            )
        } else {
            (
                RuntimeArchiveKind::TarGz,
                "whisper-bin-ubuntu-x64.tar.gz",
                build_test_tar_gz(&[
                    ("bin/whisper-server", b'0', b"ELF-runtime", None),
                    ("lib/libwhisper.so", b'0', b"ELF-so", None),
                ])?,
            )
        };

        let server = MockServer::start(vec![
            Scripted::bytes(&archive_bytes),
            Scripted::bytes(&model_payload),
        ])
        .await?;
        let rt_spec = make_test_runtime_spec(
            format!("{}/{archive_name}", server.base()),
            kind,
            archive_name,
            &archive_bytes,
        );
        let model_spec = make_test_spec(
            "test-auto-rt",
            format!("{}/model.bin", server.base()),
            &model_payload,
        );

        let dir = tempfile::tempdir()?;
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![model_spec],
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );

        assert!(!mgr.status().runtime_installed);
        let installed_model = mgr.download_model(model_spec.id, |_| {}).await?;
        assert!(std::fs::symlink_metadata(&installed_model).is_ok());
        assert!(mgr.status().runtime_installed);
        let rt_dir = runtime_dir_path(dir.path(), &rt_spec);
        assert!(std::fs::symlink_metadata(rt_dir.join(whisper_server_bin_name())).is_ok());
        assert!(std::fs::symlink_metadata(rt_dir.join(RUNTIME_MANIFEST_FILENAME)).is_ok());
        assert!(std::fs::symlink_metadata(rt_dir.join(format!("{archive_name}.part"))).is_err());

        // Subsequent ensure_runtime_installed is a fast local no-op (no HTTP request).
        let bin_path = mgr.ensure_runtime_installed().await?;
        assert_eq!(bin_path, runtime_binary_path(dir.path(), &rt_spec));
        let reqs = server.finish().await;
        assert_eq!(reqs.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn runtime_download_cleans_part_file_on_checksum_mismatch_cancel() -> TestResult {
        let good_archive = build_test_tar_gz(&[("whisper-server", b'0', b"good-bin", None)])?;
        let bad_archive = vec![0xEE_u8; good_archive.len()];
        let sent_notify = Arc::new(Notify::new());
        let slow_prefix = vec![0x11_u8; 2048];
        let slow_len = 64 * 1024_u64;

        let server = MockServer::start(vec![
            Scripted::bytes(&bad_archive),
            Scripted::bytes(&slow_prefix)
                .with_header("Content-Length", &slow_len.to_string())
                .notify_on_sent(Arc::clone(&sent_notify)),
        ])
        .await?;

        let rt_spec = make_test_runtime_spec(
            format!("{}/rt.tar.gz", server.base()),
            RuntimeArchiveKind::TarGz,
            "rt.tar.gz",
            &good_archive,
        );
        let model_spec = make_test_spec(
            "test-rt-fail",
            format!("{}/model.bin", server.base()),
            b"model-bytes",
        );

        let dir = tempfile::tempdir()?;
        let mgr = Arc::new(LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![model_spec],
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        ));

        let sha_err = mgr
            .ensure_runtime_installed()
            .await
            .err()
            .ok_or("runtime sha mismatch must fail")?;
        assert!(matches!(sha_err, LocalSttError::ChecksumMismatch { .. }));
        let runtimes_root = dir.path().join(MODELS_STT_RUNTIMES_REL_DIR);
        let leftover_after_sha = std::fs::read_dir(&runtimes_root).map_or(0, Iterator::count);
        assert_eq!(leftover_after_sha, 0);
        assert!(!mgr.status().runtime_installed);

        let mgr_cancel = Arc::clone(&mgr);
        let dl_task = crate::task_spawn::spawn_erased_value(async move {
            mgr_cancel.download_model(model_spec.id, |_| {}).await
        });
        sent_notify.notified().await;
        assert!(mgr.cancel_download(model_spec.id));
        let cancel_err = dl_task
            .await?
            .err()
            .ok_or("cancelled runtime download must fail")?;
        assert!(matches!(cancel_err, LocalSttError::DownloadCancelled(_)));
        let leftover_after_cancel = std::fs::read_dir(&runtimes_root).map_or(0, Iterator::count);
        assert_eq!(leftover_after_cancel, 0);
        assert!(!mgr.status().runtime_installed);
        drop(server.finish().await);
        Ok(())
    }

    fn write_mock_stdio_noise(noise: &[u8]) -> std::io::Result<()> {
        std::io::stdout().write_all(noise)?;
        std::io::stdout().flush()?;
        std::io::stderr().write_all(noise)?;
        std::io::stderr().flush()?;
        Ok(())
    }

    fn read_mock_http_request(stream: &mut std::net::TcpStream) -> std::io::Result<String> {
        use std::io::Read as _;

        let mut buf = Vec::with_capacity(4096);
        let mut chunk = [0_u8; 2048];
        let mut header_end: Option<usize> = None;
        while buf.len() < 16 * 1024 {
            let n = stream.read(&mut chunk)?;
            if n == 0 {
                break;
            }
            if let Some(slice) = chunk.get(..n) {
                buf.extend_from_slice(slice);
            }
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                header_end = Some(pos + 4);
                break;
            }
        }
        let head_len = header_end.unwrap_or(buf.len());
        let head = String::from_utf8_lossy(buf.get(..head_len).unwrap_or(&[])).into_owned();

        let content_len = head
            .lines()
            .find_map(|line| {
                let (name, val) = line.split_once(':')?;
                if !name.trim().eq_ignore_ascii_case("content-length") {
                    return None;
                }
                match val.trim().parse::<usize>() {
                    Ok(len) => Some(len),
                    Err(_) => None,
                }
            })
            .unwrap_or(0)
            .min(1024 * 1024);
        let mut body_read = buf.len().saturating_sub(head_len);
        while body_read < content_len {
            let remaining = content_len.saturating_sub(body_read).min(chunk.len());
            let Some(target) = chunk.get_mut(..remaining) else {
                break;
            };
            let n = stream.read(target)?;
            if n == 0 {
                break;
            }
            body_read = body_read.saturating_add(n);
        }
        Ok(head)
    }

    fn serve_noisy_mock_listener(
        listener: &std::net::TcpListener,
        noise: &[u8],
    ) -> std::io::Result<()> {
        for accepted in listener.incoming() {
            let mut stream = match accepted {
                Ok(stream) => stream,
                Err(err) => {
                    tracing::debug!(error = %err, "mock whisper server accept error");
                    continue;
                }
            };
            let req_head = match read_mock_http_request(&mut stream) {
                Ok(head) if !head.is_empty() => head,
                Ok(_) => continue,
                Err(err) => {
                    tracing::debug!(error = %err, "mock whisper server client read error");
                    continue;
                }
            };
            let response: Vec<u8> = if req_head.starts_with("GET /health") {
                b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".to_vec()
            } else if req_head.starts_with("POST /inference") {
                write_mock_stdio_noise(noise)?;
                let body = r#"{"text":"noisy worker ok"}"#;
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .into_bytes()
            } else {
                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
            };
            if let Err(err) = stream.write_all(&response).and_then(|()| stream.flush()) {
                tracing::debug!(error = %err, "mock whisper server client write error");
                continue;
            }
            if let Err(err) = stream.shutdown(std::net::Shutdown::Write) {
                tracing::debug!(error = %err, "mock whisper server client shutdown error");
            }
        }
        Ok(())
    }

    /// Child process entrypoint for `whisper_server_runtime_does_not_deadlock_on_noisy_stdio`.
    /// Active only when invoked with `bistre-whisper-mock-server`.
    #[test]
    fn noisy_mock_whisper_server_entry() -> std::io::Result<()> {
        use std::net::TcpListener;

        let args: Vec<String> = std::env::args_os()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        if !args.iter().any(|a| a == "bistre-whisper-mock-server") {
            return Ok(());
        }
        let port: u16 = std::env::var("BISTRE_TEST_WHISPER_PORT")
            .map_err(std::io::Error::other)?
            .parse()
            .map_err(std::io::Error::other)?;

        // Emit >128 KiB to both stdout and stderr before binding and serving HTTP.
        let noise = vec![b'X'; 192 * 1024];
        write_mock_stdio_noise(&noise)?;

        let listener = TcpListener::bind(("127.0.0.1", port))?;
        serve_noisy_mock_listener(&listener, &noise)
    }

    /// Child process entrypoint that exits once with `AddrInUse` on first spawn, then serves normally.
    #[test]
    fn exit_once_mock_whisper_server_entry() -> std::io::Result<()> {
        use std::net::TcpListener;

        let args: Vec<String> = std::env::args_os()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        if !args.iter().any(|a| a == "bistre-whisper-mock-server") {
            return Ok(());
        }
        let data_dir = std::path::PathBuf::from(
            std::env::var_os("BISTRE_TEST_WHISPER_DATA_DIR")
                .ok_or_else(|| std::io::Error::other("missing BISTRE_TEST_WHISPER_DATA_DIR"))?,
        );
        let sentinel = data_dir.join("simulated-startup-exit.flag");
        if std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&sentinel)
            .is_ok()
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AddrInUse,
                "simulated_ephemeral_port_collision",
            ));
        }
        let port: u16 = std::env::var("BISTRE_TEST_WHISPER_PORT")
            .map_err(std::io::Error::other)?
            .parse()
            .map_err(std::io::Error::other)?;
        let listener = TcpListener::bind(("127.0.0.1", port))?;
        serve_noisy_mock_listener(&listener, &[])
    }

    #[tokio::test]
    async fn whisper_server_runtime_does_not_deadlock_on_noisy_stdio() -> TestResult {
        let dir = tempfile::tempdir()?;
        let exe = std::env::current_exe()?;
        let dummy_model = dir.path().join("ggml-dummy.bin");
        bistre_protocol::atomic_write_bytes_private(&dummy_model, b"dummy")?;

        let runtime = WhisperServerRuntime::with_test_binary(
            dir.path().to_path_buf(),
            exe,
            Some(
                "media::local_stt::tests::desktop_tests::noisy_mock_whisper_server_entry"
                    .to_owned(),
            ),
        );
        let mut handle = tokio::time::timeout(
            Duration::from_secs(15),
            runtime.load_model("test-noisy", &dummy_model),
        )
        .await??;

        let wav = wrap_pcm16_as_wav(&vec![0_u8; 3200], 16_000);
        let text1 =
            tokio::time::timeout(Duration::from_secs(10), handle.transcribe(&wav, Some("en")))
                .await??;
        let text2 =
            tokio::time::timeout(Duration::from_secs(10), handle.transcribe(&wav, Some("en")))
                .await??;
        assert_eq!(text1, "noisy worker ok");
        assert_eq!(text2, "noisy worker ok");
        assert!(handle.is_alive());
        handle.shutdown().await;
        Ok(())
    }

    #[tokio::test]
    async fn worker_evicts_failed_handle_reloads_cleanly_on_next_transcription() -> TestResult {
        #[derive(Debug)]
        struct FailFirstHandle {
            should_fail: bool,
            stats: Arc<MockRuntimeStats>,
        }

        impl LoadedWorkerHandle for FailFirstHandle {
            fn transcribe<'a>(
                &'a self,
                _wav_bytes: &'a [u8],
                _language: Option<&'a str>,
            ) -> RuntimeFuture<'a, Result<String, LocalSttError>> {
                let fail = self.should_fail;
                let stats = Arc::clone(&self.stats);
                Box::pin(async move {
                    stats.transcriptions.fetch_add(1, Ordering::SeqCst);
                    if fail {
                        Err(LocalSttError::TranscriptionFailed(
                            "simulated_worker_failure".to_owned(),
                        ))
                    } else {
                        Ok("recovered".to_owned())
                    }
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
        struct FailFirstRuntime {
            stats: Arc<MockRuntimeStats>,
        }

        impl SttRuntime for FailFirstRuntime {
            fn load_model<'a>(
                &'a self,
                _model_id: &'a str,
                _model_path: &'a Path,
            ) -> RuntimeFuture<'a, Result<Box<dyn LoadedWorkerHandle>, LocalSttError>> {
                let stats = Arc::clone(&self.stats);
                Box::pin(async move {
                    let load_idx = stats.loads.fetch_add(1, Ordering::SeqCst);
                    Ok(Box::new(FailFirstHandle {
                        should_fail: load_idx == 0,
                        stats,
                    }) as Box<dyn LoadedWorkerHandle>)
                })
            }
        }

        let payload = b"ggml-fake-weights".to_vec();
        let spec = make_test_spec(
            "model-fail",
            "https://example.com/fail.bin".to_owned(),
            &payload,
        );
        let dir = tempfile::tempdir()?;
        let model_path = dir.path().join(model_rel_file(&spec));
        if let Some(parent) = model_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&model_path, &payload)?;

        let stats = Arc::new(MockRuntimeStats::default());
        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            None,
            None,
            Arc::new(FailFirstRuntime {
                stats: Arc::clone(&stats),
            }),
            Duration::from_secs(60),
        );

        let pcm = vec![0_u8; 3200];
        let err = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(pcm.clone()),
                model_id: None,
                language: None,
            })
            .await
            .err()
            .ok_or("first transcription must fail")?;
        assert!(matches!(err, LocalSttError::TranscriptionFailed(_)));
        assert_eq!(stats.loads.load(Ordering::SeqCst), 1);
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 1);
        assert_eq!(mgr.status().active_loaded_model_id, None);

        let res = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(pcm),
                model_id: None,
                language: None,
            })
            .await?;
        assert_eq!(res.text, "recovered");
        assert_eq!(stats.loads.load(Ordering::SeqCst), 2);
        assert_eq!(
            mgr.status().active_loaded_model_id.as_deref(),
            Some("model-fail")
        );
        mgr.unload().await;
        Ok(())
    }

    #[tokio::test]
    async fn incomplete_staging_or_bare_binary_rejected_heals_on_retry() -> TestResult {
        let (kind, archive_name, lib_name, archive_bytes) = if cfg!(windows) {
            (
                RuntimeArchiveKind::Zip,
                "whisper-bin-x64.zip",
                "whisper.dll",
                build_test_zip(&[
                    ("Release/whisper-server.exe", b"MZ-runtime"),
                    ("Release/whisper.dll", b"MZ-dll"),
                ])?,
            )
        } else {
            (
                RuntimeArchiveKind::TarGz,
                "whisper-bin-ubuntu-x64.tar.gz",
                "libwhisper.so",
                build_test_tar_gz(&[
                    ("bin/whisper-server", b'0', b"ELF-runtime", None),
                    ("lib/libwhisper.so", b'0', b"ELF-so", None),
                ])?,
            )
        };

        let server = MockServer::start(vec![Scripted::bytes(&archive_bytes)]).await?;
        let rt_spec = make_test_runtime_spec(
            format!("{}/{archive_name}", server.base()),
            kind,
            archive_name,
            &archive_bytes,
        );

        let dir = tempfile::tempdir()?;
        let runtimes_root = dir.path().join(MODELS_STT_RUNTIMES_REL_DIR);
        let stale_staging = runtimes_root.join(".staging-abandoned");
        let obsolete_dir = runtimes_root.join("0000000000000000");
        let target_dir = runtime_dir_path(dir.path(), &rt_spec);
        std::fs::create_dir_all(&stale_staging)?;
        std::fs::create_dir_all(&obsolete_dir)?;
        std::fs::create_dir_all(&target_dir)?;

        // Bare whisper-server without manifest must not pass installation check.
        bistre_protocol::atomic_write_bytes_private(
            &target_dir.join(whisper_server_bin_name()),
            b"bare-binary",
        )?;
        assert!(!is_managed_runtime_installed(dir.path(), &rt_spec));

        // Manifest listing a missing companion library must also fail installation check.
        let incomplete_manifest = RuntimeManifest {
            sha256: rt_spec.sha256.to_owned(),
            files: vec![whisper_server_bin_name().to_owned(), lib_name.to_owned()],
        };
        bistre_protocol::atomic_write_bytes_private(
            &target_dir.join(RUNTIME_MANIFEST_FILENAME),
            &serde_json::to_vec(&incomplete_manifest)?,
        )?;
        assert!(!is_managed_runtime_installed(dir.path(), &rt_spec));

        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            Vec::new(),
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );
        assert!(!mgr.status().runtime_installed);

        let installed_bin = mgr.ensure_runtime_installed().await?;
        assert_eq!(installed_bin, runtime_binary_path(dir.path(), &rt_spec));
        assert!(mgr.status().runtime_installed);
        assert!(is_managed_runtime_installed(dir.path(), &rt_spec));
        assert!(std::fs::symlink_metadata(&stale_staging).is_err());
        assert!(std::fs::symlink_metadata(&obsolete_dir).is_err());
        assert!(std::fs::symlink_metadata(target_dir.join(lib_name)).is_ok());
        drop(server.finish().await);
        Ok(())
    }

    #[tokio::test]
    async fn remove_model_awaits_paused_download_before_rename_leaves_not_installed() -> TestResult
    {
        let payload = vec![0x7E_u8; 16 * 1024];
        let server = MockServer::start(vec![Scripted::bytes(&payload)]).await?;
        let spec = make_test_spec(
            "test-remove-race",
            format!("{}/model.bin", server.base()),
            &payload,
        );

        let dir = tempfile::tempdir()?;
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let entered_pre_rename = Arc::new(Notify::new());
        let release_pre_rename = Arc::new(Notify::new());

        let entered_hook = Arc::clone(&entered_pre_rename);
        let release_hook = Arc::clone(&release_pre_rename);
        let mut mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );
        mgr.set_pre_rename_hook(Arc::new(move || {
            let entered = Arc::clone(&entered_hook);
            let release = Arc::clone(&release_hook);
            Box::pin(async move {
                entered.notify_one();
                release.notified().await;
            })
        }));
        let mgr = Arc::new(mgr);

        let _status = mgr.spawn_download_model(spec.id)?;
        entered_pre_rename.notified().await;
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_part_file(&spec))).is_ok());

        let mgr_rm = Arc::clone(&mgr);
        let remove_task =
            crate::task_spawn::spawn_erased_value(
                async move { mgr_rm.remove_model(spec.id).await },
            );

        for _ in 0..5 {
            tokio::task::yield_now().await;
        }
        assert!(
            !remove_task.is_finished(),
            "remove_model must await active download exit before completing"
        );

        release_pre_rename.notify_one();
        let _removed = remove_task.await??;

        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_file(&spec))).is_err());
        assert!(std::fs::symlink_metadata(dir.path().join(model_rel_part_file(&spec))).is_err());
        let st = mgr.status();
        assert_eq!(st.total_disk_bytes, 0);
        assert_eq!(
            st.models.first().map(|m| m.state),
            Some(ModelInstallState::NotInstalled)
        );
        drop(server.finish().await);
        Ok(())
    }

    #[derive(Debug)]
    struct BlockingShutdownHandle {
        model_id: String,
        stats: Arc<MockRuntimeStats>,
        shutdown_entered: Arc<Notify>,
        shutdown_release: Arc<Notify>,
    }

    impl LoadedWorkerHandle for BlockingShutdownHandle {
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
            let entered = Arc::clone(&self.shutdown_entered);
            let release = Arc::clone(&self.shutdown_release);
            Box::pin(async move {
                entered.notify_one();
                release.notified().await;
                stats.unloads.fetch_add(1, Ordering::SeqCst);
            })
        }
    }

    #[derive(Debug)]
    struct BlockingLifecycleRuntime {
        stats: Arc<MockRuntimeStats>,
        load_entered: Option<Arc<Notify>>,
        load_release: Option<Arc<Notify>>,
        shutdown_entered: Option<Arc<Notify>>,
        shutdown_release: Option<Arc<Notify>>,
    }

    impl SttRuntime for BlockingLifecycleRuntime {
        fn load_model<'a>(
            &'a self,
            model_id: &'a str,
            _model_path: &'a Path,
        ) -> RuntimeFuture<'a, Result<Box<dyn LoadedWorkerHandle>, LocalSttError>> {
            let id = model_id.to_owned();
            let stats = Arc::clone(&self.stats);
            let load_entered = self.load_entered.clone();
            let load_release = self.load_release.clone();
            let shutdown_entered = self.shutdown_entered.clone();
            let shutdown_release = self.shutdown_release.clone();
            Box::pin(async move {
                stats.loads.fetch_add(1, Ordering::SeqCst);
                if let (Some(entered), Some(release)) = (load_entered, load_release) {
                    entered.notify_one();
                    release.notified().await;
                }
                if let (Some(entered), Some(release)) = (shutdown_entered, shutdown_release) {
                    return Ok(Box::new(BlockingShutdownHandle {
                        model_id: id,
                        stats,
                        shutdown_entered: entered,
                        shutdown_release: release,
                    }) as Box<dyn LoadedWorkerHandle>);
                }
                Ok(Box::new(MockHandle {
                    model_id: id,
                    stats,
                }) as Box<dyn LoadedWorkerHandle>)
            })
        }
    }

    #[tokio::test]
    async fn remove_model_waits_for_blocked_load_model_unloads_worker() -> TestResult {
        let payload = b"ggml-fake-weights".to_vec();
        let spec = make_test_spec(
            "model-race",
            "https://example.com/race.bin".to_owned(),
            &payload,
        );
        let dir = tempfile::tempdir()?;
        let model_path = dir.path().join(model_rel_file(&spec));
        if let Some(parent) = model_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&model_path, &payload)?;

        let stats = Arc::new(MockRuntimeStats::default());
        let load_entered = Arc::new(Notify::new());
        let load_release = Arc::new(Notify::new());
        let mgr = Arc::new(LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            None,
            None,
            Arc::new(BlockingLifecycleRuntime {
                stats: Arc::clone(&stats),
                load_entered: Some(Arc::clone(&load_entered)),
                load_release: Some(Arc::clone(&load_release)),
                shutdown_entered: None,
                shutdown_release: None,
            }),
            Duration::from_secs(60),
        ));

        let mgr_tx = Arc::clone(&mgr);
        let transcribe_task = crate::task_spawn::spawn_erased_value(async move {
            mgr_tx
                .transcribe(LocalTranscriptionRequest {
                    audio: AudioSegment::Pcm16Mono16k(vec![0_u8; 3200]),
                    model_id: Some(spec.id.to_owned()),
                    language: Some("en".to_owned()),
                })
                .await
        });

        load_entered.notified().await;
        let mgr_rm = Arc::clone(&mgr);
        let remove_task =
            crate::task_spawn::spawn_erased_value(
                async move { mgr_rm.remove_model(spec.id).await },
            );

        for _ in 0..5 {
            tokio::task::yield_now().await;
        }
        assert!(
            !remove_task.is_finished(),
            "remove_model must wait for slot.file_lock while load_model runs"
        );
        assert!(std::fs::symlink_metadata(&model_path).is_ok());

        load_release.notify_one();
        let tx_res = transcribe_task.await??;
        assert_eq!(tx_res.model_id, spec.id);
        let removed = remove_task.await??;
        assert!(removed);
        assert_eq!(stats.loads.load(Ordering::SeqCst), 1);
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 1);
        assert_eq!(mgr.status().active_loaded_model_id, None);
        assert!(std::fs::symlink_metadata(&model_path).is_err());
        Ok(())
    }

    #[tokio::test]
    async fn transcribe_after_remove_model_lock_returns_model_not_installed() -> TestResult {
        let payload = b"ggml-fake-weights".to_vec();
        let spec = make_test_spec(
            "model-lock-order",
            "https://example.com/order.bin".to_owned(),
            &payload,
        );
        let dir = tempfile::tempdir()?;
        let model_path = dir.path().join(model_rel_file(&spec));
        if let Some(parent) = model_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&model_path, &payload)?;

        let stats = Arc::new(MockRuntimeStats::default());
        let shutdown_entered = Arc::new(Notify::new());
        let shutdown_release = Arc::new(Notify::new());
        let mgr = Arc::new(LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            None,
            None,
            Arc::new(BlockingLifecycleRuntime {
                stats: Arc::clone(&stats),
                load_entered: None,
                load_release: None,
                shutdown_entered: Some(Arc::clone(&shutdown_entered)),
                shutdown_release: Some(Arc::clone(&shutdown_release)),
            }),
            Duration::from_secs(60),
        ));

        let _first = mgr
            .transcribe(LocalTranscriptionRequest {
                audio: AudioSegment::Pcm16Mono16k(vec![0_u8; 3200]),
                model_id: Some(spec.id.to_owned()),
                language: None,
            })
            .await?;
        assert_eq!(stats.loads.load(Ordering::SeqCst), 1);

        let mgr_rm = Arc::clone(&mgr);
        let remove_task =
            crate::task_spawn::spawn_erased_value(
                async move { mgr_rm.remove_model(spec.id).await },
            );
        shutdown_entered.notified().await;

        let mgr_tx = Arc::clone(&mgr);
        let transcribe_task = crate::task_spawn::spawn_erased_value(async move {
            mgr_tx
                .transcribe(LocalTranscriptionRequest {
                    audio: AudioSegment::Pcm16Mono16k(vec![0_u8; 3200]),
                    model_id: Some(spec.id.to_owned()),
                    language: None,
                })
                .await
        });

        for _ in 0..5 {
            tokio::task::yield_now().await;
        }
        assert!(
            !transcribe_task.is_finished(),
            "transcribe must wait for slot.file_lock held by remove_model"
        );

        shutdown_release.notify_one();
        assert!(remove_task.await??);
        let err = transcribe_task
            .await?
            .err()
            .ok_or("transcribe after remove_model must fail")?;
        assert_eq!(err, LocalSttError::ModelNotInstalled(spec.id.to_owned()));
        assert_eq!(stats.loads.load(Ordering::SeqCst), 1);
        assert_eq!(stats.unloads.load(Ordering::SeqCst), 1);
        assert_eq!(mgr.status().active_loaded_model_id, None);
        Ok(())
    }

    async fn read_http_request_head(
        stream: &mut tokio::net::TcpStream,
    ) -> Result<String, std::io::Error> {
        use tokio::io::AsyncReadExt as _;
        let mut buf = Vec::with_capacity(1024);
        let mut chunk = [0_u8; 512];
        loop {
            let n = stream.read(&mut chunk).await?;
            if n == 0 {
                break;
            }
            if let Some(slice) = chunk.get(..n) {
                buf.extend_from_slice(slice);
            }
            if buf.windows(4).any(|w| w == b"\r\n\r\n") || buf.len() >= 8192 {
                break;
            }
        }
        Ok(String::from_utf8_lossy(&buf).into_owned())
    }

    #[tokio::test]
    async fn download_206_part_length_drift_restarts_cleanly() -> TestResult {
        use tokio::io::AsyncWriteExt as _;

        let payload: Vec<u8> = (0_u8..=255).cycle().take(16 * 1024).collect();
        let split = 4 * 1024;
        let prefix = payload.get(..split).ok_or("prefix slice")?;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;

        let spec = make_test_spec(
            "test-206-drift",
            format!("http://{addr}/drift.bin"),
            &payload,
        );
        let dir = tempfile::tempdir()?;
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let part_path = dir.path().join(model_rel_part_file(&spec));
        if let Some(parent) = part_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&part_path, prefix)?;

        let drift_path = part_path.clone();
        let full_payload = payload.clone();
        let server_task = crate::task_spawn::spawn_erased_value(async move {
            let (mut s1, _) = listener.accept().await?;
            let req1 = read_http_request_head(&mut s1).await?;
            // Shrink .part after prepare_download_paths but before open_and_hash_part.
            bistre_protocol::atomic_write_bytes_private(&drift_path, &[0x11_u8; 1024])
                .map_err(std::io::Error::other)?;
            let rem = full_payload.len().saturating_sub(split);
            let head1 = format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nContent-Range: bytes {split}-{}/{}\r\nContent-Length: {rem}\r\n\r\n",
                full_payload.len() - 1,
                full_payload.len()
            );
            s1.write_all(head1.as_bytes()).await?;
            s1.flush().await?;

            // Keep s1 open without sending the 206 body to prove fail-fast abort.
            let (mut s2, _) = listener.accept().await?;
            let req2 = read_http_request_head(&mut s2).await?;
            let head2 = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                full_payload.len()
            );
            s2.write_all(head2.as_bytes()).await?;
            s2.write_all(&full_payload).await?;
            s2.flush().await?;
            drop(s1);
            Ok::<(String, String), std::io::Error>((req1, req2))
        });

        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );

        let installed =
            tokio::time::timeout(Duration::from_secs(10), mgr.download_model(spec.id, |_| {}))
                .await??;
        let (req1, req2) = server_task.await??;
        assert!(
            req1.to_ascii_lowercase()
                .contains(&format!("range: bytes={split}-"))
        );
        assert!(!req2.to_ascii_lowercase().contains("range:"));

        let (digest, len) = bistre_crypto::sha256_file(&installed)?;
        assert_eq!(len, spec.size_bytes);
        assert_eq!(digest, spec.sha256);
        Ok(())
    }

    #[tokio::test]
    async fn download_206_mismatched_content_range_restarts_cleanly() -> TestResult {
        let payload: Vec<u8> = (0_u8..=255).cycle().take(16 * 1024).collect();
        let split = 4 * 1024;
        let prefix = payload.get(..split).ok_or("prefix slice")?;
        let bad_range = format!("bytes 0-{}/{}", payload.len() - 1, payload.len());
        let server = MockServer::start(vec![
            Scripted {
                status: 206,
                headers: vec![
                    (
                        "Content-Type".to_owned(),
                        "application/octet-stream".to_owned(),
                    ),
                    ("Content-Range".to_owned(), bad_range),
                    ("Content-Length".to_owned(), payload.len().to_string()),
                ],
                body: ScriptedBody::PartialThenHang(Vec::new()),
            },
            Scripted::bytes(&payload),
        ])
        .await?;

        let spec = make_test_spec(
            "test-206-bad-range",
            format!("{}/bad_range.bin", server.base()),
            &payload,
        );
        let dir = tempfile::tempdir()?;
        let rt_spec = seed_dummy_runtime(dir.path())?;
        let part_path = dir.path().join(model_rel_part_file(&spec));
        if let Some(parent) = part_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&part_path, prefix)?;

        let mgr = LocalSttManager::with_components(
            dir.path().to_path_buf(),
            vec![spec],
            Some(rt_spec),
            Some(ota_client()?),
            Arc::new(MockRuntime {
                stats: Arc::new(MockRuntimeStats::default()),
            }),
            Duration::from_secs(60),
        );

        let installed =
            tokio::time::timeout(Duration::from_secs(10), mgr.download_model(spec.id, |_| {}))
                .await??;
        let (digest, len) = bistre_crypto::sha256_file(&installed)?;
        assert_eq!(len, spec.size_bytes);
        assert_eq!(digest, spec.sha256);

        let reqs = server.finish().await;
        assert_eq!(reqs.len(), 2);
        assert_eq!(
            reqs.first().and_then(|r| r.header("range")),
            Some(format!("bytes={split}-").as_str())
        );
        assert_eq!(reqs.get(1).and_then(|r| r.header("range")), None);
        Ok(())
    }

    #[tokio::test]
    async fn whisper_server_runtime_retries_early_startup_exit_on_fresh_port() -> TestResult {
        let dir = tempfile::tempdir()?;
        let exe = std::env::current_exe()?;
        let dummy_model = dir.path().join("ggml-dummy.bin");
        bistre_protocol::atomic_write_bytes_private(&dummy_model, b"dummy")?;

        let runtime = WhisperServerRuntime::with_test_binary(
            dir.path().to_path_buf(),
            exe,
            Some(
                "media::local_stt::tests::desktop_tests::exit_once_mock_whisper_server_entry"
                    .to_owned(),
            ),
        );
        let mut handle = tokio::time::timeout(
            Duration::from_secs(15),
            runtime.load_model("test-retry", &dummy_model),
        )
        .await??;

        let wav = wrap_pcm16_as_wav(&vec![0_u8; 3200], 16_000);
        let text =
            tokio::time::timeout(Duration::from_secs(10), handle.transcribe(&wav, Some("en")))
                .await??;
        assert_eq!(text, "noisy worker ok");
        assert!(handle.is_alive());
        assert!(
            std::fs::symlink_metadata(dir.path().join("simulated-startup-exit.flag")).is_ok(),
            "first spawn attempt must have executed and exited before retry succeeded"
        );
        handle.shutdown().await;
        Ok(())
    }
}
