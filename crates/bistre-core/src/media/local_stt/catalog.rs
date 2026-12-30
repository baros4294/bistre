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

/// Archive format for a downloadable `whisper-server` runtime bundle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RuntimeArchiveKind {
    TarGz,
    Zip,
}

/// Static metadata for one official `ggml-org/whisper.cpp` prebuilt runtime archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LocalSttRuntimeSpec {
    pub os: &'static str,
    pub arch: &'static str,
    pub archive_kind: RuntimeArchiveKind,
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

/// Official `ggml-org/whisper.cpp` `b5907` prebuilt runtime archives for Windows and Linux desktop.
pub(crate) const CURATED_RUNTIMES: &[LocalSttRuntimeSpec] = &[
    LocalSttRuntimeSpec {
        os: "linux",
        arch: "x86_64",
        archive_kind: RuntimeArchiveKind::TarGz,
        filename: "whisper-bin-ubuntu-x64.tar.gz",
        size_bytes: 10_413_708,
        download_url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-bin-ubuntu-x64.tar.gz",
        sha256: "a6199027fe5b4239c84171d2bca4c0ff44ec86a515494d5a39b237b212d429bd",
    },
    LocalSttRuntimeSpec {
        os: "linux",
        arch: "aarch64",
        archive_kind: RuntimeArchiveKind::TarGz,
        filename: "whisper-bin-ubuntu-arm64.tar.gz",
        size_bytes: 4_623_550,
        download_url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-bin-ubuntu-arm64.tar.gz",
        sha256: "da2e86ac058e1db0281167355428665b82c0d92e4506d186a3894bec55ceefef",
    },
    LocalSttRuntimeSpec {
        os: "windows",
        arch: "x86_64",
        archive_kind: RuntimeArchiveKind::Zip,
        filename: "whisper-bin-x64.zip",
        size_bytes: 9_168_428,
        download_url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-bin-x64.zip",
        sha256: "ecca07b277d943e9b9f4712856a144b857271a6b333104e511e1988e80db582b",
    },
    LocalSttRuntimeSpec {
        os: "windows",
        arch: "aarch64",
        archive_kind: RuntimeArchiveKind::Zip,
        filename: "whisper-bin-win-cpu-arm64.zip",
        size_bytes: 4_379_517,
        download_url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-bin-win-cpu-arm64.zip",
        sha256: "4e522946827dcbc517d3cd7ee8d6cfe760e8143076924ac8513622694aa3ccfd",
    },
];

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

/// Returns all curated `whisper-server` prebuilt runtime specifications.
pub(crate) const fn catalog_runtimes() -> &'static [LocalSttRuntimeSpec] {
    CURATED_RUNTIMES
}

/// Looks up the prebuilt `whisper-server` runtime specification for `(os, arch)`.
pub(crate) fn find_runtime(os: &str, arch: &str) -> Option<&'static LocalSttRuntimeSpec> {
    CURATED_RUNTIMES
        .iter()
        .find(|spec| spec.os == os && spec.arch == arch)
}

/// Returns the prebuilt `whisper-server` runtime specification for the current desktop target.
pub(crate) fn current_runtime_spec() -> Option<&'static LocalSttRuntimeSpec> {
    find_runtime(std::env::consts::OS, std::env::consts::ARCH)
}

/// Returns the platform executable filename for `whisper-server`.
pub(crate) const fn whisper_server_bin_name() -> &'static str {
    if cfg!(windows) {
        "whisper-server.exe"
    } else {
        "whisper-server"
    }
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
