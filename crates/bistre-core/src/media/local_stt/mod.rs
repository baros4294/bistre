//! Offline desktop speech-to-text (STT) engine and on-demand model manager.
//!
//! Desktop targets (`cfg(all(not(target_os = "android"), feature = "desktop-host"))`) manage
//! on-demand GGML Whisper weights under `<data_dir>/models/stt/<model_id>/` and run inference
//! inside an isolated, contained `whisper-server` worker process that exits cleanly when idle.
//! Android builds compile a minimal unsupported stub with zero runtime dependencies.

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

pub(crate) use catalog::{LocalSttModelSpec, ModelTier};
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) use manager::LocalSttManager;
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) use worker::WhisperServerRuntime;

/// Lifecycle state for one local STT model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ModelInstallState {
    NotInstalled,
    Downloading,
    Verifying,
    Installed,
    Error,
}

/// Streaming download progress snapshot for one local STT model.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct DownloadProgress {
    pub model_id: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub percent: u8,
    pub state: ModelInstallState,
}

/// Per-model status entry returned by [`LocalSttManager::status`].
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct ModelStatusEntry {
    pub id: String,
    pub tier: ModelTier,
    pub display_label: String,
    pub size_bytes: u64,
    pub state: ModelInstallState,
    pub installed_bytes: u64,
    pub progress: Option<DownloadProgress>,
    pub last_error: Option<String>,
}

/// Aggregate local STT status across all curated models.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct LocalSttStatus {
    pub selected_model_id: String,
    pub active_loaded_model_id: Option<String>,
    pub runtime_installed: bool,
    pub total_disk_bytes: u64,
    pub models: Vec<ModelStatusEntry>,
}

/// Audio segment accepted by local STT transcription.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum AudioSegment {
    /// Raw signed 16-bit little-endian mono PCM at 16 kHz.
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
    UnknownModel(String),
    ModelNotInstalled(String),
    DownloadAlreadyInProgress(String),
    DownloadFailed(String),
    DownloadCancelled(String),
    ChecksumMismatch {
        model_id: String,
        expected: String,
        actual: String,
    },
    SizeMismatch {
        model_id: String,
        expected: u64,
        actual: u64,
    },
    RuntimeUnavailable(String),
    TranscriptionFailed(String),
    InvalidAudio(String),
    UnsupportedPlatform,
    Io(String),
}

impl LocalSttError {
    /// Maps this local STT error into a typed [`BistreError`] with a stable `detail_code`.
    pub(crate) fn into_bistre_error(self) -> BistreError {
        match self {
            Self::UnknownModel(_) => {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "local_stt_unknown_model")
            }
            Self::ModelNotInstalled(_) => BistreError::with_detail(
                DiagnosticKey::ProviderModelRequired,
                "local_stt_model_not_installed",
            ),
            Self::DownloadAlreadyInProgress(_) => BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "local_stt_download_in_progress",
            ),
            Self::DownloadFailed(_) => BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "local_stt_download_failed",
            ),
            Self::DownloadCancelled(_) => BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "local_stt_download_cancelled",
            ),
            Self::ChecksumMismatch { .. } => BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "local_stt_checksum_mismatch",
            ),
            Self::SizeMismatch { .. } => BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "local_stt_size_mismatch",
            ),
            Self::RuntimeUnavailable(_) => BistreError::with_detail(
                DiagnosticKey::InternalError,
                "local_stt_runtime_unavailable",
            ),
            Self::TranscriptionFailed(_) => BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "local_stt_transcription_failed",
            ),
            Self::InvalidAudio(_) => {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "local_stt_invalid_audio")
            }
            Self::UnsupportedPlatform => BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "local_stt_unsupported_platform",
            ),
            Self::Io(_) => {
                BistreError::with_detail(DiagnosticKey::InternalError, "local_stt_io_error")
            }
        }
    }
}

impl fmt::Display for LocalSttError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownModel(id) => write!(f, "unknown local STT model: {id}"),
            Self::ModelNotInstalled(id) => write!(f, "local STT model is not installed: {id}"),
            Self::DownloadAlreadyInProgress(id) => {
                write!(f, "local STT model download already in progress: {id}")
            }
            Self::DownloadFailed(msg) => write!(f, "local STT download failed: {msg}"),
            Self::DownloadCancelled(id) => write!(f, "local STT model download cancelled: {id}"),
            Self::ChecksumMismatch {
                model_id,
                expected,
                actual,
            } => write!(
                f,
                "local STT checksum mismatch for {model_id}: expected {expected}, got {actual}"
            ),
            Self::SizeMismatch {
                model_id,
                expected,
                actual,
            } => write!(
                f,
                "local STT size mismatch for {model_id}: expected {expected} bytes, got {actual}"
            ),
            Self::RuntimeUnavailable(msg) => write!(f, "local STT runtime unavailable: {msg}"),
            Self::TranscriptionFailed(msg) => write!(f, "local STT transcription failed: {msg}"),
            Self::InvalidAudio(msg) => write!(f, "invalid local STT audio segment: {msg}"),
            Self::UnsupportedPlatform => {
                f.write_str("local offline STT is only supported on Windows and Linux desktop")
            }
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
impl LocalSttManager {
    pub(crate) fn new(_data_dir: std::path::PathBuf) -> Self {
        Self {
            selected_model_id: catalog::default_model_id().to_owned(),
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

    pub(crate) async fn ensure_runtime_installed(
        &self,
    ) -> Result<std::path::PathBuf, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) fn select_model(&mut self, _model_id: &str) -> Result<(), LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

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

    pub(crate) async fn remove_model(&self, _model_id: &str) -> Result<bool, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) async fn transcribe(
        &self,
        _request: LocalTranscriptionRequest,
    ) -> Result<LocalTranscriptionResult, LocalSttError> {
        Err(LocalSttError::UnsupportedPlatform)
    }

    pub(crate) async fn unload(&self) {}
}
