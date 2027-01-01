//! On-demand isolated local STT worker lifecycle, lazy loading, and automatic idle-unload.

use std::fmt;
use std::future::Future;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_protocol::lock_or_recover;
use serde::Deserialize;

use crate::media::pcm_audio::parse_wav_info;
#[cfg(test)]
use crate::media::pcm_audio::wrap_pcm16_as_wav;
use crate::tool_spill::err_provider;
use bistre_platform::http_clients::{HttpClient, loopback_client, read_body_capped};
use bistre_platform::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};
use bistre_platform::process_util::{
    ChildContainment, ContainedChild, ContainedStdioConfig, no_window_command,
    resolve_trusted_system_exe, spawn_contained_with_stdio,
};

use super::catalog::{LocalSttRuntimeSpec, current_runtime_spec};
#[cfg(target_os = "linux")]
use super::runtime::runtime_dir_path;
use super::runtime::verified_runtime_binary_path;
use super::{AudioSegment, LocalSttError};

/// Default inactivity window before unloading the local STT worker to reclaim 100% of model RAM.
pub(crate) const DEFAULT_IDLE_UNLOAD_TIMEOUT: Duration = Duration::from_secs(90);
/// Maximum audio segment accepted for one local STT transcription request (32 MiB).
const MAX_AUDIO_SEGMENT_BYTES: usize = 32 * 1024 * 1024;
/// Maximum JSON response body read from the local `whisper-server` worker (2 MiB).
const MAX_WORKER_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
/// Startup readiness budget for `whisper-server` model loading.
const WORKER_READY_TIMEOUT: Duration = Duration::from_secs(30);
/// Maximum startup attempts when a freshly spawned worker exits early (e.g. ephemeral port collision).
const MAX_WORKER_START_ATTEMPTS: usize = 3;
/// Per-segment transcription timeout against the local loopback worker.
const WORKER_TRANSCRIBE_TIMEOUT: Duration = Duration::from_secs(60);

/// Boxed future returned by [`SttRuntime`] operations.
pub(crate) type RuntimeFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Active loaded worker handle returned by [`SttRuntime::load_model`].
pub(crate) trait LoadedWorkerHandle: Send + Sync + fmt::Debug {
    /// Returns `false` if the underlying worker process has already exited.
    fn is_alive(&mut self) -> bool {
        true
    }

    fn transcribe<'a>(
        &'a self,
        wav_bytes: &'a [u8],
        language: Option<&'a str>,
    ) -> RuntimeFuture<'a, Result<String, LocalSttError>>;

    fn shutdown(&mut self) -> RuntimeFuture<'_, ()>;
}

/// Execution backend for loading a GGML model and transcribing WAV segments.
pub(crate) trait SttRuntime: Send + Sync + fmt::Debug {
    fn load_model<'a>(
        &'a self,
        model_id: &'a str,
        model_path: &'a Path,
    ) -> RuntimeFuture<'a, Result<Box<dyn LoadedWorkerHandle>, LocalSttError>>;
}

struct ActiveWorkerSlot {
    model_id: String,
    handle: Box<dyn LoadedWorkerHandle>,
}

struct WorkerState {
    active: Option<ActiveWorkerSlot>,
    idle_timer: Option<tokio::task::JoinHandle<()>>,
}

impl fmt::Debug for WorkerState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WorkerState")
            .field(
                "active_model_id",
                &self.active.as_ref().map(|a| &a.model_id),
            )
            .field("idle_timer_armed", &self.idle_timer.is_some())
            .finish()
    }
}

/// Lazy-loading worker coordinator with automatic inactivity unload and explicit memory reclaim.
#[derive(Debug)]
pub(crate) struct LocalSttWorker {
    runtime: Arc<dyn SttRuntime>,
    idle_timeout: Duration,
    state: Arc<tokio::sync::Mutex<WorkerState>>,
    active_model_snapshot: Arc<Mutex<Option<String>>>,
}

impl LocalSttWorker {
    pub(crate) fn new(runtime: Arc<dyn SttRuntime>, idle_timeout: Duration) -> Self {
        Self {
            runtime,
            idle_timeout,
            state: Arc::new(tokio::sync::Mutex::new(WorkerState {
                active: None,
                idle_timer: None,
            })),
            active_model_snapshot: Arc::new(Mutex::new(None)),
        }
    }

    /// Returns the currently loaded model ID without awaiting the worker lock.
    pub(crate) fn active_model_id(&self) -> Option<String> {
        lock_or_recover(&self.active_model_snapshot, "local_stt_active_model").clone()
    }

    /// Lazy-loads `model_id` if needed, transcribes `audio`, and arms the idle-unload timer
    /// only when a healthy worker remains cached.
    pub(crate) async fn transcribe(
        &self,
        model_id: &str,
        model_path: &Path,
        audio: &AudioSegment,
        language: Option<&str>,
    ) -> Result<String, LocalSttError> {
        let wav_bytes = normalize_audio_to_wav(audio)?;
        let mut guard = self.state.lock().await;
        if let Some(timer) = guard.idle_timer.take() {
            timer.abort();
        }

        let needs_reload = match guard.active.as_mut() {
            Some(slot) => slot.model_id != model_id || !slot.handle.is_alive(),
            None => true,
        };
        if needs_reload {
            self.evict_active_locked(&mut guard).await;
            let handle = self.runtime.load_model(model_id, model_path).await?;
            guard.active = Some(ActiveWorkerSlot {
                model_id: model_id.to_owned(),
                handle,
            });
            self.set_active_snapshot(Some(model_id.to_owned()));
        }

        let transcribe_res = match guard.active.as_ref() {
            Some(slot) => slot.handle.transcribe(&wav_bytes, language).await,
            None => Err(LocalSttError::RuntimeUnavailable(
                "worker_missing_after_load".to_owned(),
            )),
        };

        match transcribe_res {
            Ok(text) => {
                let still_alive = guard
                    .active
                    .as_mut()
                    .is_some_and(|slot| slot.handle.is_alive());
                if still_alive {
                    self.arm_idle_timer_locked(&mut guard);
                } else {
                    self.evict_active_locked(&mut guard).await;
                }
                Ok(text)
            }
            Err(err) => {
                self.evict_active_locked(&mut guard).await;
                Err(err)
            }
        }
    }

    /// Immediately shuts down any loaded worker and reclaims OS heap pages.
    pub(crate) async fn unload(&self) {
        let mut guard = self.state.lock().await;
        if let Some(timer) = guard.idle_timer.take() {
            timer.abort();
        }
        self.evict_active_locked(&mut guard).await;
    }

    /// Shuts down the loaded worker and reclaims OS heap pages when `model_id` is active.
    pub(crate) async fn unload_if_model(&self, model_id: &str) {
        let mut guard = self.state.lock().await;
        let matches = guard
            .active
            .as_ref()
            .is_some_and(|slot| slot.model_id == model_id);
        if !matches {
            return;
        }
        if let Some(timer) = guard.idle_timer.take() {
            timer.abort();
        }
        self.evict_active_locked(&mut guard).await;
    }

    async fn evict_active_locked(&self, guard: &mut WorkerState) {
        if let Some(mut old) = guard.active.take() {
            old.handle.shutdown().await;
            self.set_active_snapshot(None);
            bistre_crypto::purge_os_allocator();
        }
    }

    fn set_active_snapshot(&self, model_id: Option<String>) {
        let mut snap = lock_or_recover(&self.active_model_snapshot, "local_stt_active_model");
        *snap = model_id;
    }

    fn arm_idle_timer_locked(&self, guard: &mut WorkerState) {
        if let Some(old_timer) = guard.idle_timer.take() {
            old_timer.abort();
        }
        if self.idle_timeout.is_zero() || guard.active.is_none() {
            return;
        }
        let delay = self.idle_timeout;
        let state = Arc::clone(&self.state);
        let snapshot = Arc::clone(&self.active_model_snapshot);
        guard.idle_timer = Some(crate::task_spawn::spawn_erased(async move {
            tokio::time::sleep(delay).await;
            let mut guard = state.lock().await;
            guard.idle_timer = None;
            if let Some(mut old) = guard.active.take() {
                old.handle.shutdown().await;
                let mut snap = lock_or_recover(&snapshot, "local_stt_active_model");
                *snap = None;
                bistre_crypto::purge_os_allocator();
            }
        }));
    }
}

/// Validates and converts an [`AudioSegment`] into a 16 kHz mono RIFF/WAVE payload.
pub(crate) fn normalize_audio_to_wav(audio: &AudioSegment) -> Result<Vec<u8>, LocalSttError> {
    match audio {
        #[cfg(test)]
        AudioSegment::Pcm16Mono16k(pcm) => {
            if pcm.is_empty() {
                return Err(LocalSttError::InvalidAudio("empty_pcm".to_owned()));
            }
            if pcm.len() > MAX_AUDIO_SEGMENT_BYTES {
                return Err(LocalSttError::InvalidAudio("audio_too_large".to_owned()));
            }
            if pcm.len() % 2 != 0 {
                return Err(LocalSttError::InvalidAudio("unaligned_pcm16".to_owned()));
            }
            Ok(wrap_pcm16_as_wav(pcm, 16_000))
        }
        AudioSegment::Wav(wav) => {
            if wav.is_empty() {
                return Err(LocalSttError::InvalidAudio("empty_wav".to_owned()));
            }
            if wav.len() > MAX_AUDIO_SEGMENT_BYTES {
                return Err(LocalSttError::InvalidAudio("audio_too_large".to_owned()));
            }
            let info = parse_wav_info(wav)
                .ok_or_else(|| LocalSttError::InvalidAudio("invalid_wav_header".to_owned()))?;
            if info.sample_rate_hz != 16_000 || info.channels != 1 || info.bits_per_sample != 16 {
                return Err(LocalSttError::InvalidAudio(
                    "expected_16khz_mono_pcm16_wav".to_owned(),
                ));
            }
            Ok(wav.clone())
        }
    }
}

/// Contained `whisper-server` process runtime communicating over an ephemeral loopback port.
#[derive(Debug, Clone)]
pub(crate) struct WhisperServerRuntime {
    data_dir: PathBuf,
    runtime_spec: Option<LocalSttRuntimeSpec>,
    explicit_bin: Option<PathBuf>,
    #[cfg(test)]
    test_entry_filter: Option<String>,
}

impl WhisperServerRuntime {
    pub(crate) fn new(data_dir: PathBuf) -> Self {
        Self {
            data_dir,
            runtime_spec: current_runtime_spec().copied(),
            explicit_bin: None,
            #[cfg(test)]
            test_entry_filter: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn with_test_binary(
        data_dir: PathBuf,
        bin: PathBuf,
        test_entry_filter: Option<String>,
    ) -> Self {
        Self {
            data_dir,
            runtime_spec: current_runtime_spec().copied(),
            explicit_bin: Some(bin),
            test_entry_filter,
        }
    }

    /// Resolves the `whisper-server` executable from explicit path, verified immutable runtime dir, or `PATH`.
    fn resolve_binary(&self) -> Result<PathBuf, LocalSttError> {
        if let Some(ref bin) = self.explicit_bin {
            if is_regular_file(bin) {
                return Ok(bin.clone());
            }
            return Err(LocalSttError::RuntimeUnavailable(
                "configured_binary_missing".to_owned(),
            ));
        }
        if let Some(ref spec) = self.runtime_spec
            && let Some(app_bin) = verified_runtime_binary_path(&self.data_dir, spec)
        {
            return Ok(app_bin);
        }
        for candidate in ["whisper-server", "whisper-cpp-server"] {
            if let Some(found) = resolve_trusted_system_exe(candidate) {
                return Ok(found);
            }
        }
        Err(LocalSttError::RuntimeUnavailable(
            "whisper_server_not_found".to_owned(),
        ))
    }
    async fn spawn_and_wait_worker(
        &self,
        bin: &Path,
        model_path: &Path,
        client: &HttpClient,
    ) -> Result<WhisperServerHandle, WorkerStartError> {
        let port = pick_ephemeral_loopback_port().map_err(WorkerStartError::Fatal)?;
        let mut cmd = no_window_command(bin);
        #[cfg(target_os = "linux")]
        {
            if let Some(ref spec) = self.runtime_spec {
                let managed_dir = runtime_dir_path(&self.data_dir, spec);
                if bin.parent() == Some(managed_dir.as_path()) {
                    let ld_path =
                        prepend_ld_library_path(&managed_dir, std::env::var_os("LD_LIBRARY_PATH"));
                    cmd.env("LD_LIBRARY_PATH", ld_path);
                }
            }
        }
        #[cfg(test)]
        if let Some(ref filter) = self.test_entry_filter {
            cmd.arg(filter)
                .arg("--exact")
                .arg("--nocapture")
                .arg("bistre-whisper-mock-server")
                .env("BISTRE_TEST_WHISPER_PORT", port.to_string())
                .env("BISTRE_TEST_WHISPER_DATA_DIR", &self.data_dir);
        } else {
            cmd.arg("--host")
                .arg("127.0.0.1")
                .arg("--port")
                .arg(port.to_string())
                .arg("--model")
                .arg(model_path);
        }
        #[cfg(not(test))]
        cmd.arg("--host")
            .arg("127.0.0.1")
            .arg("--port")
            .arg(port.to_string())
            .arg("--model")
            .arg(model_path);

        let (mut child, containment) =
            spawn_contained_with_stdio(&mut cmd, ContainedStdioConfig::NULL).map_err(|err| {
                WorkerStartError::Fatal(LocalSttError::RuntimeUnavailable(err.to_string()))
            })?;

        let base_url = format!("http://127.0.0.1:{port}");
        if let Err(err) = wait_for_worker_ready(client, &base_url, &mut child).await {
            let _killed = containment.kill_tree();
            if child.kill().await.is_err() {
                tracing::debug!("whisper-server already exited during startup cleanup");
            }
            return Err(match err {
                WorkerReadyError::Exited(status) => WorkerStartError::ExitedEarly(status),
                WorkerReadyError::Timeout => WorkerStartError::Fatal(
                    LocalSttError::RuntimeUnavailable("worker_ready_timeout".to_owned()),
                ),
            });
        }

        Ok(WhisperServerHandle {
            base_url,
            client: client.clone(),
            child: Some(child),
            containment,
        })
    }
}

enum WorkerReadyError {
    Exited(std::process::ExitStatus),
    Timeout,
}

enum WorkerStartError {
    ExitedEarly(std::process::ExitStatus),
    Fatal(LocalSttError),
}

impl SttRuntime for WhisperServerRuntime {
    fn load_model<'a>(
        &'a self,
        _model_id: &'a str,
        model_path: &'a Path,
    ) -> RuntimeFuture<'a, Result<Box<dyn LoadedWorkerHandle>, LocalSttError>> {
        Box::pin(async move {
            let bin = self.resolve_binary()?;
            let client = loopback_client(Duration::from_secs(2), WORKER_TRANSCRIBE_TIMEOUT)
                .map_err(|_| LocalSttError::RuntimeUnavailable("loopback_client".to_owned()))?;

            let mut last_exit: Option<std::process::ExitStatus> = None;
            for attempt in 0..MAX_WORKER_START_ATTEMPTS {
                match self.spawn_and_wait_worker(&bin, model_path, &client).await {
                    Ok(handle) => return Ok(Box::new(handle) as Box<dyn LoadedWorkerHandle>),
                    Err(WorkerStartError::Fatal(err)) => return Err(err),
                    Err(WorkerStartError::ExitedEarly(status)) => {
                        last_exit = Some(status);
                        if attempt + 1 < MAX_WORKER_START_ATTEMPTS {
                            tracing::debug!(
                                attempt = attempt + 1,
                                %status,
                                "whisper-server exited before ready; retrying on fresh loopback port"
                            );
                        }
                    }
                }
            }

            let detail = match last_exit {
                Some(status) => format!("worker_exited_{status}"),
                None => "worker_ready_timeout".to_owned(),
            };
            Err(LocalSttError::RuntimeUnavailable(detail))
        })
    }
}

#[derive(Debug)]
struct WhisperServerHandle {
    base_url: String,
    client: HttpClient,
    child: Option<ContainedChild>,
    containment: ChildContainment,
}

#[derive(Deserialize)]
struct WhisperInferenceResponse {
    text: Option<String>,
}

impl LoadedWorkerHandle for WhisperServerHandle {
    fn is_alive(&mut self) -> bool {
        let Some(child) = self.child.as_mut() else {
            return false;
        };
        match child.try_wait() {
            Ok(None) => true,
            Ok(Some(_)) | Err(_) => false,
        }
    }

    fn transcribe<'a>(
        &'a self,
        wav_bytes: &'a [u8],
        language: Option<&'a str>,
    ) -> RuntimeFuture<'a, Result<String, LocalSttError>> {
        Box::pin(async move {
            let boundary = format!("bistre_local_stt_{}", uuid::Uuid::now_v7().simple());
            let body = build_inference_multipart(&boundary, wav_bytes, language);
            let ct = HeaderValue::from_str(&format!("multipart/form-data; boundary={boundary}"))
                .map_err(|_| LocalSttError::TranscriptionFailed("invalid_boundary".to_owned()))?;
            let mut headers = HeaderMap::new();
            headers.insert(CONTENT_TYPE, ct);

            let url = format!("{}/inference", self.base_url);
            let resp = self
                .client
                .post(url)
                .headers(headers)
                .body(body)
                .timeout(WORKER_TRANSCRIBE_TIMEOUT)
                .send()
                .await
                .map_err(|err| LocalSttError::TranscriptionFailed(err.to_string()))?;

            if !resp.status().is_success() {
                return Err(LocalSttError::TranscriptionFailed(format!(
                    "worker_http_{}",
                    resp.status().as_u16()
                )));
            }

            let raw = read_body_capped(
                resp,
                MAX_WORKER_RESPONSE_BYTES,
                err_provider("local_stt_read"),
                err_provider("local_stt_response_too_large"),
            )
            .await
            .map_err(|_| LocalSttError::TranscriptionFailed("response_read_failed".to_owned()))?;

            let text = std::str::from_utf8(&raw).map_err(|_| {
                LocalSttError::TranscriptionFailed("response_invalid_utf8".to_owned())
            })?;
            let parsed: WhisperInferenceResponse = serde_json::from_str(text).map_err(|_| {
                LocalSttError::TranscriptionFailed("response_invalid_json".to_owned())
            })?;
            Ok(parsed.text.unwrap_or_default().trim().to_owned())
        })
    }

    fn shutdown(&mut self) -> RuntimeFuture<'_, ()> {
        Box::pin(async move {
            let _killed = self.containment.kill_tree();
            if let Some(mut child) = self.child.take()
                && child.kill().await.is_err()
            {
                tracing::debug!("whisper-server process already exited on shutdown");
            }
        })
    }
}

fn is_regular_file(path: &Path) -> bool {
    match std::fs::symlink_metadata(path) {
        Ok(meta) => meta.is_file(),
        Err(_) => false,
    }
}

/// Prepends `bin_dir` to an optional `LD_LIBRARY_PATH` value so companion `.so` files load reliably.
#[cfg(target_os = "linux")]
pub(crate) fn prepend_ld_library_path(
    bin_dir: &Path,
    existing: Option<std::ffi::OsString>,
) -> std::ffi::OsString {
    let mut combined = std::ffi::OsString::from(bin_dir.as_os_str());
    if let Some(prev) = existing
        && !prev.is_empty()
    {
        combined.push(":");
        combined.push(prev);
    }
    combined
}

fn pick_ephemeral_loopback_port() -> Result<u16, LocalSttError> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|err| LocalSttError::RuntimeUnavailable(err.to_string()))?;
    listener
        .local_addr()
        .map(|addr| addr.port())
        .map_err(|err| LocalSttError::RuntimeUnavailable(err.to_string()))
}

async fn wait_for_worker_ready(
    client: &HttpClient,
    base_url: &str,
    child: &mut ContainedChild,
) -> Result<(), WorkerReadyError> {
    let health_url = format!("{base_url}/health");
    let deadline = tokio::time::Instant::now() + WORKER_READY_TIMEOUT;
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(status)) = child.try_wait() {
            return Err(WorkerReadyError::Exited(status));
        }
        if let Ok(resp) = client
            .get(&health_url)
            .timeout(Duration::from_millis(500))
            .send()
            .await
            && resp.status().is_success()
        {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(WorkerReadyError::Timeout)
}

/// Builds a `multipart/form-data` request body for `whisper-server /inference`.
pub(crate) fn build_inference_multipart(
    boundary: &str,
    wav_bytes: &[u8],
    language: Option<&str>,
) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav_bytes.len().saturating_add(512));
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n"
        )
        .as_bytes(),
    );
    if let Some(lang) = language.map(str::trim).filter(|l| !l.is_empty()) {
        let safe_lang: String = lang
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .take(16)
            .collect();
        if !safe_lang.is_empty() {
            body.extend_from_slice(
                format!(
                    "--{boundary}\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{safe_lang}\r\n"
                )
                .as_bytes(),
            );
        }
    }
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"segment.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        )
        .as_bytes(),
    );
    body.extend_from_slice(wav_bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    body
}
