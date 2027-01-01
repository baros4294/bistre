//! Linux desktop helpers: the folder picker (`zenity` / `kdialog`), notifications
//! (`notify-send`), files and pictures on the clipboard (`wl-paste` / `xclip`), and opening a
//! folder, a file, or a web page (`xdg-open`). Each runs through the same containment as
//! every other child (`no_window_command` + `run_bounded`: process group, parent-death signal,
//! whole-tree kill on timeout), with arguments built here so text from a chat is never read as
//! an option.

use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

pub use super::desktop_speech_chime::{
    MAX_SOUND_CLIP_BYTES, MAX_SPEAK_CHARS, QUIET_CHECK_TIMEOUT, SOUND_PLAY_TIMEOUT, SPEAK_TIMEOUT,
    format_wav_player_failure, is_system_quiet, parse_linux_quiet_output, play_wav_bytes,
    speak_commands, speak_text_aloud, stop_speaking, stop_speech_command, wav_player_commands,
    wav_player_commands_for,
};
use crate::path_policy::checked_open_file_path;
use crate::process_util::{desktop_host_command, find_on_path, run_bounded};
use bistre_runtime::errors::err_internal as internal_err;

pub(super) fn helper_err(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

pub(super) fn owned(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| (*a).to_owned()).collect()
}

pub(super) async fn run_helper(
    program: &str,
    args: &[String],
    timeout: Duration,
) -> BistreResult<std::process::Output> {
    let mut cmd = desktop_host_command(program);
    cmd.args(args);
    run_bounded(cmd, timeout).await
}

/// The folder picker waits for the user, but never forever.
pub const PICKER_TIMEOUT: Duration = Duration::from_mins(10);
/// Notifications and `xdg-open` hand off to a desktop service and return at once.
pub const HANDOFF_TIMEOUT: Duration = Duration::from_secs(15);
/// Longest notification title or body passed on (in characters).
pub const MAX_NOTIFICATION_CHARS: usize = 512;

/// The folder pickers tried in order, with their arguments.
#[must_use]
pub fn folder_picker_commands(title: &str) -> [(&'static str, Vec<String>); 2] {
    let title = clip(title);
    let z_title = format!("--title={title}");
    let z = owned(&["--file-selection", "--directory", &z_title]);
    let k = owned(&["--title", &title, "--getexistingdirectory", "."]);
    [("zenity", z), ("kdialog", k)]
}

/// `notify-send` arguments; `--` ends the options, so a title or body that starts with `-` is
/// shown as text. When `play_sound` is false, `suppress-sound:true` silences the daemon's
/// default chime so Bistre's own calm chime plays cleanly without overlap.
#[must_use]
pub fn notification_args(title: &str, body: &str, play_sound: bool, urgency: &str) -> Vec<String> {
    let urg = if urgency == "critical" {
        "--urgency=critical"
    } else {
        "--urgency=normal"
    };
    let hint = if play_sound {
        "string:sound-name:message-new-instant"
    } else {
        "boolean:suppress-sound:true"
    };
    let (t, b) = (clip(title), clip(body));
    owned(&["--app-name=Bistre", urg, "--hint", hint, "--", &t, &b])
}

fn clip(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(MAX_NOTIFICATION_CHARS)
        .collect()
}

pub(super) fn first_on_path<const N: usize>(
    cmds: [(&'static str, Vec<String>); N],
) -> Option<(&'static str, Vec<String>)> {
    cmds.into_iter().find(|(p, _)| find_on_path(p).is_some())
}

/// Asks the desktop for a folder. `Ok(None)` when the user cancels or no picker is installed
/// (the caller then offers to type the path).
pub async fn pick_folder(title: &str) -> BistreResult<Option<String>> {
    let Some((program, args)) = first_on_path(folder_picker_commands(title)) else {
        tracing::info!("no folder picker (zenity or kdialog) on PATH");
        return Ok(None);
    };
    let out = run_helper(program, &args, PICKER_TIMEOUT).await?;
    if !out.status.success() {
        return Ok(None);
    }
    let chosen = String::from_utf8(out.stdout)
        .map_err(|_| helper_err(DiagnosticKey::InvalidInput, "picked_path_not_utf8"))?;
    let chosen = chosen.trim_end_matches(['\r', '\n']);
    Ok((!chosen.is_empty()).then(|| chosen.to_owned()))
}

/// Shows a desktop notification through `notify-send`.
pub async fn notify(title: &str, body: &str, play_sound: bool, urgency: &str) -> BistreResult<()> {
    let args = notification_args(title, body, play_sound, urgency);
    let out = run_helper("notify-send", &args, HANDOFF_TIMEOUT).await?;
    finished_ok(&out, "notify_send_failed")
}

async fn run_xdg_open(arg: impl AsRef<std::ffi::OsStr>) -> BistreResult<()> {
    let mut cmd = desktop_host_command("xdg-open");
    cmd.arg(arg);
    finished_ok(&run_bounded(cmd, HANDOFF_TIMEOUT).await?, "xdg_open_failed")
}

fn is_existing_dir(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_dir())
}

/// Opens an existing local folder in the file manager through `xdg-open`.
pub async fn open_folder(path: &str) -> BistreResult<()> {
    let dir = PathBuf::from(path);
    if !dir.is_absolute() {
        return Err(helper_err(
            DiagnosticKey::InvalidInput,
            "open_folder_not_a_directory",
        ));
    }
    let check_dir = dir.clone();
    if !bistre_runtime::blocking::blocking(move || Ok(is_existing_dir(&check_dir))).await? {
        return Err(helper_err(
            DiagnosticKey::InvalidInput,
            "open_folder_not_a_directory",
        ));
    }
    run_xdg_open(&dir).await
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
    out.status
        .success()
        .then_some(())
        .ok_or_else(|| internal_err(detail))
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

/// Supported clipboard image MIME types in preference order.
pub const CLIPBOARD_IMAGE_MIMES: [&str; 3] = ["image/png", "image/jpeg", "image/webp"];

/// The clipboard reader and its arguments for `mime` (`None` lists the types): `wl-paste`
/// on Wayland, else `xclip`.
#[must_use]
pub fn clipboard_command(wayland: bool, mime: Option<&str>) -> (&'static str, Vec<String>) {
    if wayland {
        match mime {
            None => ("wl-paste", owned(&["--list-types"])),
            Some(m) => ("wl-paste", owned(&["--no-newline", "--type", m])),
        }
    } else {
        let target = mime.unwrap_or("TARGETS");
        (
            "xclip",
            owned(&["-selection", "clipboard", "-o", "-t", target]),
        )
    }
}

/// Picks the clipboard backend (`true` = `wl-paste`, `false` = `xclip`), falling back from
/// Wayland to `XWayland` `xclip` when `wl-paste` is absent and `DISPLAY` is available.
#[must_use]
pub fn select_clipboard_backend(
    wayland: bool,
    x11: bool,
    has: impl Fn(&str) -> bool,
) -> Option<bool> {
    (wayland && has("wl-paste"))
        .then_some(true)
        .or_else(|| ((x11 || !wayland) && has("xclip")).then_some(false))
}

/// Picks the highest-priority supported image MIME from `wl-paste --list-types` / `TARGETS`.
#[must_use]
pub fn select_clipboard_image_mime(targets: &str) -> Option<&'static str> {
    CLIPBOARD_IMAGE_MIMES.into_iter().find(|&mime| {
        targets.lines().any(|line| {
            line.split(';')
                .next()
                .is_some_and(|t| t.trim().eq_ignore_ascii_case(mime))
        })
    })
}

/// The local files a `text/uri-list` names (`file://` URIs, percent-decoded), at most
/// `MAX_PASTED_FILES`; other schemes, comments, and paths that are not files are skipped.
#[must_use]
pub fn uri_list_files(list: &str) -> Vec<String> {
    list.lines()
        .filter_map(|line| {
            let rest = line.trim().strip_prefix("file://")?;
            // `file://host/path`: only the local host (empty or `localhost`).
            let path = rest.strip_prefix("localhost").unwrap_or(rest);
            let decoded = path.starts_with('/').then(|| percent_decode(path))??;
            std::fs::metadata(&decoded)
                .is_ok_and(|m| m.is_file())
                .then_some(decoded)
        })
        .take(MAX_PASTED_FILES)
        .collect()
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
    let out = run_helper(program, &args, CLIPBOARD_TIMEOUT).await?;
    Ok(out.status.success().then_some(out.stdout))
}

/// What the Linux clipboard holds as files or a picture (`png`, `jpeg`, or `webp`). Text stays
/// with Flutter's own clipboard; missing clipboard tools degrade cleanly to empty.
pub async fn clipboard_attachments() -> BistreResult<ClipboardAttachments> {
    let wl = std::env::var_os("WAYLAND_DISPLAY").is_some();
    let x11 = std::env::var_os("DISPLAY").is_some();
    let mut out = ClipboardAttachments::default();
    let Some(wayland) = select_clipboard_backend(wl, x11, |p| find_on_path(p).is_some()) else {
        tracing::info!("no clipboard tool (wl-paste or xclip) on PATH; pasted files not read");
        return Ok(out);
    };
    let Some(types) = read_clipboard(wayland, None).await? else {
        return Ok(out);
    };
    let types = String::from_utf8_lossy(&types);
    if types.lines().any(|t| t.trim() == "text/uri-list")
        && let Some(list) = read_clipboard(wayland, Some("text/uri-list")).await?
    {
        out.files = uri_list_files(&String::from_utf8_lossy(&list));
        if !out.files.is_empty() {
            return Ok(out);
        }
    }
    if let Some(mime) = select_clipboard_image_mime(&types) {
        out.png = read_clipboard(wayland, Some(mime))
            .await?
            .filter(|b| !b.is_empty());
    }
    Ok(out)
}

#[cfg(test)]
#[path = "desktop_helpers_tests.rs"]
mod tests;
