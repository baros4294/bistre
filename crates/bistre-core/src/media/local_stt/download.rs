//! Atomic resumable HTTP model downloads, streaming SHA-256 verification, and confined deletion.

use std::fs::{File, OpenOptions};
use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_crypto::Sha256Stream;
use tokio::sync::watch;

use bistre_platform::http_clients::{HttpClient, HttpResponse, validate_ota_initial_url};
use bistre_platform::http_types::{HeaderName, HeaderValue, RANGE, StatusCode};
use bistre_protocol::url_parse::Url;

use super::catalog::{
    LocalSttModelSpec, MODELS_STT_REL_ROOT, model_rel_dir, model_rel_file, model_rel_part_file,
};
use super::{DownloadProgress, LocalSttError, ModelInstallState, compute_percent};

/// Optional test-only async hook invoked between verification and final rename.
#[cfg(test)]
pub(super) type PreRenameHook =
    std::sync::Arc<dyn Fn() -> std::pin::Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

/// Hard ceiling on a single downloaded local STT model artifact (2 GiB).
const MAX_MODEL_ARTIFACT_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// Minimum interval between download progress notifications unless percentage advances.
const PROGRESS_MIN_INTERVAL: Duration = Duration::from_millis(100);
/// Maximum automatic clean-retry attempts for transient HTTP 5xx/429 or transport failures.
const MAX_DOWNLOAD_ATTEMPTS: usize = 2;

/// Validates a model download URL using Bistre's hardened OTA initial-URL policy.
pub(super) fn validate_model_url(raw_url: &str) -> Result<(), LocalSttError> {
    let parsed =
        Url::parse(raw_url).map_err(|_| LocalSttError::DownloadFailed("invalid_url".to_owned()))?;
    validate_ota_initial_url(&parsed)
        .map_err(|reason| LocalSttError::DownloadFailed(reason.to_owned()))
}

/// Returns the installed regular-file byte length for `spec`, or `0` if absent or a symlink.
pub(super) fn installed_file_size(data_dir: &Path, spec: &LocalSttModelSpec) -> u64 {
    let full = data_dir.join(model_rel_file(spec));
    if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&full).unwrap_or(true) {
        return 0;
    }
    match std::fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_file() => meta.len(),
        Ok(_) | Err(_) => 0,
    }
}

/// Removes installed model files and any `.part` staging file inside `data_dir` with confinement.
pub(super) fn remove_model_files_confined(
    data_dir: &Path,
    spec: &LocalSttModelSpec,
) -> Result<bool, LocalSttError> {
    let mut removed_any = false;
    for rel in [model_rel_file(spec), model_rel_part_file(spec)] {
        match bistre_crypto::fs_confinement::unlink_confined_file(data_dir, &rel) {
            Ok(()) => removed_any = true,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(err) => return Err(LocalSttError::Io(err.to_string())),
        }
    }
    let model_dir = data_dir.join(model_rel_dir(spec.id));
    if let Err(err) = std::fs::remove_dir(&model_dir)
        && !matches!(
            err.kind(),
            std::io::ErrorKind::NotFound | std::io::ErrorKind::DirectoryNotEmpty
        )
    {
        tracing::debug!(error = %err, "model directory not empty or already removed");
    }
    Ok(removed_any)
}

struct DownloadContext<'a> {
    data_dir: &'a Path,
    http: &'a HttpClient,
    spec: &'a LocalSttModelSpec,
    file_lock: &'a tokio::sync::Mutex<()>,
    #[cfg(test)]
    pre_rename_hook: Option<&'a PreRenameHook>,
}

struct OpenPart {
    file: File,
    hasher: Sha256Stream,
    start_offset: u64,
    total_bytes: u64,
}

/// Downloads `spec` with HTTP `Range` resume and clean-retry fallback, verifying SHA-256 before
/// atomically renaming `.part` to the final model path under `file_lock`.
pub(super) async fn download_model_with_retry<F>(
    data_dir: &Path,
    http: &HttpClient,
    spec: &LocalSttModelSpec,
    cancel_rx: &mut watch::Receiver<bool>,
    file_lock: &tokio::sync::Mutex<()>,
    #[cfg(test)] pre_rename_hook: Option<&PreRenameHook>,
    on_progress: &mut F,
) -> Result<PathBuf, LocalSttError>
where
    F: FnMut(DownloadProgress),
{
    let ctx = DownloadContext {
        data_dir,
        http,
        spec,
        file_lock,
        #[cfg(test)]
        pre_rename_hook,
    };
    let mut last_err = LocalSttError::DownloadFailed("download_not_started".to_owned());
    for attempt in 0..MAX_DOWNLOAD_ATTEMPTS {
        if *cancel_rx.borrow() {
            return Err(LocalSttError::DownloadCancelled(spec.id.to_owned()));
        }
        match download_once(&ctx, cancel_rx, attempt > 0, on_progress).await {
            Ok(path) => return Ok(path),
            Err(err)
                if is_retryable_download_error(&err) && attempt + 1 < MAX_DOWNLOAD_ATTEMPTS =>
            {
                tracing::warn!(model_id = spec.id, attempt, error = %err, "retrying local STT model download");
                last_err = err;
            }
            Err(err) => return Err(err),
        }
    }
    Err(last_err)
}

async fn download_once<F>(
    ctx: &DownloadContext<'_>,
    cancel_rx: &mut watch::Receiver<bool>,
    clean_restart: bool,
    on_progress: &mut F,
) -> Result<PathBuf, LocalSttError>
where
    F: FnMut(DownloadProgress),
{
    let spec = ctx.spec;
    let dir_owned = ctx.data_dir.to_path_buf();
    let spec_copy = *spec;
    let (final_path, part_path, existing_len) =
        crate::task_spawn::spawn_blocking_erased(move || {
            prepare_download_paths(&dir_owned, &spec_copy, clean_restart)
        })
        .await
        .map_err(|_| LocalSttError::Io("prepare_task_aborted".to_owned()))??;

    let mut req = ctx.http.get(spec.download_url);
    let resume_offset =
        if existing_len > 0 && (spec.size_bytes == 0 || existing_len < spec.size_bytes) {
            let range_val = HeaderValue::from_str(&format!("bytes={existing_len}-"))
                .map_err(|_| LocalSttError::DownloadFailed("invalid_range_header".to_owned()))?;
            req = req.header(RANGE, range_val);
            existing_len
        } else {
            0
        };

    let mut resp = req
        .send()
        .await
        .map_err(|err| LocalSttError::DownloadFailed(err.to_string()))?;

    let is_partial = resp.status().as_u16() == 206
        && resume_offset > 0
        && content_range_starts_at(&resp, resume_offset);
    let part = open_part_for_response(
        &part_path,
        is_partial,
        resp.status(),
        resp.content_length(),
        resume_offset,
        spec.size_bytes,
    )
    .await?;
    let total_bytes = part.total_bytes;

    on_progress(DownloadProgress {
        model_id: spec.id.to_owned(),
        downloaded_bytes: part.start_offset,
        total_bytes,
        percent: compute_percent(part.start_offset, total_bytes),
        state: ModelInstallState::Downloading,
    });

    let written = match stream_and_verify_part(&mut resp, part, spec, cancel_rx, on_progress).await
    {
        Ok(bytes) => bytes,
        Err(err) => {
            if !is_retryable_download_error(&err)
                && let Err(clean_err) = remove_file_async(part_path).await
            {
                tracing::debug!(error = %clean_err, "failed to remove partial STT model");
            }
            return Err(err);
        }
    };

    #[cfg(test)]
    if let Some(hook) = ctx.pre_rename_hook {
        hook().await;
    }

    let file_guard = ctx.file_lock.lock().await;
    if *cancel_rx.borrow() {
        if let Err(clean_err) = remove_file_async(part_path).await {
            tracing::debug!(
                error = %clean_err,
                "failed to clean up partial after cancellation before rename"
            );
        }
        return Err(LocalSttError::DownloadCancelled(spec.id.to_owned()));
    }

    let (src, dst) = (part_path.clone(), final_path.clone());
    let renamed = crate::task_spawn::spawn_blocking_erased(move || {
        std::fs::rename(&src, &dst).map_err(|err| LocalSttError::Io(err.to_string()))
    })
    .await
    .map_err(|_| LocalSttError::Io("rename_task_aborted".to_owned()))?;
    if let Err(err) = renamed {
        if let Err(clean_err) = remove_file_async(part_path).await {
            tracing::debug!(error = %clean_err, "failed to clean up partial after rename failure");
        }
        return Err(err);
    }
    drop(file_guard);

    on_progress(DownloadProgress {
        model_id: spec.id.to_owned(),
        downloaded_bytes: written,
        total_bytes: total_bytes.max(written),
        percent: 100,
        state: ModelInstallState::Installed,
    });
    Ok(final_path)
}

async fn stream_and_verify_part<F>(
    resp: &mut HttpResponse,
    part: OpenPart,
    spec: &LocalSttModelSpec,
    cancel_rx: &mut watch::Receiver<bool>,
    on_progress: &mut F,
) -> Result<u64, LocalSttError>
where
    F: FnMut(DownloadProgress),
{
    let OpenPart {
        mut file,
        mut hasher,
        start_offset,
        total_bytes,
    } = part;
    let mut written = start_offset;
    let mut last_pct = compute_percent(written, total_bytes);
    let mut last_emit = Instant::now();

    while let Some(chunk) = next_chunk_cancellable(resp, cancel_rx, spec.id).await? {
        written = written.saturating_add(u64::try_from(chunk.len()).unwrap_or(u64::MAX));
        if written > MAX_MODEL_ARTIFACT_BYTES || (spec.size_bytes > 0 && written > spec.size_bytes)
        {
            return Err(LocalSttError::SizeMismatch {
                model_id: spec.id.to_owned(),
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
        .map_err(|_| LocalSttError::Io("write_task_aborted".to_owned()))??;

        let pct = compute_percent(written, total_bytes);
        if last_emit.elapsed() >= PROGRESS_MIN_INTERVAL || pct > last_pct {
            on_progress(DownloadProgress {
                model_id: spec.id.to_owned(),
                downloaded_bytes: written,
                total_bytes,
                percent: pct,
                state: ModelInstallState::Downloading,
            });
            last_pct = pct;
            last_emit = Instant::now();
        }
    }

    if *cancel_rx.borrow() {
        return Err(LocalSttError::DownloadCancelled(spec.id.to_owned()));
    }

    crate::task_spawn::spawn_blocking_erased(move || {
        file.sync_all()
            .map_err(|err| LocalSttError::Io(err.to_string()))
    })
    .await
    .map_err(|_| LocalSttError::Io("sync_task_aborted".to_owned()))??;

    on_progress(DownloadProgress {
        model_id: spec.id.to_owned(),
        downloaded_bytes: written,
        total_bytes: total_bytes.max(written),
        percent: 100,
        state: ModelInstallState::Verifying,
    });

    if written == 0 || (spec.size_bytes > 0 && written != spec.size_bytes) {
        return Err(LocalSttError::SizeMismatch {
            model_id: spec.id.to_owned(),
            expected: spec.size_bytes,
            actual: written,
        });
    }
    let actual_sha = hasher.finalize_hex();
    if actual_sha != spec.sha256 {
        return Err(LocalSttError::ChecksumMismatch {
            model_id: spec.id.to_owned(),
            expected: spec.sha256.to_owned(),
            actual: actual_sha,
        });
    }
    Ok(written)
}

async fn wait_for_cancel(cancel_rx: &mut watch::Receiver<bool>) {
    if cancel_rx.wait_for(|&cancelled| cancelled).await.is_err() {
        tracing::debug!("local STT cancel channel closed");
    }
}

pub(super) async fn next_chunk_cancellable(
    resp: &mut HttpResponse,
    cancel_rx: &mut watch::Receiver<bool>,
    model_id: &str,
) -> Result<Option<bytes::Bytes>, LocalSttError> {
    if *cancel_rx.borrow() {
        return Err(LocalSttError::DownloadCancelled(model_id.to_owned()));
    }
    tokio::select! {
        biased;
        () = wait_for_cancel(cancel_rx) => {
            Err(LocalSttError::DownloadCancelled(model_id.to_owned()))
        }
        res = resp.chunk() => {
            res.map_err(|err| LocalSttError::DownloadFailed(err.to_string()))
        }
    }
}

fn is_retryable_download_error(err: &LocalSttError) -> bool {
    matches!(err, LocalSttError::DownloadFailed(msg) if !msg.starts_with("http_4"))
}

fn prepare_download_paths(
    data_dir: &Path,
    spec: &LocalSttModelSpec,
    clean_restart: bool,
) -> Result<(PathBuf, PathBuf, u64), LocalSttError> {
    bistre_protocol::ensure_private_dir(&data_dir.join(MODELS_STT_REL_ROOT))
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    bistre_protocol::ensure_private_dir(&data_dir.join(model_rel_dir(spec.id)))
        .map_err(|err| LocalSttError::Io(err.to_string()))?;

    let final_path = data_dir.join(model_rel_file(spec));
    let part_path = data_dir.join(model_rel_part_file(spec));
    let existing_len = match std::fs::symlink_metadata(&part_path) {
        Ok(meta) if meta.file_type().is_symlink() || !meta.is_file() || clean_restart => {
            if let Err(err) = std::fs::remove_file(&part_path)
                && err.kind() != std::io::ErrorKind::NotFound
            {
                return Err(LocalSttError::Io(err.to_string()));
            }
            0
        }
        Ok(meta) => meta.len(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => 0,
        Err(err) => return Err(LocalSttError::Io(err.to_string())),
    };
    Ok((final_path, part_path, existing_len))
}

async fn open_part_for_response(
    part_path: &Path,
    is_partial: bool,
    status: StatusCode,
    content_length: Option<u64>,
    resume_offset: u64,
    declared_size: u64,
) -> Result<OpenPart, LocalSttError> {
    if status.as_u16() == 206 && !is_partial {
        return Err(LocalSttError::DownloadFailed(
            "unexpected_partial_content_range".to_owned(),
        ));
    }
    if !is_partial && !status.is_success() {
        return Err(LocalSttError::DownloadFailed(format!(
            "http_{}",
            status.as_u16()
        )));
    }
    let total_bytes = if declared_size > 0 {
        declared_size
    } else if is_partial {
        content_length.map_or(resume_offset, |rem| resume_offset.saturating_add(rem))
    } else {
        content_length.unwrap_or(0)
    };
    if total_bytes > MAX_MODEL_ARTIFACT_BYTES {
        return Err(LocalSttError::SizeMismatch {
            model_id: part_path.to_string_lossy().into_owned(),
            expected: MAX_MODEL_ARTIFACT_BYTES,
            actual: total_bytes,
        });
    }
    let path_owned = part_path.to_path_buf();
    let (file, hasher, start_offset) = crate::task_spawn::spawn_blocking_erased(move || {
        open_and_hash_part(&path_owned, is_partial, resume_offset)
    })
    .await
    .map_err(|_| LocalSttError::Io("open_part_aborted".to_owned()))??;
    Ok(OpenPart {
        file,
        hasher,
        start_offset,
        total_bytes,
    })
}

fn content_range_starts_at(resp: &HttpResponse, expected_start: u64) -> bool {
    let header_name = HeaderName::from_static("content-range");
    let Some(val) = resp.headers().get(&header_name) else {
        return false;
    };
    let Ok(raw) = val.to_str() else {
        return false;
    };
    let Some(byte_range) = raw.trim().strip_prefix("bytes ") else {
        return false;
    };
    let Some((start_str, _)) = byte_range.split_once('-') else {
        return false;
    };
    start_str.trim().parse::<u64>() == Ok(expected_start)
}

fn open_and_hash_part(
    part_path: &Path,
    resume: bool,
    expected_offset: u64,
) -> Result<(File, Sha256Stream, u64), LocalSttError> {
    if resume {
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(part_path)
            .map_err(|err| LocalSttError::DownloadFailed(format!("resume_part_open:{err}")))?;
        let mut hasher = Sha256Stream::new();
        let mut buf = vec![0_u8; 64 * 1024];
        let mut bytes_read = 0_u64;
        loop {
            let n = file
                .read(&mut buf)
                .map_err(|err| LocalSttError::Io(err.to_string()))?;
            if n == 0 {
                break;
            }
            if let Some(slice) = buf.get(..n) {
                hasher.update(slice);
            }
            bytes_read = bytes_read.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
        }
        if bytes_read != expected_offset {
            return Err(LocalSttError::DownloadFailed(format!(
                "resume_offset_drift:expected_{expected_offset}_actual_{bytes_read}"
            )));
        }
        file.seek(SeekFrom::End(0))
            .map_err(|err| LocalSttError::Io(err.to_string()))?;
        return Ok((file, hasher, bytes_read));
    }
    let mut opts = OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    let file = opts
        .open(part_path)
        .map_err(|err| LocalSttError::Io(err.to_string()))?;
    Ok((file, Sha256Stream::new(), 0))
}

pub(super) async fn remove_file_async(path: PathBuf) -> Result<(), LocalSttError> {
    crate::task_spawn::spawn_blocking_erased(move || match std::fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(LocalSttError::Io(err.to_string())),
    })
    .await
    .map_err(|_| LocalSttError::Io("cleanup_task_aborted".to_owned()))?
}
