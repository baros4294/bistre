//! Bounded `ffmpeg` keyframe and audio track extraction for `media_fallback.rs`.

use std::io::Read as _;
use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::time::Duration;

use bistre_protocol::StoredAttachment;
use tokio::sync::Semaphore;

use crate::attachments::resolve_blob_path;
#[cfg(feature = "desktop-host")]
use bistre_platform::process_util::{no_window_command, run_bounded};

const MAX_VIDEO_KEYFRAMES: usize = 6;
const MAX_TOTAL_KEYFRAME_BYTES: u64 = 2 * 1024 * 1024;
const MAX_EXTRACTED_AUDIO_BYTES: u64 = 8 * 1024 * 1024;
const HASH_STREAM_BUF_BYTES: usize = 16 * 1024;
#[cfg(feature = "desktop-host")]
const FFMPEG_TIMEOUT: Duration = Duration::from_secs(15);

#[cfg(feature = "desktop-host")]
fn ffmpeg_program() -> PathBuf {
    #[cfg(all(test, unix))]
    if let Some(path) = test_hook::current_override() {
        return path;
    }
    PathBuf::from("ffmpeg")
}

pub(super) fn cache_dir_for(data_dir: &Path, blake3_hex: &str) -> PathBuf {
    data_dir
        .join("attachments")
        .join(format!("fallback_{blake3_hex}"))
}

pub(super) fn rename_keyframes_for_video(
    frames: &[StoredAttachment],
    video_name: &str,
) -> Vec<StoredAttachment> {
    frames
        .iter()
        .enumerate()
        .map(|(idx, frame)| {
            let mut renamed = frame.clone();
            renamed.name = format!("{video_name}_frame_{:02}.jpg", idx + 1);
            renamed
        })
        .collect()
}

pub(super) fn format_video_note(name: &str, frames: usize, audio_tr: Option<&str>) -> String {
    match audio_tr {
        Some(tr) => format!(
            "[Video fallback for {name}: extracted {frames} keyframes]\n[Video audio transcript]\n{tr}"
        ),
        None => format!("[Video fallback for {name}: extracted {frames} keyframes]"),
    }
}

fn resolve_and_prepare_dir(data_dir: &Path, dir: &Path, att: &StoredAttachment) -> Option<PathBuf> {
    let src = resolve_blob_path(data_dir, att)?;
    if std::fs::create_dir_all(dir).is_err() {
        return None;
    }
    Some(src)
}

#[cfg(not(feature = "desktop-host"))]
async fn run_ffmpeg_bounded(
    _src_path: &Path,
    _extra_args: &[&str],
    _output: &Path,
    _dir: &Path,
    _ffmpeg_sem: &Semaphore,
) -> bool {
    std::future::ready(false).await
}

#[cfg(feature = "desktop-host")]
async fn run_ffmpeg_bounded(
    src_path: &Path,
    extra_args: &[&str],
    output: &Path,
    dir: &Path,
    ffmpeg_sem: &Semaphore,
) -> bool {
    {
        let mut cmd = no_window_command(ffmpeg_program());
        cmd.args(["-hide_banner", "-loglevel", "error", "-y", "-i"])
            .arg(src_path)
            .args(extra_args)
            .arg(output)
            .current_dir(dir);
        let Ok(permit) = ffmpeg_sem.acquire().await else {
            return false;
        };
        let ok = run_bounded(cmd, FFMPEG_TIMEOUT).await.is_ok();
        drop(permit);
        ok
    }
}

/// Streams `path` in fixed chunks into `blake3::Hasher` up to `max_bytes` so extracted media
/// artifacts are never loaded wholly into RAM. Fails closed on non-regular, empty, or oversized
/// files.
fn hash_file_streaming_bounded(path: &Path, max_bytes: u64) -> std::io::Result<(u64, String)> {
    let file = std::fs::File::open(path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "extracted media artifact is not a regular file",
        ));
    }
    let mut reader = file.take(max_bytes.saturating_add(1));
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0_u8; HASH_STREAM_BUF_BYTES];
    let mut total: u64 = 0;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
        if total > max_bytes {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("extracted media artifact exceeds {max_bytes}-byte limit"),
            ));
        }
        if let Some(chunk) = buf.get(..n) {
            hasher.update(chunk);
        }
    }
    if total == 0 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "extracted media artifact is empty",
        ));
    }
    Ok((total, hasher.finalize().to_hex().to_string()))
}

fn build_cached_attachment(
    data_dir: &Path,
    path: &Path,
    id_prefix: &str,
    name: String,
    mime_type: &str,
    max_bytes: u64,
) -> Option<StoredAttachment> {
    let Ok(rel) = path.strip_prefix(data_dir) else {
        return None;
    };
    let (size_bytes, hash) = match hash_file_streaming_bounded(path, max_bytes) {
        Ok(res) => res,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, "extracted media artifact skipped");
            }
            return None;
        }
    };
    Some(StoredAttachment {
        id: format!("{id_prefix}{}", hash.get(..8).unwrap_or(&hash)),
        name,
        mime_type: mime_type.to_owned(),
        blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
        size_bytes,
        blake3_hex: hash,
    })
}

enum CacheLookup<T> {
    Hit(T),
    Miss(PathBuf),
    Unavailable,
}

async fn run_blocking_opt<T, F>(context: &'static str, work: F) -> Option<T>
where
    T: Send + 'static,
    F: FnOnce() -> Option<T> + Send + 'static,
{
    match crate::task_spawn::spawn_blocking_erased(work).await {
        Ok(res) => res,
        Err(err) => {
            tracing::warn!(error = %err, "{context}");
            None
        }
    }
}

pub(super) async fn extract_video_keyframes_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    ffmpeg_sem: &Semaphore,
) -> Vec<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let (data_dir_owned, dir_owned, att_owned) = (data_dir.to_path_buf(), dir.clone(), att.clone());
    let lookup = run_blocking_opt("video keyframe cache lookup task failed", move || {
        if let Some(existing) = read_cached_keyframes(&data_dir_owned, &dir_owned, &att_owned.name)
            && !existing.is_empty()
        {
            return Some(CacheLookup::Hit(existing));
        }
        Some(
            match resolve_and_prepare_dir(&data_dir_owned, &dir_owned, &att_owned) {
                Some(src_path) => CacheLookup::Miss(src_path),
                None => CacheLookup::Unavailable,
            },
        )
    })
    .await;
    let src_path = match lookup {
        Some(CacheLookup::Hit(existing)) => return existing,
        Some(CacheLookup::Miss(src_path)) => src_path,
        Some(CacheLookup::Unavailable) | None => return Vec::new(),
    };
    let max_frames = MAX_VIDEO_KEYFRAMES.to_string();
    let args = [
        "-vf",
        "fps=1/5,scale='min(768,iw)':-2",
        "-frames:v",
        &max_frames,
        "-q:v",
        "4",
    ];
    if !run_ffmpeg_bounded(
        &src_path,
        &args,
        &dir.join("frame_%02d.jpg"),
        &dir,
        ffmpeg_sem,
    )
    .await
    {
        return Vec::new();
    }
    let (data_dir_owned, name_owned) = (data_dir.to_path_buf(), att.name.clone());
    run_blocking_opt("video keyframe cache read task failed", move || {
        read_cached_keyframes(&data_dir_owned, &dir, &name_owned)
    })
    .await
    .unwrap_or_default()
}

fn read_cached_keyframes(
    data_dir: &Path,
    dir: &Path,
    video_name: &str,
) -> Option<Vec<StoredAttachment>> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return None;
    };
    let mut paths: Vec<PathBuf> = entries
        .filter_map(|e| match e {
            Ok(x) => Some(x.path()),
            Err(_) => None,
        })
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("frame_"))
                && p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("jpg"))
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut paths, &mut Ord::cmp);
    let (mut out, mut total) = (Vec::new(), 0_u64);
    for (idx, path) in paths.into_iter().take(MAX_VIDEO_KEYFRAMES).enumerate() {
        let Some(frame) = build_cached_attachment(
            data_dir,
            &path,
            &format!("kf_{idx}_"),
            format!("{video_name}_frame_{:02}.jpg", idx + 1),
            "image/jpeg",
            MAX_TOTAL_KEYFRAME_BYTES,
        ) else {
            continue;
        };
        if total.saturating_add(frame.size_bytes) > MAX_TOTAL_KEYFRAME_BYTES {
            break;
        }
        total = total.saturating_add(frame.size_bytes);
        out.push(frame);
    }
    Some(out)
}

pub(super) async fn extract_video_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    ffmpeg_sem: &Semaphore,
) -> Option<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let audio_path = dir.join("track.mp3");
    let audio_name = format!("{}.mp3", att.name);
    let (data_dir_owned, dir_owned, audio_path_owned, audio_name_owned, att_owned) = (
        data_dir.to_path_buf(),
        dir.clone(),
        audio_path.clone(),
        audio_name.clone(),
        att.clone(),
    );
    let lookup = run_blocking_opt("video audio cache lookup task failed", move || {
        if let Some(existing) = build_cached_attachment(
            &data_dir_owned,
            &audio_path_owned,
            "va_",
            audio_name_owned,
            "audio/mpeg",
            MAX_EXTRACTED_AUDIO_BYTES,
        ) {
            return Some(CacheLookup::Hit(existing));
        }
        Some(
            match resolve_and_prepare_dir(&data_dir_owned, &dir_owned, &att_owned) {
                Some(src_path) => CacheLookup::Miss(src_path),
                None => CacheLookup::Unavailable,
            },
        )
    })
    .await?;
    let src_path = match lookup {
        CacheLookup::Hit(existing) => return Some(existing),
        CacheLookup::Miss(src_path) => src_path,
        CacheLookup::Unavailable => return None,
    };
    let args = [
        "-vn", "-ac", "1", "-ar", "16000", "-b:a", "48k", "-fs", "8388608",
    ];
    if !run_ffmpeg_bounded(&src_path, &args, &audio_path, &dir, ffmpeg_sem).await {
        return None;
    }
    let data_dir_owned = data_dir.to_path_buf();
    run_blocking_opt("video audio cache read task failed", move || {
        build_cached_attachment(
            &data_dir_owned,
            &audio_path,
            "va_",
            audio_name,
            "audio/mpeg",
            MAX_EXTRACTED_AUDIO_BYTES,
        )
    })
    .await
}

#[cfg(all(test, unix))]
pub(crate) use test_hook::override_ffmpeg_for_test;

#[cfg(all(test, unix))]
mod test_hook {
    use std::path::PathBuf;
    use std::sync::{LazyLock, Mutex};

    static OVERRIDE: Mutex<Option<PathBuf>> = Mutex::new(None);
    static LOCK: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(|| tokio::sync::Mutex::new(()));

    pub(crate) struct FfmpegTestOverride {
        _serial: tokio::sync::MutexGuard<'static, ()>,
    }

    impl Drop for FfmpegTestOverride {
        fn drop(&mut self) {
            *bistre_protocol::lock_or_recover(&OVERRIDE, "ffmpeg_override") = None;
        }
    }

    pub(crate) async fn override_ffmpeg_for_test(program: PathBuf) -> FfmpegTestOverride {
        let serial = LOCK.lock().await;
        *bistre_protocol::lock_or_recover(&OVERRIDE, "ffmpeg_override") = Some(program);
        FfmpegTestOverride { _serial: serial }
    }

    pub(super) fn current_override() -> Option<PathBuf> {
        bistre_protocol::lock_or_recover(&OVERRIDE, "ffmpeg_override").clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn streaming_blake3_matches_direct_hash_rejects_oversized_or_empty()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let payload: Vec<u8> = (0..(HASH_STREAM_BUF_BYTES + 123))
            .map(|i| u8::try_from(i % 251).unwrap_or(0))
            .collect();
        let file = dir.path().join("frame_01.jpg");
        bistre_protocol::atomic_write_bytes(&file, &payload)?;

        let expected_hash = blake3::hash(&payload).to_hex().to_string();
        let (size, actual_hash) = hash_file_streaming_bounded(&file, payload.len() as u64)?;
        assert_eq!(size, payload.len() as u64);
        assert_eq!(actual_hash, expected_hash);

        let oversized = hash_file_streaming_bounded(&file, (payload.len() - 1) as u64).err();
        assert_eq!(
            oversized.map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidData)
        );

        let empty = dir.path().join("empty.jpg");
        bistre_protocol::atomic_write_bytes(&empty, b"")?;
        let empty_err = hash_file_streaming_bounded(&empty, 1024).err();
        assert_eq!(
            empty_err.map(|e| e.kind()),
            Some(std::io::ErrorKind::InvalidData)
        );
        Ok(())
    }
}
