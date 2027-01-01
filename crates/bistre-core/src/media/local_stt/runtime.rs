//! On-demand SHA-256-verified `whisper-server` runtime provisioning and safe archive extraction.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs::{File, OpenOptions};
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use bistre_crypto::Sha256Stream;
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::tools::secret_paths::is_windows_reserved_device_name;
use bistre_platform::http_clients::{HttpClient, HttpResponse};
use bistre_platform::mini_zip::MiniZipArchive;

use super::LocalSttError;
use super::catalog::{
    LocalSttRuntimeSpec, MODELS_STT_REL_ROOT, MODELS_STT_RUNTIMES_REL_DIR, RuntimeArchiveKind,
    whisper_server_bin_name,
};
use super::download::{next_chunk_cancellable, validate_model_url};

/// Hard ceiling on a single downloaded runtime archive (128 MiB).
const MAX_RUNTIME_ARCHIVE_BYTES: u64 = 128 * 1024 * 1024;
/// Hard ceiling on any single extracted runtime binary or shared library (128 MiB).
const MAX_EXTRACTED_FILE_BYTES: usize = 128 * 1024 * 1024;
/// Hard ceiling on cumulative bytes extracted from one runtime archive (256 MiB).
const MAX_EXTRACTED_TOTAL_BYTES: u64 = 256 * 1024 * 1024;
/// Hard ceiling on entries inspected in one runtime archive.
const MAX_ARCHIVE_ENTRIES: usize = 1024;
/// Maximum byte size for GNU longname or PAX extended header payloads (64 KiB).
const MAX_TAR_META_BYTES: u64 = 64 * 1024;
/// Logical identifier used in cancellation and integrity errors for runtime downloads.
const RUNTIME_ARTIFACT_ID: &str = "whisper-server-runtime";
/// Filename of the completion manifest written inside each immutable runtime directory.
pub(super) const RUNTIME_MANIFEST_FILENAME: &str = "runtime-manifest.json";
/// Prefix for isolated archive extraction staging directories under `models/stt/runtimes/`.
const RUNTIME_STAGING_PREFIX: &str = ".staging-";
/// Hex prefix length used for content-addressed runtime directory names.
const RUNTIME_DIGEST_PREFIX_LEN: usize = 16;
/// Maximum size for a runtime completion manifest file (64 KiB).
const MAX_MANIFEST_BYTES: usize = 64 * 1024;

/// Completion manifest written inside an immutable content-addressed runtime directory.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct RuntimeManifest {
    pub(super) sha256: String,
    pub(super) files: Vec<String>,
}

/// Returns the content-addressed directory name `<sha256_prefix>` for `spec`.
pub(super) fn runtime_dir_name(spec: &LocalSttRuntimeSpec) -> &str {
    spec.sha256
        .get(..RUNTIME_DIGEST_PREFIX_LEN)
        .unwrap_or(spec.sha256)
}

/// Returns the immutable runtime directory path `<data_dir>/models/stt/runtimes/<sha256_prefix>`.
pub(super) fn runtime_dir_path(data_dir: &Path, spec: &LocalSttRuntimeSpec) -> PathBuf {
    data_dir
        .join(MODELS_STT_RUNTIMES_REL_DIR)
        .join(runtime_dir_name(spec))
}

/// Returns the managed `whisper-server` binary path inside the immutable digest directory.
#[cfg(test)]
pub(super) fn runtime_binary_path(data_dir: &Path, spec: &LocalSttRuntimeSpec) -> PathBuf {
    runtime_dir_path(data_dir, spec).join(whisper_server_bin_name())
}

/// Verifies the completion manifest and every listed regular payload file inside the active
/// `spec` digest directory, returning the resolved `whisper-server[.exe]` path if valid.
pub(super) fn verified_runtime_binary_path(
    data_dir: &Path,
    spec: &LocalSttRuntimeSpec,
) -> Option<PathBuf> {
    let dir = runtime_dir_path(data_dir, spec);
    if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&dir).unwrap_or(true) {
        return None;
    }
    let Ok(dir_meta) = std::fs::symlink_metadata(&dir) else {
        return None;
    };
    if !dir_meta.is_dir() {
        return None;
    }
    let manifest_path = dir.join(RUNTIME_MANIFEST_FILENAME);
    if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&manifest_path).unwrap_or(true) {
        return None;
    }
    let Ok(raw) = bistre_protocol::read_bounded_bytes(&manifest_path, MAX_MANIFEST_BYTES) else {
        return None;
    };
    let Ok(text) = std::str::from_utf8(&raw) else {
        return None;
    };
    let Ok(manifest) = serde_json::from_str::<RuntimeManifest>(text) else {
        return None;
    };
    if manifest.sha256 != spec.sha256 || manifest.files.is_empty() {
        return None;
    }
    let expected_bin = whisper_server_bin_name();
    let mut saw_bin = false;
    for file_name in &manifest.files {
        if !is_safe_manifest_filename(file_name) {
            return None;
        }
        let path = dir.join(file_name);
        if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&path).unwrap_or(true) {
            return None;
        }
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            return None;
        };
        if !meta.is_file() || meta.len() == 0 {
            return None;
        }
        if file_name == expected_bin {
            saw_bin = true;
        }
    }
    if !saw_bin {
        return None;
    }
    Some(dir.join(expected_bin))
}

/// Returns `true` when the active `spec` immutable runtime directory passes manifest and file verification.
pub(super) fn is_managed_runtime_installed(data_dir: &Path, spec: &LocalSttRuntimeSpec) -> bool {
    verified_runtime_binary_path(data_dir, spec).is_some()
}

/// Removes stale `.staging-*` directories, obsolete runtime digest directories, and any
/// unverified directory under `<data_dir>/models/stt/runtimes/`. Call only when no worker is active.
pub(super) fn cleanup_stale_runtime_dirs(
    data_dir: &Path,
    active_spec: Option<&LocalSttRuntimeSpec>,
) {
    let runtimes_root = data_dir.join(MODELS_STT_RUNTIMES_REL_DIR);
    let entries = match std::fs::read_dir(&runtimes_root) {
        Ok(entries) => entries,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return,
        Err(err) => {
            tracing::debug!(error = %err, "failed to scan local STT runtimes directory");
            return;
        }
    };
    let keep_name = active_spec
        .filter(|spec| is_managed_runtime_installed(data_dir, spec))
        .map(runtime_dir_name);
    for entry in entries {
        let Ok(entry) = entry else {
            continue;
        };
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        let is_staging = name_str.starts_with(RUNTIME_STAGING_PREFIX);
        let is_active = keep_name.is_some_and(|keep| name_str == keep);
        if is_staging || !is_active {
            remove_entry_unconfined_quiet(&entry.path());
        }
    }
}

/// Downloads, SHA-256-verifies, and atomically installs `spec` into `<data_dir>/models/stt/runtimes/<sha256_prefix>/`.
pub(super) async fn download_and_install_runtime(
    data_dir: &Path,
    http: &HttpClient,
    spec: &LocalSttRuntimeSpec,
    cancel_rx: &mut watch::Receiver<bool>,
) -> Result<PathBuf, LocalSttError> {
    if let Some(bin) = verified_runtime_binary_path(data_dir, spec) {
        return Ok(bin);
    }
    validate_model_url(spec.download_url)?;
    if *cancel_rx.borrow() {
        return Err(LocalSttError::DownloadCancelled(
            RUNTIME_ARTIFACT_ID.to_owned(),
        ));
    }

    let stt_root = data_dir.join(MODELS_STT_REL_ROOT);
    let runtimes_root = data_dir.join(MODELS_STT_RUNTIMES_REL_DIR);
    let staging_dir = runtimes_root.join(format!(
        "{RUNTIME_STAGING_PREFIX}{}",
        uuid::Uuid::now_v7().simple()
    ));
    let part_path = staging_dir.join(format!("{}.part", spec.filename));

    let prep_stt_root = stt_root.clone();
    let prep_runtimes_root = runtimes_root.clone();
    let prep_staging = staging_dir.clone();
    let prep_part = part_path.clone();
    let file = crate::task_spawn::spawn_blocking_erased(move || {
        prepare_runtime_part_file(
            &prep_stt_root,
            &prep_runtimes_root,
            &prep_staging,
            &prep_part,
        )
    })
    .await
    .map_err(|_| LocalSttError::Io("runtime_prepare_aborted".to_owned()))??;

    let mut resp = match http.get(spec.download_url).send().await {
        Ok(resp) => resp,
        Err(err) => {
            cleanup_dir_quiet(&staging_dir).await;
            return Err(LocalSttError::DownloadFailed(err.to_string()));
        }
    };
    if !resp.status().is_success() {
        cleanup_dir_quiet(&staging_dir).await;
        return Err(LocalSttError::DownloadFailed(format!(
            "http_{}",
            resp.status().as_u16()
        )));
    }

    if let Err(err) = stream_and_verify_runtime(&mut resp, file, spec, cancel_rx).await {
        cleanup_dir_quiet(&staging_dir).await;
        return Err(err);
    }

    let data_dir_owned = data_dir.to_path_buf();
    let staging_owned = staging_dir.clone();
    let part_owned = part_path.clone();
    let spec_copy = *spec;
    let commit_res = crate::task_spawn::spawn_blocking_erased(move || {
        extract_and_commit_runtime(&data_dir_owned, &staging_owned, &part_owned, &spec_copy)
    })
    .await
    .map_err(|_| LocalSttError::Io("runtime_extract_aborted".to_owned()))?;

    match commit_res {
        Ok(bin_path) => Ok(bin_path),
        Err(err) => {
            cleanup_dir_quiet(&staging_dir).await;
            Err(err)
        }
    }
}

fn extract_and_commit_runtime(
    data_dir: &Path,
    staging_dir: &Path,
    part_path: &Path,
    spec: &LocalSttRuntimeSpec,
) -> Result<PathBuf, LocalSttError> {
    let extracted = extract_runtime_archive(part_path, spec.archive_kind, staging_dir)?;
    if let Err(err) = std::fs::remove_file(part_path)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::debug!(error = %err, "failed to remove runtime archive part file in staging");
    }

    let unique_files: Vec<String> = extracted
        .into_iter()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    let expected_bin = whisper_server_bin_name();
    if !unique_files.iter().any(|name| name == expected_bin) {
        return Err(LocalSttError::RuntimeUnavailable(
            "runtime_binary_missing_in_archive".to_owned(),
        ));
    }

    let manifest = RuntimeManifest {
        sha256: spec.sha256.to_owned(),
        files: unique_files,
    };
    let manifest_bytes =
        serde_json::to_vec(&manifest).map_err(|err| LocalSttError::Io(err.to_string()))?;
    bistre_protocol::atomic_write_bytes_private(
        &staging_dir.join(RUNTIME_MANIFEST_FILENAME),
        &manifest_bytes,
    )
    .map_err(|err| LocalSttError::Io(err.to_string()))?;

    if let Some(existing) = verified_runtime_binary_path(data_dir, spec) {
        remove_entry_unconfined_quiet(staging_dir);
        return Ok(existing);
    }

    let target_dir = runtime_dir_path(data_dir, spec);
    if std::fs::symlink_metadata(&target_dir).is_ok() {
        remove_entry_unconfined_quiet(&target_dir);
    }
    std::fs::rename(staging_dir, &target_dir).map_err(|err| LocalSttError::Io(err.to_string()))?;

    verified_runtime_binary_path(data_dir, spec).ok_or_else(|| {
        LocalSttError::RuntimeUnavailable("runtime_verification_failed_after_commit".to_owned())
    })
}

async fn cleanup_dir_quiet(path: &Path) {
    let owned = path.to_path_buf();
    if let Err(err) = crate::task_spawn::spawn_blocking_erased(move || {
        remove_entry_unconfined_quiet(&owned);
    })
    .await
    {
        tracing::debug!(error = %err, "failed to join runtime staging cleanup task");
    }
}

fn remove_entry_unconfined_quiet(path: &Path) {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return;
    };
    let res = if meta.file_type().is_symlink() || !meta.is_dir() {
        std::fs::remove_file(path)
    } else {
        std::fs::remove_dir_all(path)
    };
    if let Err(err) = res
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::debug!(error = %err, path = %path.display(), "failed to clean up runtime directory entry");
    }
}

fn is_safe_manifest_filename(name: &str) -> bool {
    !name.is_empty()
        && name != "."
        && name != ".."
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains(':')
        && !name.bytes().any(|b| b < 0x20 || b == 0x7f)
}

fn prepare_runtime_part_file(
    stt_root: &Path,
    runtimes_root: &Path,
    staging_dir: &Path,
    part_path: &Path,
) -> Result<File, LocalSttError> {
    bistre_protocol::ensure_private_dir(stt_root)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    bistre_protocol::ensure_private_dir(runtimes_root)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    if matches!(
        bistre_crypto::fs_confinement::is_path_reparse_or_symlink(runtimes_root),
        Ok(true)
    ) {
        return Err(LocalSttError::Io("runtime_root_dir_symlink".to_owned()));
    }
    bistre_protocol::ensure_private_dir(staging_dir)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    let mut opts = OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    opts.open(part_path)
        .map_err(|err| LocalSttError::Io(err.to_string()))
}

async fn stream_and_verify_runtime(
    resp: &mut HttpResponse,
    mut file: File,
    spec: &LocalSttRuntimeSpec,
    cancel_rx: &mut watch::Receiver<bool>,
) -> Result<(), LocalSttError> {
    let mut hasher = Sha256Stream::new();
    let mut written = 0_u64;
    while let Some(chunk) = next_chunk_cancellable(resp, cancel_rx, RUNTIME_ARTIFACT_ID).await? {
        written = written.saturating_add(u64::try_from(chunk.len()).unwrap_or(u64::MAX));
        if written > MAX_RUNTIME_ARCHIVE_BYTES || (spec.size_bytes > 0 && written > spec.size_bytes)
        {
            return Err(LocalSttError::SizeMismatch {
                model_id: RUNTIME_ARTIFACT_ID.to_owned(),
                expected: spec.size_bytes,
                actual: written,
            });
        }
        hasher.update(&chunk);
        file = crate::task_spawn::spawn_blocking_erased(move || {
            file.write_all(&chunk)
                .map_err(|err| LocalSttError::Io(err.to_string()))?;
            Ok::<File, LocalSttError>(file)
        })
        .await
        .map_err(|_| LocalSttError::Io("runtime_write_aborted".to_owned()))??;
    }

    if *cancel_rx.borrow() {
        return Err(LocalSttError::DownloadCancelled(
            RUNTIME_ARTIFACT_ID.to_owned(),
        ));
    }
    crate::task_spawn::spawn_blocking_erased(move || {
        file.sync_all()
            .map_err(|err| LocalSttError::Io(err.to_string()))
    })
    .await
    .map_err(|_| LocalSttError::Io("runtime_sync_aborted".to_owned()))??;

    if written == 0 || (spec.size_bytes > 0 && written != spec.size_bytes) {
        return Err(LocalSttError::SizeMismatch {
            model_id: RUNTIME_ARTIFACT_ID.to_owned(),
            expected: spec.size_bytes,
            actual: written,
        });
    }
    let actual_sha = hasher.finalize_hex();
    if actual_sha != spec.sha256 {
        return Err(LocalSttError::ChecksumMismatch {
            model_id: RUNTIME_ARTIFACT_ID.to_owned(),
            expected: spec.sha256.to_owned(),
            actual: actual_sha,
        });
    }
    Ok(())
}

/// Safely extracts `whisper-server[.exe]` and companion shared libraries (`.so*`, `.dll`) from
/// `archive_path` into `bin_dir`, rejecting path traversal and flattening nested prefixes.
pub(crate) fn extract_runtime_archive(
    archive_path: &Path,
    kind: RuntimeArchiveKind,
    bin_dir: &Path,
) -> Result<Vec<String>, LocalSttError> {
    bistre_protocol::ensure_private_dir(bin_dir)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    if matches!(
        bistre_crypto::fs_confinement::is_path_reparse_or_symlink(bin_dir),
        Ok(true)
    ) {
        return Err(LocalSttError::Io("runtime_bin_dir_symlink".to_owned()));
    }
    match kind {
        RuntimeArchiveKind::TarGz => extract_tar_gz_archive(archive_path, bin_dir),
        RuntimeArchiveKind::Zip => extract_zip_archive(archive_path, bin_dir),
    }
}

fn extract_zip_archive(archive_path: &Path, bin_dir: &Path) -> Result<Vec<String>, LocalSttError> {
    let file = File::open(archive_path).map_err(|err| LocalSttError::Io(err.to_string()))?;
    let mut zip = MiniZipArchive::new(file)
        .map_err(|err| LocalSttError::RuntimeUnavailable(format!("zip_invalid:{err}")))?;
    if zip.len() > MAX_ARCHIVE_ENTRIES {
        return Err(LocalSttError::RuntimeUnavailable(
            "archive_too_many_entries".to_owned(),
        ));
    }

    let mut total_bytes = 0_u64;
    let mut extracted = Vec::new();
    for i in 0..zip.len() {
        let meta = zip
            .entry_meta(i)
            .ok_or_else(|| LocalSttError::RuntimeUnavailable("zip_entry_missing".to_owned()))?;
        if meta.is_symlink() {
            return Err(LocalSttError::RuntimeUnavailable(
                "archive_symlink_rejected".to_owned(),
            ));
        }
        let Some(file_name) = validate_and_flatten_archive_entry(&meta.name)? else {
            continue;
        };
        if !is_runtime_payload_file(&file_name) {
            continue;
        }
        let data = zip
            .read_entry_bounded(i, MAX_EXTRACTED_FILE_BYTES)
            .map_err(|err| LocalSttError::RuntimeUnavailable(format!("zip_read:{err}")))?;
        total_bytes = total_bytes.saturating_add(u64::try_from(data.len()).unwrap_or(u64::MAX));
        if total_bytes > MAX_EXTRACTED_TOTAL_BYTES {
            return Err(LocalSttError::RuntimeUnavailable(
                "archive_extracted_too_large".to_owned(),
            ));
        }
        write_runtime_file_atomic(bin_dir, &file_name, &data)?;
        extracted.push(file_name);
    }
    Ok(extracted)
}

fn extract_tar_gz_archive(
    archive_path: &Path,
    bin_dir: &Path,
) -> Result<Vec<String>, LocalSttError> {
    let file = File::open(archive_path).map_err(|err| LocalSttError::Io(err.to_string()))?;
    let mut gz = GzDecoder::new(file);
    let mut entries_seen = 0_usize;
    let mut total_bytes = 0_u64;
    let mut next_path_override: Option<String> = None;
    let mut next_link_override: Option<String> = None;
    let mut extracted = Vec::new();
    let mut regular_files: HashMap<String, PathBuf> = HashMap::new();
    let mut deferred_links: Vec<(String, String)> = Vec::new();

    while let Some(header) = read_tar_block(&mut gz)? {
        entries_seen = entries_seen.saturating_add(1);
        if entries_seen > MAX_ARCHIVE_ENTRIES {
            return Err(LocalSttError::RuntimeUnavailable(
                "archive_too_many_entries".to_owned(),
            ));
        }
        verify_tar_checksum(&header)?;
        let size = parse_tar_size(&header)?;
        let typeflag = header[156];
        let pad = (512 - (size % 512)) % 512;

        if matches!(typeflag, b'L' | b'K' | b'x' | b'g') {
            handle_tar_meta_entry(
                &mut gz,
                typeflag,
                size,
                pad,
                &mut next_path_override,
                &mut next_link_override,
            )?;
            continue;
        }

        let raw_name = next_path_override
            .take()
            .unwrap_or_else(|| parse_tar_path(&header));
        let raw_link = next_link_override
            .take()
            .unwrap_or_else(|| parse_tar_cstr(&header[157..257]));
        let flattened = validate_and_flatten_archive_entry(&raw_name)?;

        match typeflag {
            0 | b'0' => {
                if let Some(file_name) = flattened.filter(|f| is_runtime_payload_file(f)) {
                    let data = read_tar_payload(&mut gz, size, pad, &mut total_bytes)?;
                    let dest = write_runtime_file_atomic(bin_dir, &file_name, &data)?;
                    regular_files.insert(file_name.clone(), dest);
                    extracted.push(file_name);
                } else {
                    skip_tar_bytes(&mut gz, size.saturating_add(pad))?;
                }
            }
            b'1' | b'2' => {
                skip_tar_bytes(&mut gz, size.saturating_add(pad))?;
                if let Some(link_file) = flattened.filter(|f| is_runtime_payload_file(f)) {
                    let target_file = validate_and_flatten_archive_entry(&raw_link)?
                        .filter(|f| is_runtime_payload_file(f))
                        .ok_or_else(|| {
                            LocalSttError::RuntimeUnavailable("archive_symlink_rejected".to_owned())
                        })?;
                    if link_file != target_file {
                        deferred_links.push((link_file, target_file));
                    }
                }
            }
            _ => {
                skip_tar_bytes(&mut gz, size.saturating_add(pad))?;
            }
        }
    }

    materialize_deferred_links(bin_dir, &regular_files, &deferred_links, &mut extracted)?;
    Ok(extracted)
}

fn handle_tar_meta_entry(
    reader: &mut impl std::io::Read,
    typeflag: u8,
    size: u64,
    pad: u64,
    next_path: &mut Option<String>,
    next_link: &mut Option<String>,
) -> Result<(), LocalSttError> {
    if size > MAX_TAR_META_BYTES {
        return Err(LocalSttError::RuntimeUnavailable(
            "tar_meta_too_large".to_owned(),
        ));
    }
    let len = usize::try_from(size)
        .map_err(|_| LocalSttError::RuntimeUnavailable("tar_meta_too_large".to_owned()))?;
    let mut buf = vec![0_u8; len];
    reader
        .read_exact(&mut buf)
        .map_err(|err| LocalSttError::RuntimeUnavailable(format!("tar_meta_read:{err}")))?;
    skip_tar_bytes(reader, pad)?;
    let text = String::from_utf8_lossy(&buf);
    match typeflag {
        b'L' => *next_path = Some(text.trim_end_matches('\0').to_owned()),
        b'K' => *next_link = Some(text.trim_end_matches('\0').to_owned()),
        b'x' => parse_pax_records(&text, next_path, next_link),
        _ => {}
    }
    Ok(())
}

fn parse_pax_records(text: &str, next_path: &mut Option<String>, next_link: &mut Option<String>) {
    let mut rest = text;
    while !rest.is_empty() {
        let Some((len_str, after_space)) = rest.split_once(' ') else {
            break;
        };
        let Ok(rec_len) = len_str.parse::<usize>() else {
            break;
        };
        if rec_len == 0 || rec_len > rest.len() {
            break;
        }
        let header_prefix = len_str.len().saturating_add(1);
        let payload_len = rec_len.saturating_sub(header_prefix);
        if let Some(rec) = after_space.get(..payload_len) {
            let trimmed = rec.trim_end_matches('\n');
            if let Some(val) = trimmed.strip_prefix("path=") {
                *next_path = Some(val.to_owned());
            } else if let Some(val) = trimmed.strip_prefix("linkpath=") {
                *next_link = Some(val.to_owned());
            }
        }
        rest = rest.get(rec_len..).unwrap_or("");
    }
}

fn read_tar_block(reader: &mut impl std::io::Read) -> Result<Option<[u8; 512]>, LocalSttError> {
    let mut buf = [0_u8; 512];
    let mut filled = 0_usize;
    while filled < 512 {
        let Some(slice) = buf.get_mut(filled..) else {
            break;
        };
        let n = reader
            .read(slice)
            .map_err(|err| LocalSttError::RuntimeUnavailable(format!("tar_read:{err}")))?;
        if n == 0 {
            if filled == 0 {
                return Ok(None);
            }
            return Err(LocalSttError::RuntimeUnavailable(
                "tar_truncated_header".to_owned(),
            ));
        }
        filled = filled.saturating_add(n);
    }
    if buf.iter().all(|&b| b == 0) {
        return Ok(None);
    }
    Ok(Some(buf))
}

fn verify_tar_checksum(header: &[u8; 512]) -> Result<(), LocalSttError> {
    let expected = parse_tar_octal(&header[148..156])?;
    let mut unsigned_sum = 0_u64;
    let mut signed_sum = 0_i64;
    for (idx, &byte) in header.iter().enumerate() {
        let val = if (148..156).contains(&idx) {
            b' '
        } else {
            byte
        };
        unsigned_sum = unsigned_sum.saturating_add(u64::from(val));
        signed_sum = signed_sum.saturating_add(i64::from(val.cast_signed()));
    }
    if unsigned_sum == expected || u64::try_from(signed_sum).is_ok_and(|s| s == expected) {
        return Ok(());
    }
    Err(LocalSttError::RuntimeUnavailable(
        "tar_bad_checksum".to_owned(),
    ))
}

fn parse_tar_size(header: &[u8; 512]) -> Result<u64, LocalSttError> {
    let field = &header[124..136];
    if let Some((&first, rest)) = field.split_first()
        && first & 0x80 != 0
    {
        let mut val = u64::from(first & 0x7f);
        for &b in rest {
            val = val
                .checked_shl(8)
                .ok_or_else(|| LocalSttError::RuntimeUnavailable("tar_size_overflow".to_owned()))?
                | u64::from(b);
        }
        return Ok(val);
    }
    parse_tar_octal(field)
}

fn parse_tar_octal(field: &[u8]) -> Result<u64, LocalSttError> {
    let trimmed = std::str::from_utf8(field)
        .map_err(|_| LocalSttError::RuntimeUnavailable("tar_octal_utf8".to_owned()))?
        .trim_matches(|c| c == '\0' || c == ' ');
    if trimmed.is_empty() {
        return Ok(0);
    }
    u64::from_str_radix(trimmed, 8)
        .map_err(|_| LocalSttError::RuntimeUnavailable("tar_octal_parse".to_owned()))
}

fn parse_tar_path(header: &[u8; 512]) -> String {
    let name = parse_tar_cstr(&header[0..100]);
    let prefix = parse_tar_cstr(&header[345..500]);
    if prefix.is_empty() {
        name
    } else {
        format!("{prefix}/{name}")
    }
}

fn parse_tar_cstr(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(bytes.get(..end).unwrap_or(bytes)).into_owned()
}

fn read_tar_payload(
    reader: &mut impl std::io::Read,
    size: u64,
    pad: u64,
    total_bytes: &mut u64,
) -> Result<Vec<u8>, LocalSttError> {
    let len = usize::try_from(size)
        .map_err(|_| LocalSttError::RuntimeUnavailable("tar_entry_too_large".to_owned()))?;
    if len > MAX_EXTRACTED_FILE_BYTES {
        return Err(LocalSttError::RuntimeUnavailable(
            "tar_entry_too_large".to_owned(),
        ));
    }
    *total_bytes = total_bytes.saturating_add(size);
    if *total_bytes > MAX_EXTRACTED_TOTAL_BYTES {
        return Err(LocalSttError::RuntimeUnavailable(
            "archive_extracted_too_large".to_owned(),
        ));
    }
    let mut data = vec![0_u8; len];
    reader
        .read_exact(&mut data)
        .map_err(|err| LocalSttError::RuntimeUnavailable(format!("tar_payload_read:{err}")))?;
    skip_tar_bytes(reader, pad)?;
    Ok(data)
}

fn skip_tar_bytes(reader: &mut impl std::io::Read, count: u64) -> Result<(), LocalSttError> {
    if count == 0 {
        return Ok(());
    }
    let skipped = std::io::copy(&mut reader.take(count), &mut std::io::sink())
        .map_err(|err| LocalSttError::RuntimeUnavailable(format!("tar_skip:{err}")))?;
    if skipped != count {
        return Err(LocalSttError::RuntimeUnavailable(
            "tar_truncated_payload".to_owned(),
        ));
    }
    Ok(())
}

fn materialize_deferred_links(
    bin_dir: &Path,
    regular_files: &HashMap<String, PathBuf>,
    deferred_links: &[(String, String)],
    extracted: &mut Vec<String>,
) -> Result<(), LocalSttError> {
    let link_map: HashMap<&str, &str> = deferred_links
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    for (link_name, initial_target) in deferred_links {
        if regular_files.contains_key(link_name) {
            continue;
        }
        let mut cursor = initial_target.as_str();
        let mut visited = HashSet::new();
        while !regular_files.contains_key(cursor) {
            if !visited.insert(cursor) {
                return Err(LocalSttError::RuntimeUnavailable(
                    "archive_symlink_cycle".to_owned(),
                ));
            }
            let Some(&next) = link_map.get(cursor) else {
                break;
            };
            cursor = next;
        }
        if let Some(target_path) = regular_files.get(cursor) {
            let bytes = bistre_protocol::read_bounded_bytes(target_path, 64 * 1024 * 1024)
                .map_err(|err| LocalSttError::Io(err.to_string()))?;
            write_runtime_file_atomic(bin_dir, link_name, &bytes)?;
            extracted.push(link_name.clone());
        }
    }
    Ok(())
}

/// Validates an archive entry path against traversal, absolute paths, and reserved names,
/// flattening any nested directory prefix (e.g. `Release/`, `bin/`, `lib/`) to its leaf filename.
pub(crate) fn validate_and_flatten_archive_entry(
    raw_name: &str,
) -> Result<Option<String>, LocalSttError> {
    if raw_name.is_empty() || raw_name.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(LocalSttError::RuntimeUnavailable(
            "archive_invalid_entry_name".to_owned(),
        ));
    }
    let normalized = raw_name.replace('\\', "/");
    if normalized.starts_with('/') {
        return Err(LocalSttError::RuntimeUnavailable(
            "archive_path_traversal".to_owned(),
        ));
    }
    let is_dir = normalized.ends_with('/');
    let mut last_segment: Option<&str> = None;
    for seg in normalized.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains(':') {
            return Err(LocalSttError::RuntimeUnavailable(
                "archive_path_traversal".to_owned(),
            ));
        }
        last_segment = Some(seg);
    }
    if is_dir {
        return Ok(None);
    }
    let Some(file_name) = last_segment else {
        return Ok(None);
    };
    if is_windows_reserved_device_name(file_name) {
        return Err(LocalSttError::RuntimeUnavailable(
            "archive_reserved_name".to_owned(),
        ));
    }
    Ok(Some(file_name.to_owned()))
}

fn is_runtime_payload_file(file_name: &str) -> bool {
    if file_name.eq_ignore_ascii_case("whisper-server")
        || file_name.eq_ignore_ascii_case("whisper-server.exe")
    {
        return true;
    }
    if Path::new(file_name)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("dll") || ext.eq_ignore_ascii_case("so"))
    {
        return true;
    }
    file_name.to_ascii_lowercase().contains(".so.")
}

fn write_runtime_file_atomic(
    bin_dir: &Path,
    file_name: &str,
    data: &[u8],
) -> Result<PathBuf, LocalSttError> {
    let final_path = bin_dir.join(file_name);
    if matches!(
        bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&final_path),
        Ok(true)
    ) {
        return Err(LocalSttError::Io("runtime_target_symlink".to_owned()));
    }
    let tmp_path = bin_dir.join(format!(".{file_name}.tmp"));
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&tmp_path)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    file.write_all(data)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    file.sync_all()
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    drop(file);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o755))
            .map_err(|err| LocalSttError::Io(err.to_string()))?;
    }

    if let Err(err) = std::fs::rename(&tmp_path, &final_path) {
        if let Err(clean_err) = std::fs::remove_file(&tmp_path)
            && clean_err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %clean_err, "failed to remove temporary runtime file");
        }
        return Err(LocalSttError::Io(err.to_string()));
    }
    Ok(final_path)
}
