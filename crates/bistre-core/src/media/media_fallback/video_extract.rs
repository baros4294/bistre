//! Bounded `ffmpeg` keyframe and audio track extraction for `media_fallback.rs`.

use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::time::Duration;

use bistre_protocol::StoredAttachment;
use tokio::sync::Semaphore;

use crate::attachments::resolve_blob_path;
#[cfg(feature = "desktop-host")]
use crate::process_util::{no_window_command, run_bounded};

const MAX_VIDEO_KEYFRAMES: usize = 6;
const MAX_TOTAL_KEYFRAME_BYTES: u64 = 2 * 1024 * 1024;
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

fn build_cached_attachment(
    data_dir: &Path,
    path: &Path,
    id_prefix: &str,
    name: String,
    mime_type: &str,
) -> Option<StoredAttachment> {
    let meta = match std::fs::metadata(path) {
        Ok(m) if m.is_file() && m.len() > 0 => m,
        _ => return None,
    };
    let (Ok(rel), Ok(bytes)) = (path.strip_prefix(data_dir), std::fs::read(path)) else {
        return None;
    };
    let hash = blake3::hash(&bytes).to_hex().to_string();
    Some(StoredAttachment {
        id: format!("{id_prefix}{}", hash.get(..8).unwrap_or(&hash)),
        name,
        mime_type: mime_type.to_owned(),
        blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
        size_bytes: meta.len(),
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
