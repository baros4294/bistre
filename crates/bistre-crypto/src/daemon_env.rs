//! Pure-safe environment scrubbing and Windows command-line quoting helpers for detached
//! `bistre-daemon` launches (shared by `containment::spawn_detached_daemon`).

use std::ffi::{OsStr, OsString};
#[cfg(windows)]
use std::path::Path;

const DAEMON_SCRUBBED_EXACT: &[&str] = &[
    "BISTRE_VAULT_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "OPENROUTER_API_KEY",
    "DEEPSEEK_API_KEY",
    "XAI_API_KEY",
    "MISTRAL_API_KEY",
    "GROQ_API_KEY",
    "COHERE_API_KEY",
    "PERPLEXITY_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "GITLAB_TOKEN",
    "NPM_TOKEN",
    "CARGO_REGISTRY_TOKEN",
    "LD_PRELOAD",
    "DYLD_INSERT_LIBRARIES",
];

const DAEMON_SCRUBBED_SUFFIXES: &[&str] = &[
    "_API_KEY",
    "_SECRET_KEY",
    "_ACCESS_TOKEN",
    "_AUTH_TOKEN",
    "_PRIVATE_KEY",
];

/// Returns `true` when `key` must be stripped before launching `bistre-daemon`.
/// Preserves `BISTRE_VAULT_PASSPHRASE` because `bistre-daemon` is Bistre's own vault owner
/// on headless Linux/CI and scrubs that variable from every untrusted child it spawns.
pub(crate) fn should_scrub_daemon_env(key: &OsStr) -> bool {
    let upper = key.to_string_lossy().to_ascii_uppercase();
    if upper == "BISTRE_VAULT_PASSPHRASE" {
        return false;
    }
    DAEMON_SCRUBBED_EXACT.contains(&upper.as_str())
        || DAEMON_SCRUBBED_SUFFIXES
            .iter()
            .any(|suffix| upper.ends_with(suffix))
}

/// Collects the scrubbed environment key/value pairs for detached daemon launch.
pub(crate) fn scrubbed_daemon_env() -> Vec<(OsString, OsString)> {
    let mut pairs: Vec<(OsString, OsString)> = std::env::vars_os()
        .filter(|(k, _)| !should_scrub_daemon_env(k))
        .collect();
    pairs.sort_by(|a, b| {
        a.0.to_string_lossy()
            .to_ascii_uppercase()
            .cmp(&b.0.to_string_lossy().to_ascii_uppercase())
    });
    pairs
}

#[cfg(windows)]
pub(crate) fn quote_windows_arg(arg: &OsStr, out: &mut Vec<u16>) {
    use std::os::windows::ffi::OsStrExt;
    let units: Vec<u16> = arg.encode_wide().collect();
    let needs_quotes = units.is_empty()
        || units
            .iter()
            .any(|&u| u == u16::from(b' ') || u == u16::from(b'\t') || u == u16::from(b'"'));
    if !needs_quotes {
        out.extend_from_slice(&units);
        return;
    }
    out.push(u16::from(b'"'));
    let mut backslashes = 0_usize;
    for &u in &units {
        if u == u16::from(b'\\') {
            backslashes += 1;
        } else if u == u16::from(b'"') {
            for _ in 0..=(backslashes * 2) {
                out.push(u16::from(b'\\'));
            }
            out.push(u16::from(b'"'));
            backslashes = 0;
        } else {
            for _ in 0..backslashes {
                out.push(u16::from(b'\\'));
            }
            backslashes = 0;
            out.push(u);
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push(u16::from(b'\\'));
    }
    out.push(u16::from(b'"'));
}

#[cfg(windows)]
pub(crate) fn build_windows_cmdline(exe: &Path, data_dir: &Path) -> std::io::Result<Vec<u16>> {
    let mut cmdline = Vec::new();
    for (idx, arg) in [
        exe.as_os_str(),
        OsStr::new("--active-scoped"),
        OsStr::new("--data-dir"),
        data_dir.as_os_str(),
    ]
    .into_iter()
    .enumerate()
    {
        if idx > 0 {
            cmdline.push(u16::from(b' '));
        }
        quote_windows_arg(arg, &mut cmdline);
    }
    if cmdline.contains(&0) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "daemon command line contains NUL",
        ));
    }
    cmdline.push(0);
    Ok(cmdline)
}

#[cfg(windows)]
pub(crate) fn build_windows_env_block() -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    let mut block = Vec::new();
    for (k, v) in scrubbed_daemon_env() {
        if k.encode_wide().any(|u| u == 0) || v.encode_wide().any(|u| u == 0) {
            continue;
        }
        block.extend(k.encode_wide());
        block.push(u16::from(b'='));
        block.extend(v.encode_wide());
        block.push(0);
    }
    if block.is_empty() {
        block.push(0);
    }
    block.push(0);
    block
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn daemon_env_scrubs_provider_keys_and_preload_but_keeps_vault_passphrase() {
        assert!(should_scrub_daemon_env(OsStr::new("OPENAI_API_KEY")));
        assert!(should_scrub_daemon_env(OsStr::new(
            "CUSTOM_SERVICE_API_KEY"
        )));
        assert!(should_scrub_daemon_env(OsStr::new("LD_PRELOAD")));
        assert!(should_scrub_daemon_env(OsStr::new("BISTRE_VAULT_KEY")));
        assert!(!should_scrub_daemon_env(OsStr::new(
            "BISTRE_VAULT_PASSPHRASE"
        )));
        assert!(!should_scrub_daemon_env(OsStr::new("PATH")));
    }

    #[cfg(windows)]
    #[test]
    fn windows_arg_quoting_handles_spaces_and_trailing_slashes() {
        let mut buf = Vec::new();
        quote_windows_arg(OsStr::new(r"C:\My Folder\dir\"), &mut buf);
        assert_eq!(String::from_utf16_lossy(&buf), r#""C:\My Folder\dir\\""#);
    }
}
