//! Offline desktop speech-to-text (STT) engine and on-demand model manager.
//!
//! Desktop targets (`cfg(all(not(target_os = "android"), feature = "desktop-host"))`) manage
//! on-demand GGML Whisper weights under `<data_dir>/models/stt/<model_id>/` and run inference
//! inside an isolated, contained `whisper-server` worker process that exits cleanly when idle.
//! Android builds compile a minimal unsupported stub with zero runtime dependencies.

#[cfg(any(test, all(not(target_os = "android"), feature = "desktop-host")))]
pub(crate) mod catalog;
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
mod download;
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
mod manager;
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
mod runtime;
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
mod worker;

#[cfg(test)]
mod tests;

use std::fmt;

use bistre_protocol::{BistreError, DiagnosticKey};

#[cfg(test)]
pub(crate) use catalog::{LocalSttModelSpec, ModelTier};
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) use manager::LocalSttManager;
#[cfg(all(not(target_os = "android"), feature = "desktop-host", test))]
pub(crate) use worker::WhisperServerRuntime;

pub(crate) use bistre_protocol::LocalSttStatus;
#[cfg(any(test, all(not(target_os = "android"), feature = "desktop-host")))]
pub(crate) use bistre_protocol::{
    LocalSttDownloadProgress as DownloadProgress, LocalSttInstallState as ModelInstallState,
    LocalSttModelStatus as ModelStatusEntry,
};

/// Audio segment accepted by local STT transcription.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum AudioSegment {
    /// Raw signed 16-bit little-endian mono PCM at 16 kHz.
    #[cfg(test)]
    Pcm16Mono16k(Vec<u8>),
    /// Complete RIFF/WAVE container bytes (16 kHz mono PCM16).
    Wav(Vec<u8>),
}

/// Input parameters for one local STT transcription request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct LocalTranscriptionRequest {
    pub audio: AudioSegment,
    pub model_id: Option<String>,
    pub language: Option<String>,
}

/// Result returned by one local STT transcription request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct LocalTranscriptionResult {
    pub text: String,
    pub model_id: String,
}

/// Typed errors for local STT model management and offline transcription.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum LocalSttError {
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    UnknownModel(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    ModelNotInstalled(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    DownloadAlreadyInProgress(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    DownloadFailed(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    DownloadCancelled(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    ChecksumMismatch {
        model_id: String,
        expected: String,
        actual: String,
    },
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    SizeMismatch {
        model_id: String,
        expected: u64,
        actual: u64,
    },
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    RuntimeUnavailable(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    TranscriptionFailed(String),
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    InvalidAudio(String),
    UnsupportedPlatform,
    #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
    Io(String),
}

impl LocalSttError {
    /// Maps this local STT error into a typed [`BistreError`] with a stable `detail_code`.
    pub(crate) fn into_bistre_error(self) -> BistreError {
        match self {
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::UnknownModel(_) => {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "local_stt_unknown_model")
            }
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::ModelNotInstalled(_) => BistreError::with_detail(
                DiagnosticKey::ProviderModelRequired,
                "local_stt_model_not_installed",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadAlreadyInProgress(_) => BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "local_stt_download_in_progress",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadFailed(_) => BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "local_stt_download_failed",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadCancelled(_) => BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "local_stt_download_cancelled",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::ChecksumMismatch { .. } => BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "local_stt_checksum_mismatch",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::SizeMismatch { .. } => BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "local_stt_size_mismatch",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::RuntimeUnavailable(_) => BistreError::with_detail(
                DiagnosticKey::InternalError,
                "local_stt_runtime_unavailable",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::TranscriptionFailed(_) => BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "local_stt_transcription_failed",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::InvalidAudio(_) => {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "local_stt_invalid_audio")
            }
            Self::UnsupportedPlatform => BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "local_stt_unsupported_platform",
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::Io(_) => {
                BistreError::with_detail(DiagnosticKey::InternalError, "local_stt_io_error")
            }
        }
    }
}

impl fmt::Display for LocalSttError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::UnknownModel(id) => write!(f, "unknown local STT model: {id}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::ModelNotInstalled(id) => write!(f, "local STT model is not installed: {id}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadAlreadyInProgress(id) => {
                write!(f, "local STT model download already in progress: {id}")
            }
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadFailed(msg) => write!(f, "local STT download failed: {msg}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::DownloadCancelled(id) => write!(f, "local STT model download cancelled: {id}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::ChecksumMismatch {
                model_id,
                expected,
                actual,
            } => write!(
                f,
                "local STT checksum mismatch for {model_id}: expected {expected}, got {actual}"
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::SizeMismatch {
                model_id,
                expected,
                actual,
            } => write!(
                f,
                "local STT size mismatch for {model_id}: expected {expected} bytes, got {actual}"
            ),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::RuntimeUnavailable(msg) => write!(f, "local STT runtime unavailable: {msg}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::TranscriptionFailed(msg) => write!(f, "local STT transcription failed: {msg}"),
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::InvalidAudio(msg) => write!(f, "invalid local STT audio segment: {msg}"),
            Self::UnsupportedPlatform => {
                f.write_str("local offline STT is only supported on Windows and Linux desktop")
            }
            #[cfg(all(feature = "desktop-host", not(target_os = "android")))]
            Self::Io(msg) => write!(f, "local STT storage error: {msg}"),
        }
    }
}

impl std::error::Error for LocalSttError {}

/// Computes an integer download percentage clamped to `0..=100`.
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) fn compute_percent(downloaded: u64, total: u64) -> u8 {
    if total == 0 {
        return 0;
    }
    let scaled = u128::from(downloaded)
        .saturating_mul(100)
        .checked_div(u128::from(total))
        .unwrap_or(0)
        .min(100);
    u8::try_from(scaled).unwrap_or(100)
}

/// Minimal unsupported stub on Android and non-desktop builds.
#[cfg(any(target_os = "android", not(feature = "desktop-host")))]
#[derive(Debug, Default)]
pub(crate) struct LocalSttManager {
    selected_model_id: String,
}

#[cfg(any(target_os = "android", not(feature = "desktop-host")))]
#[expect(
    clippy::unused_self,
    reason = "minimal Android stub mirrors desktop LocalSttManager method signatures"
)]
impl LocalSttManager {
    pub(crate) fn new(_data_dir: std::path::PathBuf) -> Self {
        Self {
            selected_model_id: "whisper-base".to_owned(),
        }
    }

    pub(crate) fn status(&self) -> LocalSttStatus {
        LocalSttStatus {
            selected_model_id: self.selected_model_id.clone(),
            active_loaded_model_id: None,
            runtime_installed: false,
            total_disk_bytes: 0,
            models: Vec::new(),
        }
    }

    #[cfg(test)]
    pub(crate) async fn ensure_runtime_installed(
        &self,
    ) -> Result<std::path::PathBuf, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) fn select_model(&self, _model_id: &str) -> Result<(), LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) fn installed_selected_or_any_model_id(&self) -> Option<String> {
        None
    }

    pub(crate) fn spawn_download_model(
        self: &std::sync::Arc<Self>,
        _model_id: &str,
    ) -> Result<LocalSttStatus, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    #[cfg(test)]
    pub(crate) async fn download_model(
        &self,
        _model_id: &str,
        _on_progress: impl FnMut(DownloadProgress),
    ) -> Result<std::path::PathBuf, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) fn cancel_download(&self, _model_id: &str) -> bool {
        false
    }

    pub(crate) fn remove_model(
        &self,
        _model_id: &str,
    ) -> std::future::Ready<Result<bool, LocalSttError>> {
        std::future::ready(Err(LocalSttError::UnsupportedPlatform))
    }

    pub(crate) fn transcribe(
        &self,
        _request: LocalTranscriptionRequest,
    ) -> std::future::Ready<Result<LocalTranscriptionResult, LocalSttError>> {
        std::future::ready(Err(LocalSttError::UnsupportedPlatform))
    }

    pub(crate) fn unload(&self) -> std::future::Ready<()> {
        std::future::ready(())
    }
}
