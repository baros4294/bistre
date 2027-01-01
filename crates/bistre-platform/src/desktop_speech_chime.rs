//! Linux desktop speech synthesis and Do Not Disturb probing.

use std::sync::Mutex;
use std::time::Duration;

use bistre_protocol::{BistreResult, lock_or_recover};

use super::desktop_helpers::{first_on_path, owned, run_helper};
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
