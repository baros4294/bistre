//! Linux desktop helpers: the folder picker (`zenity` / `kdialog`), notifications
//! (`notify-send`), files and pictures on the clipboard (`wl-paste` / `xclip`), and opening a
//! folder, a file, or a web page (`xdg-open`). Each runs through the same containment as
//! every other child (`no_window_command` + `run_bounded`: process group, parent-death signal,
//! whole-tree kill on timeout), with arguments built here so text from a chat is never read as
//! an option.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use bistre_crypto::fs_confinement::{random_hex, unlink_confined_file};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};

use crate::platform::path_policy::{checked_open_file_path, write_private_chime_wav};
use crate::process_util::{
    ChildContainment, desktop_host_command, find_on_path, run_bounded, spawn_contained,
};

fn helper_err(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

fn owned(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| (*a).to_owned()).collect()
}

/// The folder picker waits for the user, but never forever.
pub const PICKER_TIMEOUT: Duration = Duration::from_secs(600);
/// Notifications and `xdg-open` hand off to a desktop service and return at once.
pub const HANDOFF_TIMEOUT: Duration = Duration::from_secs(15);
/// Longest notification title or body passed on (in characters).
pub const MAX_NOTIFICATION_CHARS: usize = 512;

/// The folder pickers tried in order, with their arguments.
#[must_use]
pub fn folder_picker_commands(title: &str) -> [(&'static str, Vec<String>); 2] {
    let title = clip(title);
    let z_title = format!("--title={title}");
    [
        (
            "zenity",
            owned(&["--file-selection", "--directory", &z_title]),
        ),
        (
            "kdialog",
            owned(&["--title", &title, "--getexistingdirectory", "."]),
        ),
    ]
}

/// `notify-send` arguments; `--` ends the options, so a title or body that starts with `-` is
/// shown as text. When `play_sound` is false, `suppress-sound:true` silences the daemon's
/// default chime so Bistre's own calm chime plays cleanly without overlap.
#[must_use]
pub fn notification_args(title: &str, body: &str, play_sound: bool) -> Vec<String> {
    let hint = if play_sound {
        "string:sound-name:message-new-instant"
    } else {
        "boolean:suppress-sound:true"
    };
    let (t, b) = (clip(title), clip(body));
    owned(&["--app-name=Bistre", "--hint", hint, "--", &t, &b])
}

fn clip(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(MAX_NOTIFICATION_CHARS)
        .collect()
}

/// Asks the desktop for a folder. `Ok(None)` when the user cancels or no picker is installed
/// (the caller then offers to type the path).
pub async fn pick_folder(title: &str) -> BistreResult<Option<String>> {
    for (program, args) in folder_picker_commands(title) {
        if find_on_path(program).is_none() {
            continue;
        }
        let mut cmd = desktop_host_command(program);
        cmd.args(&args);
        let out = run_bounded(cmd, PICKER_TIMEOUT).await?;
        if !out.status.success() {
            return Ok(None);
        }
        let chosen = String::from_utf8(out.stdout)
            .map_err(|_| helper_err(DiagnosticKey::InvalidInput, "picked_path_not_utf8"))?;
        let chosen = chosen.trim_end_matches(['\r', '\n']);
        return Ok((!chosen.is_empty()).then(|| chosen.to_owned()));
    }
    tracing::info!("no folder picker (zenity or kdialog) on PATH");
    Ok(None)
}

/// Shows a desktop notification through `notify-send`.
pub async fn notify(title: &str, body: &str, play_sound: bool) -> BistreResult<()> {
    let mut cmd = desktop_host_command("notify-send");
    cmd.args(notification_args(title, body, play_sound));
    finished_ok(
        &run_bounded(cmd, HANDOFF_TIMEOUT).await?,
        "notify_send_failed",
    )
}

async fn run_xdg_open(arg: impl AsRef<std::ffi::OsStr>) -> BistreResult<()> {
    let mut cmd = desktop_host_command("xdg-open");
    cmd.arg(arg);
    finished_ok(&run_bounded(cmd, HANDOFF_TIMEOUT).await?, "xdg_open_failed")
}

/// Opens an existing local folder in the file manager through `xdg-open`.
pub async fn open_folder(path: &str) -> BistreResult<()> {
    let dir = Path::new(path);
    if !dir.is_absolute() || !std::fs::metadata(dir).is_ok_and(|m| m.is_dir()) {
        return Err(helper_err(
            DiagnosticKey::InvalidInput,
            "open_folder_not_a_directory",
        ));
    }
    run_xdg_open(dir).await
}

/// Opens an existing local file in its default app through `xdg-open`; executables, scripts,
/// shortcuts, and network paths are refused (`process_util::is_blocked_open_path`).
pub async fn open_file(path: &str) -> BistreResult<()> {
    run_xdg_open(checked_open_file_path(path)?).await
}

/// Opens a web page in the default browser through `xdg-open`.
pub async fn open_web_link(url: &str) -> BistreResult<()> {
    let link = crate::process_util::validate_web_link(url)?;
    run_xdg_open(link.as_str()).await
}

fn finished_ok(out: &std::process::Output, detail: &'static str) -> BistreResult<()> {
    if out.status.success() {
        Ok(())
    } else {
        Err(helper_err(DiagnosticKey::InternalError, detail))
    }
}

/// The clipboard tool answers at once; a stuck one is killed.
pub const CLIPBOARD_TIMEOUT: Duration = Duration::from_secs(10);
/// Most copied files one paste takes.
pub const MAX_PASTED_FILES: usize = 16;

/// The files or the picture (PNG, at most `MAX_CAPTURE_BYTES`) the clipboard holds.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct ClipboardAttachments {
    pub files: Vec<String>,
    pub png: Option<Vec<u8>>,
}

/// The clipboard reader and its arguments for `mime` (`None` lists the types): `wl-paste`
/// on Wayland, else `xclip`.
#[must_use]
pub fn clipboard_command(wayland: bool, mime: Option<&str>) -> (&'static str, Vec<String>) {
    match (wayland, mime) {
        (true, None) => ("wl-paste", owned(&["--list-types"])),
        (true, Some(m)) => ("wl-paste", owned(&["--no-newline", "--type", m])),
        (false, None) => (
            "xclip",
            owned(&["-selection", "clipboard", "-o", "-t", "TARGETS"]),
        ),
        (false, Some(m)) => ("xclip", owned(&["-selection", "clipboard", "-o", "-t", m])),
    }
}

/// The local files a `text/uri-list` names (`file://` URIs, percent-decoded), at most
/// `MAX_PASTED_FILES`; other schemes, comments, and paths that are not files are skipped.
#[must_use]
pub fn uri_list_files(list: &str) -> Vec<String> {
    let mut out = Vec::new();
    for line in list.lines().map(str::trim) {
        if out.len() >= MAX_PASTED_FILES {
            break;
        }
        let Some(rest) = line.strip_prefix("file://") else {
            continue;
        };
        // `file://host/path`: only the local host (empty or `localhost`).
        let path = rest.strip_prefix("localhost").unwrap_or(rest);
        if !path.starts_with('/') {
            continue;
        }
        let Some(decoded) = percent_decode(path) else {
            continue;
        };
        if std::fs::metadata(&decoded).is_ok_and(|m| m.is_file()) {
            out.push(decoded);
        }
    }
    out
}

fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'%' {
            let hex = text.get(i + 1..i + 3)?;
            let Ok(val) = u8::from_str_radix(hex, 16) else {
                return None;
            };
            out.push(val);
            i += 3;
        } else {
            out.push(b);
            i += 1;
        }
    }
    let Ok(decoded) = String::from_utf8(out) else {
        return None;
    };
    Some(decoded)
}

/// Reads one clipboard type; `None` when the tool reports nothing of that type.
async fn read_clipboard(wayland: bool, mime: Option<&str>) -> BistreResult<Option<Vec<u8>>> {
    let (program, args) = clipboard_command(wayland, mime);
    let mut cmd = desktop_host_command(program);
    cmd.args(&args);
    let out = run_bounded(cmd, CLIPBOARD_TIMEOUT).await?;
    Ok(out.status.success().then_some(out.stdout))
}

/// What the Linux clipboard holds as files or a picture. Text stays with Flutter's own
/// clipboard; no clipboard tool installed means none (logged).
pub async fn clipboard_attachments() -> BistreResult<ClipboardAttachments> {
    let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some();
    let (program, _) = clipboard_command(wayland, None);
    if find_on_path(program).is_none() {
        tracing::info!(
            program,
            "no clipboard tool on PATH; pasted files are not read"
        );
        return Ok(ClipboardAttachments::default());
    }
    let Some(types) = read_clipboard(wayland, None).await? else {
        return Ok(ClipboardAttachments::default());
    };
    let types = String::from_utf8_lossy(&types);
    let has = |mime: &str| types.lines().any(|t| t.trim() == mime);
    if has("text/uri-list")
        && let Some(list) = read_clipboard(wayland, Some("text/uri-list")).await?
    {
        let files = uri_list_files(&String::from_utf8_lossy(&list));
        if !files.is_empty() {
            return Ok(ClipboardAttachments { files, png: None });
        }
    }
    if has("image/png") {
        let png = read_clipboard(wayland, Some("image/png"))
            .await?
            .filter(|b| !b.is_empty());
        return Ok(ClipboardAttachments {
            files: Vec::new(),
            png,
        });
    }
    Ok(ClipboardAttachments::default())
}

/// Longest reply read aloud by a Linux speech synthesizer (in characters).
pub const MAX_SPEAK_CHARS: usize = 4_000;
/// Hard ceiling on one read-aloud invocation so a hung synthesizer is always reaped.
pub const SPEAK_TIMEOUT: Duration = Duration::from_mins(15);

/// Hard ceiling on `spd-say --cancel` handoff.
const SPD_CANCEL_TIMEOUT: Duration = Duration::from_secs(3);

struct ActiveSpeech {
    cancel: tokio::sync::oneshot::Sender<()>,
    program: &'static str,
}

static ACTIVE_SPEECH_CANCEL: OnceLock<Mutex<Option<ActiveSpeech>>> = OnceLock::new();

fn speech_cancel_slot() -> &'static Mutex<Option<ActiveSpeech>> {
    ACTIVE_SPEECH_CANCEL.get_or_init(|| Mutex::new(None))
}

fn clip_speech(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || *c == '\n' || *c == '\t')
        .take(MAX_SPEAK_CHARS)
        .collect::<String>()
        .trim()
        .to_owned()
}

/// Linux speech synthesizers tried in order; `--` ends options so text starting with `-` is
/// spoken rather than parsed as a flag.
#[must_use]
pub fn speak_commands(text: &str) -> [(&'static str, Vec<String>); 3] {
    let spoken = clip_speech(text);
    [
        ("spd-say", owned(&["--wait", "--", &spoken])),
        ("espeak-ng", owned(&["--", &spoken])),
        ("espeak", owned(&["--", &spoken])),
    ]
}

/// Command used to cancel active `speech-dispatcher` playback on Linux (`spd-say --cancel`).
#[must_use]
pub fn stop_speech_command() -> (&'static str, Vec<String>) {
    ("spd-say", owned(&["--cancel"]))
}

async fn cancel_spd_say() {
    let (program, args) = stop_speech_command();
    let mut cmd = desktop_host_command(program);
    cmd.args(&args);
    if let Err(err) = run_bounded(cmd, SPD_CANCEL_TIMEOUT).await {
        tracing::debug!(key = err.key.as_key(), "spd-say --cancel failed");
    }
}

async fn abort_speech(
    program: &'static str,
    guard: &ChildContainment,
    child: &mut tokio::process::Child,
    context: &'static str,
) {
    if !guard.kill_tree()
        && let Err(err) = child.start_kill()
    {
        tracing::debug!(error = %err, context, "speech child kill after exit");
    }
    if program == "spd-say" {
        cancel_spd_say().await;
    }
}

/// Stops any active Linux read-aloud process immediately (sending `spd-say --cancel` when
/// `speech-dispatcher` is active so daemon-queued speech stops immediately).
pub fn stop_speaking() {
    let active = lock_or_recover(speech_cancel_slot(), "speech_cancel").take();
    let need_cancel = match active {
        Some(speech) => {
            if speech.cancel.send(()).is_err() {
                tracing::debug!("linux speech process had already ended before cancel");
            }
            speech.program == "spd-say"
        }
        None => cfg!(target_os = "linux") && find_on_path("spd-say").is_some(),
    };
    if need_cancel && let Ok(rt) = tokio::runtime::Handle::try_current() {
        rt.spawn(cancel_spd_say());
    }
}

/// Speaks `text` on Linux using the first installed synthesizer (`spd-say`, `espeak-ng`, `espeak`),
/// contained with whole-tree kill and `spd-say --cancel` on stop or timeout.
pub async fn speak_text_aloud(text: &str) -> BistreResult<bool> {
    let spoken = clip_speech(text);
    if spoken.is_empty() {
        return Ok(true);
    }
    stop_speaking();
    let Some((program, args)) = speak_commands(&spoken)
        .into_iter()
        .find(|(prog, _)| find_on_path(prog).is_some())
    else {
        tracing::info!("no linux speech synthesizer (spd-say, espeak-ng, espeak) on PATH");
        return Ok(false);
    };
    let (cancel_tx, cancel_rx) = tokio::sync::oneshot::channel();
    let previous = lock_or_recover(speech_cancel_slot(), "speech_cancel").replace(ActiveSpeech {
        cancel: cancel_tx,
        program,
    });
    if let Some(prev) = previous
        && prev.cancel.send(()).is_err()
    {
        tracing::debug!("prior linux speech process already finished");
    }
    let mut cmd = desktop_host_command(program);
    cmd.args(&args);
    let (mut child, guard) = spawn_contained(&mut cmd).map_err(|err| {
        helper_err(
            DiagnosticKey::InternalError,
            format!("speech_spawn_failed:{err}"),
        )
    })?;
    let finished = tokio::select! {
        res = child.wait() => res
            .map(|status| status.success())
            .map_err(|err| {
                helper_err(DiagnosticKey::InternalError, format!("speech_wait_failed:{err}"))
            }),
        res = cancel_rx => {
            if res.is_err() {
                tracing::debug!("speech cancel channel closed");
            }
            abort_speech(program, &guard, &mut child, "cancel").await;
            Ok(true)
        }
        () = tokio::time::sleep(SPEAK_TIMEOUT) => {
            abort_speech(program, &guard, &mut child, "timeout").await;
            Ok(false)
        }
    };
    drop(guard);
    finished
}

/// Maximum WAV clip size played by the Linux notification sound helper (in bytes).
pub const MAX_SOUND_CLIP_BYTES: usize = 1024 * 1024;
/// Hard ceiling on one short WAV notification chime playback.
pub const SOUND_PLAY_TIMEOUT: Duration = Duration::from_secs(5);

/// Linux short-clip WAV players tried in order (`PipeWire`, `PulseAudio`, ALSA).
#[must_use]
pub fn wav_player_commands(path: &Path) -> [(&'static str, Vec<String>); 3] {
    let p = path.to_string_lossy();
    [
        ("pw-play", owned(&[&p])),
        ("paplay", owned(&[&p])),
        ("aplay", owned(&["-q", &p])),
    ]
}

fn private_runtime_dir() -> Option<PathBuf> {
    let env_dir = |k: &str| {
        std::env::var_os(k)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    env_dir("XDG_RUNTIME_DIR")
        .or_else(|| env_dir("XDG_CACHE_HOME"))
        .map(|d| d.join("bistre"))
        .or_else(|| env_dir("HOME").map(|h| h.join(".cache/bistre")))
}

/// Plays a short RIFF/WAVE clip on Linux through the first installed player (`pw-play`, `paplay`,
/// or `aplay`), cleaning up its temp file afterward. Returns `Ok(false)` when no player is on `PATH`.
pub async fn play_wav_bytes(wav: &[u8]) -> BistreResult<bool> {
    if wav.len() < 44
        || wav.len() > MAX_SOUND_CLIP_BYTES
        || wav.get(..4) != Some(b"RIFF".as_slice())
        || wav.get(8..12) != Some(b"WAVE".as_slice())
    {
        return Err(helper_err(DiagnosticKey::InvalidInput, "invalid_wav_clip"));
    }
    let Some(base_dir) = private_runtime_dir() else {
        tracing::info!("no private user runtime/cache dir for chime wav");
        return Ok(false);
    };
    let nonce =
        random_hex(16).map_err(|_| helper_err(DiagnosticKey::InternalError, "chime_rng"))?;
    let file_name = format!("bistre_chime_{nonce}.wav");
    let tmp_path = base_dir.join(&file_name);
    let Some((program, args)) = wav_player_commands(&tmp_path)
        .into_iter()
        .find(|(prog, _)| find_on_path(prog).is_some())
    else {
        tracing::info!("no linux wav player (pw-play, paplay, aplay) on PATH");
        return Ok(false);
    };
    let (dir_for_write, name_for_write, wav_owned) =
        (base_dir.clone(), file_name.clone(), wav.to_vec());
    crate::off_worker::blocking(move || {
        write_private_chime_wav(&dir_for_write, &name_for_write, &wav_owned)
    })
    .await?;
    let mut cmd = desktop_host_command(program);
    cmd.args(&args);
    let run_result = run_bounded(cmd, SOUND_PLAY_TIMEOUT).await;
    let cleanup = crate::off_worker::blocking(move || {
        unlink_confined_file(&base_dir, Path::new(&file_name))
            .map_err(|_| helper_err(DiagnosticKey::StorageIoError, "chime_cleanup"))
    })
    .await;
    if let Err(err) = cleanup {
        tracing::debug!(
            key = err.key.as_key(),
            "failed to remove temporary chime wav"
        );
    }
    Ok(run_result?.status.success())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_uri_list_gives_its_local_files_only() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let file = dir.path().join("a b.png");
        bistre_protocol::atomic_write_bytes(&file, b"x")?;
        let uri = format!("file://{}", file.to_string_lossy().replace(' ', "%20"));
        let list =
            format!("# comment\n{uri}\nhttps://example.com/x.png\nfile://other-host/etc/passwd\n");
        let files = uri_list_files(&list);
        if cfg!(windows) {
            // Windows paths are not `/`-rooted, so no Linux URI resolves there.
            assert_eq!(files, Vec::<String>::new());
        } else {
            assert_eq!(files, [file.to_string_lossy().into_owned()]);
        }
        assert_eq!(
            uri_list_files("file:///no/such/bistre/file"),
            Vec::<String>::new()
        );
        Ok(())
    }

    #[test]
    fn the_clipboard_type_is_one_argument() {
        let (wl, args) = clipboard_command(true, Some("image/png"));
        assert_eq!(wl, "wl-paste");
        assert_eq!(args.last().map(String::as_str), Some("image/png"));
        let (x, targets) = clipboard_command(false, None);
        assert_eq!(x, "xclip");
        assert_eq!(targets.last().map(String::as_str), Some("TARGETS"));
    }

    #[test]
    fn only_a_plain_local_file_is_handed_to_the_default_app()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let note = dir.path().join("note.txt");
        let script = dir.path().join("run.sh");
        for f in [&note, &script] {
            bistre_protocol::atomic_write_bytes(f, b"x")?;
        }
        let text = |p: &Path| p.to_string_lossy().into_owned();
        assert!(checked_open_file_path(&text(&note)).is_ok());
        for refused in [
            text(&script),
            text(dir.path()),
            "note.txt".to_owned(),
            r"\\server\share\note.txt".to_owned(),
        ] {
            assert!(checked_open_file_path(&refused).is_err(), "{refused}");
        }
        Ok(())
    }

    #[test]
    fn notification_text_is_never_read_as_an_option() {
        let args = notification_args("--help", "-u critical\u{7}", true);
        let dashes = args.iter().position(|a| a == "--");
        assert_eq!(dashes, Some(args.len() - 3), "{args:?}");
        assert_eq!(args.get(args.len() - 2).map(String::as_str), Some("--help"));
        let last = args.last().map(String::as_str);
        assert_eq!(last, Some("-u critical"));
        assert!(args.contains(&"string:sound-name:message-new-instant".to_owned()));
        let silent = notification_args("a", "b", false);
        assert!(silent.contains(&"--hint".to_owned()));
        assert!(silent.contains(&"boolean:suppress-sound:true".to_owned()));
    }

    #[test]
    fn wav_player_commands_target_the_exact_path() {
        let [a, b, c] = wav_player_commands(Path::new("/tmp/bistre_chime.wav"));
        assert_eq!([a.0, b.0, c.0], ["pw-play", "paplay", "aplay"]);
        assert_eq!(a.1, ["/tmp/bistre_chime.wav"]);
        assert_eq!(c.1, ["-q", "/tmp/bistre_chime.wav"]);
    }

    #[tokio::test]
    async fn play_wav_bytes_rejects_malformed_or_oversized_clips() {
        assert!(play_wav_bytes(b"not a wav").await.is_err());
        let huge = vec![0u8; MAX_SOUND_CLIP_BYTES + 1];
        assert!(play_wav_bytes(&huge).await.is_err());
    }

    #[test]
    fn long_text_is_cut_by_characters() {
        let body = "é".repeat(MAX_NOTIFICATION_CHARS + 50);
        let args = notification_args("t", &body, false);
        let n = args.last().map(|b| b.chars().count());
        assert_eq!(n, Some(MAX_NOTIFICATION_CHARS));
    }

    #[test]
    fn picker_titles_stay_one_argument() {
        let [(zenity, z), (kdialog, k)] = folder_picker_commands("Choose --directory");
        assert_eq!((zenity, kdialog), ("zenity", "kdialog"));
        let z_last = z.last().map(String::as_str);
        assert_eq!(z_last, Some("--title=Choose --directory"));
        assert_eq!(k.get(1).map(String::as_str), Some("Choose --directory"));
    }

    #[test]
    fn speak_commands_end_options_before_text() {
        let [a, b, c] = speak_commands("--rate=99 hello\u{7}");
        assert_eq!([a.0, b.0, c.0], ["spd-say", "espeak-ng", "espeak"]);
        assert_eq!(a.1, ["--wait", "--", "--rate=99 hello"]);
        assert_eq!(b.1, ["--", "--rate=99 hello"]);
        assert_eq!(c.1, ["--", "--rate=99 hello"]);
        let (stop_prog, stop_args) = stop_speech_command();
        assert_eq!(stop_prog, "spd-say");
        assert_eq!(stop_args, ["--cancel"]);
    }

    #[tokio::test]
    async fn only_an_existing_absolute_folder_opens() {
        for bad in ["relative/dir", "/definitely/not/a/bistre/dir"] {
            let key = open_folder(bad).await.err().map(|e| e.key);
            assert_eq!(key, Some(DiagnosticKey::InvalidInput), "{bad}");
        }
    }
}
