//! CLI argument parsing, exit helpers, and synthetic perf seeding for `bistre-daemon`.

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

use bistre_core::InProcessEngine;
use bistre_ipc_client::client::canonical_data_dir;
use bistre_protocol::{BistreResult, NodeRole, ThreadMode};

use crate::housekeeping::default_data_dir;

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct DaemonCli {
    pub(crate) data_dir: PathBuf,
    pub(crate) health_check: bool,
    pub(crate) active_scoped: bool,
    /// `--stop`: send an authenticated local IPC `daemon_shutdown` RPC and wait for clean exit (`D5-5`).
    pub(crate) stop: bool,
    /// `--seed-synthetic N`: seed N synthetic chats for `just perf` (temp data dirs only).
    pub(crate) seed_synthetic: u32,
    /// `--ready-fd FD`: inherited Unix pipe FD signaled once the IPC listener is bound.
    #[cfg(unix)]
    pub(crate) ready_fd: Option<i32>,
    /// `--ready-event NAME`: session-scoped Windows event signaled once the IPC listener is bound.
    #[cfg(windows)]
    pub(crate) ready_event: Option<String>,
}

impl DaemonCli {
    pub(crate) fn take_ready_notifier(
        &mut self,
    ) -> bistre_crypto::containment::DaemonReadyNotifier {
        #[cfg(unix)]
        {
            bistre_crypto::containment::DaemonReadyNotifier::from_raw_fd(self.ready_fd.take())
        }
        #[cfg(windows)]
        {
            bistre_crypto::containment::DaemonReadyNotifier::from_event_name(
                self.ready_event.take(),
            )
        }
        #[cfg(not(any(unix, windows)))]
        {
            bistre_crypto::containment::DaemonReadyNotifier::default()
        }
    }
}

const CLI_HELP: &str = " - resident background engine for Bistre\n\nUsage: bistre-daemon [OPTIONS]\n\nOptions:\n  --data-dir <PATH>       Override daemon data directory\n  --active-scoped         Exit once idle with no active runs or cron jobs\n  --health-check          Print JSON health snapshot and exit\n  --stop                  Request graceful shutdown of a running daemon\n  --seed-synthetic <N>    Seed up to 1000 synthetic chats (perf harness)\n  -V, --version           Print version and exit\n  -h, --help              Print this help and exit\n\nEnv: RUST_LOG (log filter), BISTRE_DATA_DIR / LOCALAPPDATA / XDG_DATA_HOME (default data dir)\nExample: bistre-daemon --health-check --data-dir /tmp/bistre-data";

#[expect(clippy::print_stdout, reason = "CLI help, version, and health.")]
pub(crate) fn cli_out(text: &str) -> ExitCode {
    println!("{text}");
    ExitCode::SUCCESS
}

#[expect(clippy::print_stderr, reason = "CLI argument and startup errors.")]
pub(crate) fn cli_fail(text: &str, code: u8) -> ExitCode {
    eprintln!("{text}");
    ExitCode::from(code)
}

#[derive(Debug, PartialEq, Eq)]
enum CliOutcome {
    Run(DaemonCli),
    ExitOk(String),
}

fn bad_arg(flag: &str, raw: &OsString) -> String {
    format!("invalid value '{}' for '{flag}'", raw.to_string_lossy())
}

fn parse_data_dir(val: Option<OsString>) -> Result<PathBuf, String> {
    let raw = val.ok_or("option '--data-dir' requires a path value")?;
    let b = raw.as_encoded_bytes();
    let blank =
        raw.to_str().is_some_and(|s| s.trim().is_empty()) || b.iter().all(u8::is_ascii_whitespace);
    if blank || b.first() == Some(&b'-') {
        return Err(bad_arg("--data-dir", &raw));
    }
    Ok(PathBuf::from(raw))
}

fn parse_seed_count(val: Option<OsString>) -> Result<u32, String> {
    let raw = val.ok_or("option '--seed-synthetic' requires a count")?;
    match raw.to_str().filter(|s| !s.starts_with('-')).map(str::parse) {
        Some(Ok(n)) if n > 0 => Ok(u32::min(n, 1000)),
        _ => Err(bad_arg("--seed-synthetic", &raw)),
    }
}

#[cfg(unix)]
fn parse_ready_fd(val: Option<OsString>) -> Result<i32, String> {
    let raw = val.ok_or("option '--ready-fd' requires a file descriptor")?;
    match raw.to_str().filter(|s| !s.starts_with('-')).map(str::parse) {
        Some(Ok(fd)) if fd >= 3 => Ok(fd),
        _ => Err(bad_arg("--ready-fd", &raw)),
    }
}

#[cfg(windows)]
fn parse_ready_event(val: Option<OsString>) -> Result<String, String> {
    let raw = val.ok_or("option '--ready-event' requires an event name")?;
    let Some(name) = raw.to_str() else {
        return Err(bad_arg("--ready-event", &raw));
    };
    let valid = name.starts_with("Local\\bistre-ready-")
        && name.len() <= 96
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'\\');
    if !valid {
        return Err(bad_arg("--ready-event", &raw));
    }
    Ok(name.to_owned())
}

fn parse_cli_args(args: impl IntoIterator<Item = OsString>) -> Result<CliOutcome, String> {
    use CliOutcome::{ExitOk, Run};
    let ver = env!("CARGO_PKG_VERSION");
    let (mut cli, mut args) = (DaemonCli::default(), args.into_iter());
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("-h" | "--help") => return Ok(ExitOk(format!("bistre-daemon {ver}{CLI_HELP}"))),
            Some("-V" | "--version") => return Ok(ExitOk(format!("bistre-daemon {ver}"))),
            Some("--health-check") => cli.health_check = true,
            Some("--active-scoped") => cli.active_scoped = true,
            Some("--stop") => cli.stop = true,
            Some("--seed-synthetic") => cli.seed_synthetic = parse_seed_count(args.next())?,
            Some("--data-dir") => cli.data_dir = parse_data_dir(args.next())?,
            #[cfg(unix)]
            Some("--ready-fd") => cli.ready_fd = Some(parse_ready_fd(args.next())?),
            #[cfg(windows)]
            Some("--ready-event") => cli.ready_event = Some(parse_ready_event(args.next())?),
            _ => return Err(format!("unknown option '{}'", arg.to_string_lossy())),
        }
    }
    Ok(Run(cli))
}

pub(crate) fn parse_cli() -> Result<DaemonCli, ExitCode> {
    let mut cli = match parse_cli_args(std::env::args_os().skip(1)) {
        Ok(CliOutcome::Run(cli)) => cli,
        Ok(CliOutcome::ExitOk(text)) => return Err(cli_out(&text)),
        Err(msg) => {
            let text = format!("error: {msg}\nRun 'bistre-daemon --help' for usage.");
            return Err(cli_fail(&text, 2));
        }
    };
    if cli.data_dir.as_os_str().is_empty() {
        cli.data_dir = default_data_dir()
            .map_err(|err| cli_fail(&format!("error: data directory unresolved ({err})"), 1))?;
    }
    cli.data_dir = canonical_data_dir(&cli.data_dir);
    Ok(cli)
}

pub(crate) fn seed_synthetic_chats(engine: &InProcessEngine, count: u32) -> BistreResult<()> {
    let db = engine.storage();
    for i in 0..count {
        let title = format!("Synthetic chat {i:03}");
        let tid = db
            .create_thread(None, &title, ThreadMode::Act, None, None)?
            .id;
        let mut parent = None;
        for turn in 0..6_u32 {
            let (role, body) = if turn.is_multiple_of(2) {
                let q = format!("Question {turn} for chat {i}: keep WAL small?");
                (NodeRole::User, q)
            } else {
                let a = format!(
                    "Answer {turn} for chat {i}.\n\n```rust\nfn checkpoint() -> u32 {{ {turn} }}\n```\n"
                );
                (NodeRole::Assistant, a)
            };
            parent = Some(db.append_node(tid.clone(), parent, role, body, None)?.id);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os_args(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn parse_cli_accepts_valid_flags() {
        let out = parse_cli_args(os_args(&[
            "--data-dir",
            "./-name",
            "--active-scoped",
            "--health-check",
            "--seed-synthetic",
            "1500",
        ]));
        assert_eq!(
            out,
            Ok(CliOutcome::Run(DaemonCli {
                data_dir: PathBuf::from("./-name"),
                health_check: true,
                active_scoped: true,
                stop: false,
                seed_synthetic: 1000,
                ..DaemonCli::default()
            }))
        );
    }

    #[test]
    fn parse_cli_rejects_bad_data_dir() {
        for bad in [
            &["--data-dir"][..],
            &["--data-dir", ""][..],
            &["--data-dir", "   "][..],
            &["--data-dir", "--health-check"][..],
            &["--data-dir", "/tmp/valid", "--data-dir"][..],
        ] {
            assert!(
                parse_cli_args(os_args(bad)).is_err(),
                "expected error for {bad:?}"
            );
        }
    }

    #[test]
    fn parse_cli_rejects_bad_seed_count() {
        for bad in [
            &["--seed-synthetic"][..],
            &["--seed-synthetic", "0"][..],
            &["--seed-synthetic", "-5"][..],
            &["--seed-synthetic", "abc"][..],
            &["--seed-synthetic", "--health-check"][..],
        ] {
            assert!(
                parse_cli_args(os_args(bad)).is_err(),
                "expected error for {bad:?}"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn parse_cli_handles_non_utf8_paths() {
        use std::os::unix::ffi::OsStringExt;

        let valid = OsString::from_vec(vec![b'/', b't', b'm', b'p', b'/', 0xff]);
        let res = parse_cli_args([OsString::from("--data-dir"), valid.clone()]);
        assert_eq!(
            res,
            Ok(CliOutcome::Run(DaemonCli {
                data_dir: PathBuf::from(valid),
                ..DaemonCli::default()
            }))
        );

        let dash_prefixed = OsString::from_vec(vec![b'-', 0xff]);
        assert!(parse_cli_args([OsString::from("--data-dir"), dash_prefixed]).is_err());

        let non_utf8_seed = OsString::from_vec(vec![0xff]);
        assert!(parse_cli_args([OsString::from("--seed-synthetic"), non_utf8_seed]).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn parse_cli_validates_ready_fd() {
        let ok = parse_cli_args(os_args(&["--ready-fd", "3"]));
        assert_eq!(
            ok,
            Ok(CliOutcome::Run(DaemonCli {
                ready_fd: Some(3),
                ..DaemonCli::default()
            }))
        );
        for bad in [
            &["--ready-fd"][..],
            &["--ready-fd", "0"][..],
            &["--ready-fd", "2"][..],
            &["--ready-fd", "-1"][..],
            &["--ready-fd", "abc"][..],
        ] {
            assert!(
                parse_cli_args(os_args(bad)).is_err(),
                "expected error for {bad:?}"
            );
        }
    }
}
