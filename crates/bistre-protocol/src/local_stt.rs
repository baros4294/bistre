//! Shared DTOs for offline desktop local speech-to-text (STT) model status and download progress.

use serde::{Deserialize, Serialize};

/// Accuracy and resource tier for a curated local STT model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalSttModelTier {
    Fast,
    HighAccuracy,
    #[serde(other)]
    Balanced,
}

impl LocalSttModelTier {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Fast => "fast",
            Self::Balanced => "balanced",
            Self::HighAccuracy => "high_accuracy",
        }
    }
}

/// Lifecycle state for one local STT model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalSttInstallState {
    Downloading,
    Verifying,
    Installed,
    Error,
    #[serde(other)]
    NotInstalled,
}

impl LocalSttInstallState {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotInstalled => "not_installed",
            Self::Downloading => "downloading",
            Self::Verifying => "verifying",
            Self::Installed => "installed",
            Self::Error => "error",
        }
    }
}

/// Streaming download progress snapshot for one local STT model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalSttDownloadProgress {
    pub model_id: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub percent: u8,
    pub state: LocalSttInstallState,
}

/// Per-model status entry returned inside [`LocalSttStatus`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalSttModelStatus {
    pub id: String,
    pub tier: LocalSttModelTier,
    pub display_label: String,
    pub size_bytes: u64,
    pub state: LocalSttInstallState,
    pub installed_bytes: u64,
    pub progress: Option<LocalSttDownloadProgress>,
    pub last_error: Option<String>,
}

/// Aggregate local STT status across all curated desktop models.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalSttStatus {
    pub selected_model_id: String,
    pub active_loaded_model_id: Option<String>,
    pub runtime_installed: bool,
    pub total_disk_bytes: u64,
    pub models: Vec<LocalSttModelStatus>,
}
