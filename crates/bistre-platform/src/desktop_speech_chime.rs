//! Linux desktop speech synthesis, Do Not Disturb probing, and short WAV chime playback.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use bistre_crypto::fs_confinement::{random_hex, unlink_confined_file};
use bistre_protocol::{BistreResult, DiagnosticKey, lock_or_recover};

use super::desktop_helpers::{first_on_path, helper_err, owned, run_helper};
use crate::path_policy::write_private_chime_wav;
use crate::process_util::{
    ChildContainment, ContainedChild, desktop_host_command, find_on_path, spawn_contained,
};
use bistre_runtime::errors::err_internal as internal_err;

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

static ACTIVE_SPEECH_CANCEL: Mutex<Option<ActiveSpeech>> = Mutex::new(None);

fn clip_speech(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control() || *c == '\n' || *c == '\t')
        .take(MAX_SPEAK_CHARS)
        .collect::<String>()
        .trim()
        .to_owned()
}

fn normalize_tts_locale(raw: Option<&str>) -> Option<String> {
    let base = raw?.trim().split(['.', '@']).next()?.replace('_', "-");
    let valid = (1..=16).contains(&base.len())
        && !["C", "POSIX"].iter().any(|p| base.eq_ignore_ascii_case(p))
        && base.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
        && base.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
    valid.then(|| base.to_ascii_lowercase())
}

fn env_tts_locale() -> Option<String> {
    ["BISTRE_LOCALE", "LC_MESSAGES", "LANG"]
        .into_iter()
        .find_map(|k| normalize_tts_locale(std::env::var_os(k)?.to_str()))
}

/// Linux speech synthesizers tried in order, passing a sanitized locale flag when known;
/// `--` ends options so text starting with `-` is spoken rather than parsed as a flag.
#[must_use]
pub fn speak_commands(text: &str, locale: Option<&str>) -> [(&'static str, Vec<String>); 3] {
    let s = clip_speech(text);
    if let Some(l) = normalize_tts_locale(locale) {
        return [
            ("spd-say", owned(&["--wait", "-l", &l, "--", &s])),
            ("espeak-ng", owned(&["-v", &l, "--", &s])),
            ("espeak", owned(&["-v", &l, "--", &s])),
        ];
    }
    [
        ("spd-say", owned(&["--wait", "--", &s])),
        ("espeak-ng", owned(&["--", &s])),
        ("espeak", owned(&["--", &s])),
    ]
}

/// Command used to cancel active `speech-dispatcher` playback on Linux (`spd-say --cancel`).
#[must_use]
pub fn stop_speech_command() -> (&'static str, Vec<String>) {
    ("spd-say", owned(&["--cancel"]))
}

async fn cancel_spd_say() {
    let (program, args) = stop_speech_command();
    if let Err(err) = run_helper(program, &args, SPD_CANCEL_TIMEOUT).await {
        tracing::debug!(key = err.key.as_key(), "spd-say --cancel failed");
    }
}

async fn abort_speech(
    program: &'static str,
    guard: &ChildContainment,
    child: &mut ContainedChild,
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
    let active = lock_or_recover(&ACTIVE_SPEECH_CANCEL, "speech_cancel").take();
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
        bistre_runtime::task_spawn::spawn_on_erased(&rt, cancel_spd_say());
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
    let locale = env_tts_locale();
    let Some((program, args)) = first_on_path(speak_commands(&spoken, locale.as_deref())) else {
        tracing::info!("no linux speech synthesizer (spd-say, espeak-ng, espeak) on PATH");
        return Ok(false);
    };
    let (cancel, cancel_rx) = tokio::sync::oneshot::channel();
    let previous = lock_or_recover(&ACTIVE_SPEECH_CANCEL, "speech_cancel")
        .replace(ActiveSpeech { cancel, program });
    if let Some(prev) = previous
        && prev.cancel.send(()).is_err()
    {
        tracing::debug!("prior linux speech process already finished");
    }
    let mut cmd = desktop_host_command(program);
    cmd.args(&args);
    let (mut child, guard) =
        spawn_contained(&mut cmd).map_err(|e| internal_err(format!("speech_spawn_failed:{e}")))?;
    let finished = tokio::select! {
        res = child.wait() => res
            .map(|status| status.success())
            .map_err(|e| internal_err(format!("speech_wait_failed:{e}"))),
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
/// Fast ceiling for querying Linux Do Not Disturb / quiet-mode desktop state.
pub const QUIET_CHECK_TIMEOUT: Duration = Duration::from_secs(1);

/// Parses stdout from Linux Do Not Disturb status tools (`gsettings` or `dunstctl`).
#[must_use]
pub fn parse_linux_quiet_output(tool: &str, stdout: &str) -> bool {
    let trimmed = stdout.trim();
    match tool {
        "gsettings" => trimmed.eq_ignore_ascii_case("false"),
        "dunstctl" => trimmed.eq_ignore_ascii_case("true"),
        _ => false,
    }
}

/// Checks whether the Linux desktop is currently in Do Not Disturb mode (GNOME `gsettings`
/// `show-banners == false` or `dunstctl is-paused == true`). Returns `false` if no supported
/// notification daemon query tool is installed or reachable.
pub async fn is_system_quiet() -> bool {
    let probes: [(&str, Vec<String>); 2] = [
        (
            "gsettings",
            owned(&["get", "org.gnome.desktop.notifications", "show-banners"]),
        ),
        ("dunstctl", owned(&["is-paused"])),
    ];
    for (tool, args) in probes {
        if find_on_path(tool).is_none() {
            continue;
        }
        if let Ok(out) = run_helper(tool, &args, QUIET_CHECK_TIMEOUT).await
            && out.status.success()
            && let Ok(stdout) = std::str::from_utf8(&out.stdout)
            && parse_linux_quiet_output(tool, stdout)
        {
            return true;
        }
    }
    false
}

/// Linux short-clip WAV players tried in order (`PipeWire`, `PulseAudio`, ALSA).
#[must_use]
pub fn wav_player_commands(path: &Path) -> [(&'static str, Vec<String>); 3] {
    wav_player_commands_for(path, true)
}

/// Linux short-clip WAV players ordered for the active audio server.
/// Prefers `pw-play` when a `PipeWire` socket exists; otherwise tries `paplay` first.
#[must_use]
pub fn wav_player_commands_for(
    path: &Path,
    has_pipewire_socket: bool,
) -> [(&'static str, Vec<String>); 3] {
    let p = path.to_string_lossy();
    let pw = ("pw-play", owned(&[&p]));
    let pa = ("paplay", owned(&[&p]));
    let alsa = ("aplay", owned(&["-q", &p]));
    if has_pipewire_socket {
        [pw, pa, alsa]
    } else {
        [pa, pw, alsa]
    }
}

fn has_pipewire_socket() -> bool {
    std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .is_some_and(|dir| std::fs::metadata(PathBuf::from(dir).join("pipewire-0")).is_ok())
}

/// Formats a compact, single-line diagnostic for a failed Linux WAV player invocation.
#[must_use]
pub fn format_wav_player_failure(program: &str, exit_code: Option<i32>, stderr: &[u8]) -> String {
    let status = match exit_code {
        Some(code) => format!("exit {code}"),
        None => "terminated by signal".to_owned(),
    };
    let stderr_text: String = String::from_utf8_lossy(stderr)
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    let trimmed = stderr_text.split_whitespace().collect::<Vec<_>>().join(" ");
    if trimmed.is_empty() {
        format!("{program} ({status})")
    } else {
        let short: String = trimmed.chars().take(120).collect();
        format!("{program} ({status}): {short}")
    }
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

/// Plays a short RIFF/WAVE clip on Linux, trying each installed player (`pw-play`, `paplay`,
/// `aplay`) until one succeeds, and removing its temp file afterward.
pub async fn play_wav_bytes(wav: &[u8]) -> BistreResult<bool> {
    if wav.len() < 44
        || wav.len() > MAX_SOUND_CLIP_BYTES
        || wav.get(..4) != Some(b"RIFF".as_slice())
        || wav.get(8..12) != Some(b"WAVE".as_slice())
    {
        return Err(helper_err(DiagnosticKey::InvalidInput, "invalid_wav_clip"));
    }
    let Some(base_dir) = private_runtime_dir() else {
        return Err(internal_err(
            "linux_wav_no_runtime_dir: XDG_RUNTIME_DIR and HOME are unset",
        ));
    };
    let nonce = random_hex(16).map_err(|_| internal_err("chime_rng"))?;
    let file_name = format!("bistre_chime_{nonce}.wav");
    let tmp_path = base_dir.join(&file_name);
    let players: Vec<(&'static str, Vec<String>)> =
        wav_player_commands_for(&tmp_path, has_pipewire_socket())
            .into_iter()
            .filter(|(p, _)| find_on_path(p).is_some())
            .collect();
    if players.is_empty() {
        return Err(internal_err(
            "linux_wav_no_player: no pw-play, paplay, or aplay found on PATH",
        ));
    }
    let (dir, name, data) = (base_dir.clone(), file_name.clone(), wav.to_vec());
    bistre_runtime::blocking::blocking(move || write_private_chime_wav(&dir, &name, &data)).await?;
    let mut played = false;
    let mut failures = Vec::new();
    for (program, args) in players {
        match run_helper(program, &args, SOUND_PLAY_TIMEOUT).await {
            Ok(out) if out.status.success() => {
                played = true;
                break;
            }
            Ok(out) => {
                failures.push(format_wav_player_failure(
                    program,
                    out.status.code(),
                    &out.stderr,
                ));
            }
            Err(err) => failures.push(format!("{program} ({})", err.key.as_key())),
        }
    }
    if let Err(err) = bistre_runtime::blocking::blocking(move || {
        unlink_confined_file(&base_dir, Path::new(&file_name))
            .map_err(|_| helper_err(DiagnosticKey::StorageIoError, "chime_cleanup"))
    })
    .await
    {
        tracing::debug!(
            key = err.key.as_key(),
            "failed to remove temporary chime wav"
        );
    }
    if played {
        return Ok(true);
    }
    Err(internal_err(format!(
        "linux_wav_play_failed: {}",
        failures.join("; ")
    )))
}
