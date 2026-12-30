//! Curated catalog of offline GGML Whisper models for desktop local STT.

use std::path::{Path, PathBuf};

/// Accuracy and resource tier for a curated local STT model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ModelTier {
    Fast,
    Balanced,
    HighAccuracy,
}

/// Static metadata for one downloadable GGML speech-to-text model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LocalSttModelSpec {
    pub id: &'static str,
    pub tier: ModelTier,
    pub display_label: &'static str,
    pub filename: &'static str,
    pub size_bytes: u64,
    pub download_url: &'static str,
    pub sha256: &'static str,
}

/// Relative storage root under Bistre's app data directory for local STT models.
pub(crate) const MODELS_STT_REL_ROOT: &str = "models/stt";

/// Relative storage directory under Bistre's app data directory for optional local STT binaries.
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) const MODELS_STT_BIN_REL_DIR: &str = "models/stt/bin";

/// Curated offline GGML Whisper models hosted on the official `ggerganov/whisper.cpp` repository.
/// Byte sizes and SHA-256 checksums match the official Git LFS pointers.
pub(crate) const CURATED_MODELS: &[LocalSttModelSpec] = &[
    LocalSttModelSpec {
        id: "whisper-base",
        tier: ModelTier::Fast,
        display_label: "Whisper Base",
        filename: "ggml-base.bin",
        size_bytes: 147_951_465,
        download_url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin",
        sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
    },
    LocalSttModelSpec {
        id: "whisper-small-q5",
        tier: ModelTier::Balanced,
        display_label: "Whisper Small Q5",
        filename: "ggml-small-q5_1.bin",
        size_bytes: 190_085_487,
        download_url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin",
        sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
    },
    LocalSttModelSpec {
        id: "whisper-large-v3-turbo-q5",
        tier: ModelTier::HighAccuracy,
        display_label: "Whisper Large v3 Turbo Q5",
        filename: "ggml-large-v3-turbo-q5_0.bin",
        size_bytes: 574_041_195,
        download_url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin",
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
    },
];

/// Returns all curated local STT model specifications.
pub(crate) const fn catalog_models() -> &'static [LocalSttModelSpec] {
    CURATED_MODELS
}

/// Returns the default curated model ID (`whisper-base`).
pub(crate) const fn default_model_id() -> &'static str {
    "whisper-base"
}

/// Looks up a curated model specification by ID.
pub(crate) fn find_model(model_id: &str) -> Option<&'static LocalSttModelSpec> {
    CURATED_MODELS.iter().find(|spec| spec.id == model_id)
}

/// Validates that `model_id` is a safe single path component (`[a-z0-9_-]`, 1..=64 bytes).
pub(crate) fn is_valid_model_id(model_id: &str) -> bool {
    !model_id.is_empty()
        && model_id.len() <= 64
        && model_id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'_'))
}

/// Returns the relative directory path `<MODELS_STT_REL_ROOT>/<model_id>` under `data_dir`.
pub(crate) fn model_rel_dir(model_id: &str) -> PathBuf {
    Path::new(MODELS_STT_REL_ROOT).join(model_id)
}

/// Returns the relative file path `<MODELS_STT_REL_ROOT>/<model_id>/<filename>` under `data_dir`.
pub(crate) fn model_rel_file(spec: &LocalSttModelSpec) -> PathBuf {
    model_rel_dir(spec.id).join(spec.filename)
}

/// Returns the relative partial download file path `<filename>.part` under `data_dir`.
#[cfg(all(not(target_os = "android"), feature = "desktop-host"))]
pub(crate) fn model_rel_part_file(spec: &LocalSttModelSpec) -> PathBuf {
    model_rel_dir(spec.id).join(format!("{}.part", spec.filename))
}
