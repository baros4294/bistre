//! Bounded `ffmpeg` keyframe and audio track extraction for `media_fallback.rs`.

use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::StoredAttachment;
use tokio::sync::Semaphore;

use crate::attachments::resolve_blob_path;
use crate::process_util::{no_window_command, run_bounded};

const MAX_VIDEO_KEYFRAMES: usize = 6;
const MAX_TOTAL_KEYFRAME_BYTES: u64 = 2 * 1024 * 1024;
const FFMPEG_TIMEOUT: Duration = Duration::from_secs(15);

fn ffmpeg_program() -> PathBuf {
    #[cfg(test)]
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

fn prepare_keyframe_extract(
    data_dir: &Path,
    dir: &Path,
    att: &StoredAttachment,
) -> Result<Vec<StoredAttachment>, Option<PathBuf>> {
    if let Some(existing) = read_cached_keyframes(data_dir, dir, &att.name)
        && !existing.is_empty()
    {
        return Ok(existing);
    }
    let Some(src) = resolve_blob_path(data_dir, att) else {
        return Err(None);
    };
    if std::fs::create_dir_all(dir).is_err() {
        return Err(None);
    }
    Err(Some(src))
}

pub(super) async fn extract_video_keyframes_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    ffmpeg_sem: &Semaphore,
) -> Vec<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let src_path = match prepare_keyframe_extract(data_dir, &dir, att) {
        Ok(existing) => return existing,
        Err(Some(src)) => src,
        Err(None) => return Vec::new(),
    };
    let mut cmd = no_window_command(ffmpeg_program());
    cmd.args(["-hide_banner", "-loglevel", "error", "-y", "-i"])
        .arg(&src_path)
        .args([
            "-vf",
            "fps=1/5,scale='min(768,iw)':-2",
            "-frames:v",
            &MAX_VIDEO_KEYFRAMES.to_string(),
            "-q:v",
            "4",
        ])
        .arg(dir.join("frame_%02d.jpg"))
        .current_dir(&dir);
    let Ok(permit) = ffmpeg_sem.acquire().await else {
        return Vec::new();
    };
    let run = run_bounded(cmd, FFMPEG_TIMEOUT).await;
    drop(permit);
    if run.is_err() {
        return Vec::new();
    }
    read_cached_keyframes(data_dir, &dir, &att.name).unwrap_or_default()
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
    paths.sort();
    let (mut out, mut total) = (Vec::new(), 0_u64);
    for (idx, path) in paths.into_iter().take(MAX_VIDEO_KEYFRAMES).enumerate() {
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 {
            continue;
        }
        if total.saturating_add(meta.len()) > MAX_TOTAL_KEYFRAME_BYTES {
            break;
        }
        let (Ok(rel), Ok(bytes)) = (path.strip_prefix(data_dir), std::fs::read(&path)) else {
            continue;
        };
        let hash = blake3::hash(&bytes).to_hex().to_string();
        total = total.saturating_add(meta.len());
        out.push(StoredAttachment {
            id: format!("kf_{idx}_{}", hash.get(..8).unwrap_or(&hash)),
            name: format!("{video_name}_frame_{:02}.jpg", idx + 1),
            mime_type: "image/jpeg".to_owned(),
            blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
            size_bytes: meta.len(),
            blake3_hex: hash,
        });
    }
    Some(out)
}

fn prepare_audio_extract(
    data_dir: &Path,
    dir: &Path,
    audio_path: &Path,
    att: &StoredAttachment,
) -> Result<PathBuf, bool> {
    if std::fs::metadata(audio_path).is_ok_and(|m| m.is_file()) {
        return Err(true);
    }
    let Some(src) = resolve_blob_path(data_dir, att) else {
        return Err(false);
    };
    if std::fs::create_dir_all(dir).is_err() {
        return Err(false);
    }
    Ok(src)
}

fn load_extracted_audio(
    data_dir: &Path,
    audio_path: &Path,
    video_name: &str,
) -> Option<StoredAttachment> {
    let meta = match std::fs::metadata(audio_path) {
        Ok(m) if m.is_file() && m.len() > 0 => m,
        _ => return None,
    };
    let (Ok(rel), Ok(bytes)) = (audio_path.strip_prefix(data_dir), std::fs::read(audio_path))
    else {
        return None;
    };
    let hash = blake3::hash(&bytes).to_hex().to_string();
    Some(StoredAttachment {
        id: format!("va_{}", hash.get(..8).unwrap_or(&hash)),
        name: format!("{video_name}.mp3"),
        mime_type: "audio/mpeg".to_owned(),
        blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
        size_bytes: meta.len(),
        blake3_hex: hash,
    })
}

pub(super) async fn extract_video_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    ffmpeg_sem: &Semaphore,
) -> Option<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let audio_path = dir.join("track.mp3");
    match prepare_audio_extract(data_dir, &dir, &audio_path, att) {
        Ok(src_path) => {
            let mut cmd = no_window_command(ffmpeg_program());
            cmd.args(["-hide_banner", "-loglevel", "error", "-y", "-i"])
                .arg(&src_path)
                .args([
                    "-vn", "-ac", "1", "-ar", "16000", "-b:a", "48k", "-fs", "8388608",
                ])
                .arg(&audio_path)
                .current_dir(&dir);
            let Ok(permit) = ffmpeg_sem.acquire().await else {
                return None;
            };
            let run = run_bounded(cmd, FFMPEG_TIMEOUT).await;
            drop(permit);
            if run.is_err() {
                return None;
            }
        }
        Err(true) => {}
        Err(false) => return None,
    }
    load_extracted_audio(data_dir, &audio_path, &att.name)
}

#[cfg(test)]
pub(crate) use test_hook::override_ffmpeg_for_test;

#[cfg(test)]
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
