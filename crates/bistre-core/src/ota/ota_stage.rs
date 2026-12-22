//! Verified OTA payload download, streaming SHA-256 verification, and atomic staging commit
//! (`3B-P0-4`, `A-031`, `A-104`, `D5-8`).

use std::fs::File;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_crypto::Sha256Stream;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use super::semver_util::{
    is_same_semver, is_semver_newer, remove_file_with_sharing_retry_sync,
    rename_with_sharing_retry_sync,
};
use super::updater::{VerifiedManifest, normalize_sha256, require_secure_url};

/// Hard cap on a staged OTA payload.
pub(crate) const MAX_OTA_PAYLOAD_BYTES: u64 = 256 * 1024 * 1024;
/// Minimum interval between OTA download progress events unless percentage advances.
const OTA_PROGRESS_MIN_INTERVAL: Duration = Duration::from_millis(100);

/// Receipt written atomically to `<data_dir>/ota_staging/staged.json` once a payload passes
/// SHA-256 verification. Carries the signed manifest & Ed25519 signature so `ota_install`
/// never trusts unsigned disk metadata (`A-031`).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct StagedUpdateReceipt {
    pub version: String,
    pub payload_path: String,
    pub sha256: String,
    pub reinstall: bool,
    #[serde(default)]
    pub manifest_json: String,
    #[serde(default)]
    pub manifest_sig: String,
}

/// Progress sample emitted while staging an OTA update payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UpdateProgress {
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub phase: &'static str,
}

/// Downloads and verifies an OTA payload offline via SHA-256 before staging into `<data_dir>/ota_staging/`.
#[cfg(test)]
pub(crate) async fn stage_update_artifact(
    http: &reqwest::Client,
    data_dir: &Path,
    check: &VerifiedManifest,
    current_version: &str,
    active_runs: u32,
) -> BistreResult<String> {
    stage_update_artifact_with_mode(http, data_dir, check, current_version, active_runs, false)
        .await
}

/// [`stage_update_artifact`] with explicit opt-in for reinstalling the exact running version.
#[cfg(test)]
pub(crate) async fn stage_update_artifact_with_mode(
    http: &reqwest::Client,
    data_dir: &Path,
    check: &VerifiedManifest,
    current_version: &str,
    active_runs: u32,
    allow_reinstall: bool,
) -> BistreResult<String> {
    stage_update_artifact_with_progress(
        http,
        data_dir,
        check,
        current_version,
        active_runs,
        allow_reinstall,
        |_| {},
    )
    .await
}

fn validate_stage_preconditions<'a>(
    check: &'a VerifiedManifest,
    current_version: &str,
    active_runs: u32,
    allow_reinstall: bool,
) -> BistreResult<(&'a str, String)> {
    let version_ok = is_semver_newer(&check.latest_version, current_version)
        || (allow_reinstall && is_same_semver(&check.latest_version, current_version));
    if !version_ok {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaIntegrityFailed,
            "ota_not_newer",
        ));
    }
    // Enforce external ownership and active-run guards across ALL tracks (`A-104`).
    if check.ownership_mode != "self_managed" {
        return Err(BistreError::new(DiagnosticKey::OtaManagedExternally));
    }
    if active_runs > 0 {
        return Err(BistreError::new(DiagnosticKey::OtaActiveRunsDeferred));
    }
    let url = require_secure_url(&check.download_url, "invalid_download_url")?;
    let expected_sha = normalize_sha256(&check.sha256_hex).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, "ota_sha256_missing")
    })?;
    if check.download_size_bytes > MAX_OTA_PAYLOAD_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaIntegrityFailed,
            "ota_payload_too_large",
        ));
    }
    Ok((url, expected_sha))
}

fn prepare_partial_file(data_dir: &Path, version: &str) -> BistreResult<(PathBuf, PathBuf, File)> {
    let root = data_dir.join("ota_staging");
    bistre_protocol::ensure_private_dir(&root)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_dir"))?;
    let staging_dir = root.join(safe_ota_slot_name(version));
    bistre_protocol::ensure_private_dir(&staging_dir)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_dir"))?;
    let artifact_path = staging_dir.join("payload.bin");
    let partial_path = staging_dir.join("payload.bin.partial");
    if let Err(err) = remove_file_with_sharing_retry_sync(&partial_path) {
        tracing::debug!(error = %err, "could not clear stale partial payload before download");
    }
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    let file = opts
        .open(&partial_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))?;
    Ok((artifact_path, partial_path, file))
}

fn sync_and_close_partial(file: File) -> BistreResult<()> {
    file.sync_all()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))?;
    drop(file);
    Ok(())
}

fn cleanup_partial_file(path: &Path) {
    if remove_file_with_sharing_retry_sync(path).is_err() {
        tracing::debug!("could not remove unverified OTA partial payload");
    }
}

async fn open_download_response(
    http: &reqwest::Client,
    url: &str,
    declared_size: u64,
) -> BistreResult<(reqwest::Response, u64)> {
    let resp =
        http.get(url).send().await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "download_connect")
        })?;
    if !resp.status().is_success() {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaCheckFailed,
            format!("download_http_{}", resp.status().as_u16()),
        ));
    }
    if resp
        .content_length()
        .is_some_and(|len| len > MAX_OTA_PAYLOAD_BYTES)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaIntegrityFailed,
            "ota_payload_too_large",
        ));
    }
    let total_bytes = if declared_size > 0 {
        declared_size
    } else {
        resp.content_length().unwrap_or(0)
    };
    Ok((resp, total_bytes))
}

async fn stream_chunks_to_partial<F>(
    resp: &mut reqwest::Response,
    mut file: File,
    total_bytes: u64,
    on_progress: &mut F,
) -> BistreResult<(File, Sha256Stream, u64, u64)>
where
    F: FnMut(UpdateProgress),
{
    let mut hasher = Sha256Stream::new();
    let mut written: u64 = 0;
    let mut last_emitted_bytes: u64 = 0;
    let mut last_emitted_pct: u64 = 0;
    let mut last_emit = Instant::now();
    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::OtaCheckFailed, "download_read"))?
    {
        written = written.saturating_add(u64::try_from(chunk.len()).unwrap_or(u64::MAX));
        if written > MAX_OTA_PAYLOAD_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::OtaIntegrityFailed,
                "ota_payload_too_large",
            ));
        }
        hasher.update(&chunk);
        file = tokio::task::spawn_blocking(move || {
            file.write_all(&chunk).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write")
            })?;
            Ok::<File, BistreError>(file)
        })
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write")
        })??;
        let pct = written
            .saturating_mul(100)
            .checked_div(total_bytes)
            .unwrap_or(0);
        if last_emit.elapsed() >= OTA_PROGRESS_MIN_INTERVAL
            || (total_bytes > 0 && pct > last_emitted_pct)
        {
            on_progress(UpdateProgress {
                downloaded_bytes: written,
                total_bytes,
                phase: "downloading",
            });
            last_emitted_bytes = written;
            last_emitted_pct = pct;
            last_emit = Instant::now();
        }
    }
    Ok((file, hasher, written, last_emitted_bytes))
}

struct StreamDigestCheck<'a> {
    written: u64,
    last_emitted_bytes: u64,
    total_bytes: u64,
    expected_size: u64,
    expected_sha: &'a str,
}

fn verify_stream_digest(
    info: &StreamDigestCheck<'_>,
    hasher: Sha256Stream,
    on_progress: &mut impl FnMut(UpdateProgress),
) -> BistreResult<()> {
    let resolved_total = info.total_bytes.max(info.written);
    if info.written != info.last_emitted_bytes {
        on_progress(UpdateProgress {
            downloaded_bytes: info.written,
            total_bytes: resolved_total,
            phase: "downloading",
        });
    }
    on_progress(UpdateProgress {
        downloaded_bytes: info.written,
        total_bytes: resolved_total,
        phase: "verifying",
    });
    if info.expected_size > 0 && info.written != info.expected_size {
        return Err(BistreError::with_detail(
            DiagnosticKey::OtaIntegrityFailed,
            "ota_size_mismatch",
        ));
    }
    if hasher.finalize_hex() == info.expected_sha {
        Ok(())
    } else {
        Err(BistreError::with_detail(
            DiagnosticKey::OtaIntegrityFailed,
            "ota_sha256_mismatch",
        ))
    }
}

async fn fail_stage(
    partial_path: PathBuf,
    written: u64,
    total_bytes: u64,
    on_progress: &mut impl FnMut(UpdateProgress),
) {
    on_progress(UpdateProgress {
        downloaded_bytes: written,
        total_bytes,
        phase: "failed",
    });
    if tokio::task::spawn_blocking(move || cleanup_partial_file(&partial_path))
        .await
        .is_err()
    {
        tracing::debug!("partial cleanup task failed");
    }
}

async fn stream_and_verify_partial<F>(
    resp: &mut reqwest::Response,
    file: File,
    total_bytes: u64,
    expected_size: u64,
    expected_sha: &str,
    on_progress: &mut F,
) -> Result<u64, (u64, BistreError)>
where
    F: FnMut(UpdateProgress),
{
    let (open_file, hasher, written, last_emitted_bytes) =
        match stream_chunks_to_partial(resp, file, total_bytes, on_progress).await {
            Ok(parts) => parts,
            Err(err) => return Err((0, err)),
        };
    let synced = tokio::task::spawn_blocking(move || sync_and_close_partial(open_file))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))
        .and_then(|res| res);
    if let Err(err) = synced {
        return Err((written, err));
    }
    verify_stream_digest(
        &StreamDigestCheck {
            written,
            last_emitted_bytes,
            total_bytes,
            expected_size,
            expected_sha,
        },
        hasher,
        on_progress,
    )
    .map(|()| written)
    .map_err(|err| (written, err))
}

/// Downloads, hashes, and atomically stages a verified update payload, emitting throttled progress.
pub(crate) async fn stage_update_artifact_with_progress<F>(
    http: &reqwest::Client,
    data_dir: &Path,
    check: &VerifiedManifest,
    current_version: &str,
    active_runs: u32,
    allow_reinstall: bool,
    mut on_progress: F,
) -> BistreResult<String>
where
    F: FnMut(UpdateProgress),
{
    let (url, expected_sha) =
        validate_stage_preconditions(check, current_version, active_runs, allow_reinstall)?;
    let (mut resp, total_bytes) =
        open_download_response(http, url, check.download_size_bytes).await?;
    on_progress(UpdateProgress {
        downloaded_bytes: 0,
        total_bytes,
        phase: "downloading",
    });

    let (dir_owned, ver_owned) = (data_dir.to_path_buf(), check.latest_version.clone());
    let (artifact_path, partial_path, file) =
        tokio::task::spawn_blocking(move || prepare_partial_file(&dir_owned, &ver_owned))
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_dir")
            })??;

    let written = match stream_and_verify_partial(
        &mut resp,
        file,
        total_bytes,
        check.download_size_bytes,
        &expected_sha,
        &mut on_progress,
    )
    .await
    {
        Ok(bytes) => bytes,
        Err((bytes, err)) => {
            fail_stage(partial_path, bytes, total_bytes, &mut on_progress).await;
            return Err(err);
        }
    };

    let artifact_str = artifact_path.to_string_lossy().into_owned();
    let commit_dir = data_dir.to_path_buf();
    let receipt = StagedUpdateReceipt {
        version: check.latest_version.clone(),
        payload_path: artifact_str.clone(),
        sha256: expected_sha,
        reinstall: allow_reinstall,
        manifest_json: check.manifest_json.clone(),
        manifest_sig: check.manifest_sig.clone(),
    };
    let commit_res = tokio::task::spawn_blocking(move || {
        rename_with_sharing_retry_sync(&partial_path, &artifact_path).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write")
        })?;
        write_staged_receipt_record(&commit_dir, &receipt)
    })
    .await
    .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))?;
    if let Err(err) = commit_res {
        on_progress(UpdateProgress {
            downloaded_bytes: written,
            total_bytes,
            phase: "failed",
        });
        return Err(err);
    }
    on_progress(UpdateProgress {
        downloaded_bytes: written,
        total_bytes: total_bytes.max(written),
        phase: "ready",
    });
    Ok(artifact_str)
}

fn safe_ota_slot_name(version: &str) -> String {
    let safe_ver: String = version
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '.' || *c == '-' || *c == '_')
        .collect();
    if safe_ver.is_empty() {
        "staged".to_owned()
    } else {
        safe_ver
    }
}

pub(crate) fn write_staged_receipt_record(
    data_dir: &Path,
    receipt: &StagedUpdateReceipt,
) -> BistreResult<()> {
    let receipt_bytes = serde_json::to_vec_pretty(receipt)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))?;
    let receipt_path = data_dir.join("ota_staging").join("staged.json");
    bistre_protocol::atomic_write_bytes_private(&receipt_path, &receipt_bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ota_staging_write"))
}
