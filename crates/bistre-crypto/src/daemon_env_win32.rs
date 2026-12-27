//! Pure-safe Windows command-line quoting and environment block builders for `containment_win32`.

#![cfg(windows)]

use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use crate::daemon_env::scrubbed_daemon_env;

pub(crate) fn quote_windows_arg(arg: &OsStr, out: &mut Vec<u16>) {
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

pub(crate) fn build_windows_cmdline(
    exe: &Path,
    data_dir: &Path,
    ready_event: Option<&str>,
) -> std::io::Result<Vec<u16>> {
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
    if let Some(event_name) = ready_event {
        cmdline.push(u16::from(b' '));
        quote_windows_arg(OsStr::new("--ready-event"), &mut cmdline);
        cmdline.push(u16::from(b' '));
        quote_windows_arg(OsStr::new(event_name), &mut cmdline);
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

pub(crate) fn build_windows_env_block() -> Vec<u16> {
    build_windows_env_block_from(&scrubbed_daemon_env())
}

pub(crate) fn build_spawn_cmdline(program: &OsStr, args: &[OsString]) -> std::io::Result<Vec<u16>> {
    let mut cmdline = Vec::new();
    quote_windows_arg(program, &mut cmdline);
    for arg in args {
        cmdline.push(u16::from(b' '));
        quote_windows_arg(arg.as_os_str(), &mut cmdline);
    }
    if cmdline.contains(&0) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "child command line contains NUL",
        ));
    }
    cmdline.push(0);
    Ok(cmdline)
}

pub(crate) fn build_windows_env_block_from(env: &[(OsString, OsString)]) -> Vec<u16> {
    let mut pairs: Vec<(&OsStr, &OsStr)> = env
        .iter()
        .map(|(k, v)| (k.as_os_str(), v.as_os_str()))
        .collect();
    bistre_protocol::sort_by_thin(&mut pairs, &mut |a, b| {
        a.0.to_string_lossy()
            .to_ascii_uppercase()
            .cmp(&b.0.to_string_lossy().to_ascii_uppercase())
    });
    let mut block = Vec::new();
    for (k, v) in pairs {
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

/// Resolves the final Windows environment vector from a `std::process::Command`.
fn resolve_windows_command_env(cmd: &std::process::Command) -> Vec<(OsString, OsString)> {
    let inherits_parent = cmd
        .get_envs()
        .any(|(k, v)| k == OsStr::new("BISTRE_VAULT_PASSPHRASE") && v.is_none());
    let mut map: BTreeMap<String, (OsString, OsString)> = BTreeMap::new();
    if inherits_parent {
        for (k, v) in std::env::vars_os() {
            map.insert(k.to_string_lossy().to_ascii_uppercase(), (k, v));
        }
    }
    for (k, v) in cmd.get_envs() {
        let upper = k.to_string_lossy().to_ascii_uppercase();
        match v {
            Some(val) => {
                map.insert(upper, (k.to_os_string(), val.to_os_string()));
            }
            None => {
                map.remove(&upper);
            }
        }
    }
    map.into_values().collect()
}

/// UTF-16 `(cmdline, env_block, cwd_wide)` buffers built from a `std::process::Command`.
pub(crate) type WindowsSpawnInputs = (Vec<u16>, Vec<u16>, Option<Vec<u16>>);

/// Builds `(cmdline, env_block, cwd_wide)` UTF-16 buffers from a `std::process::Command`.
pub(crate) fn build_command_spawn_inputs(
    cmd: &std::process::Command,
) -> std::io::Result<WindowsSpawnInputs> {
    let args: Vec<OsString> = cmd.get_args().map(OsStr::to_os_string).collect();
    let cmdline = build_spawn_cmdline(cmd.get_program(), &args)?;
    let env_block = build_windows_env_block_from(&resolve_windows_command_env(cmd));
    let cwd_wide = match cmd.get_current_dir() {
        Some(dir) => {
            let mut w: Vec<u16> = dir.as_os_str().encode_wide().collect();
            if w.contains(&0) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "child current_dir contains NUL",
                ));
            }
            w.push(0);
            Some(w)
        }
        None => None,
    };
    Ok((cmdline, env_block, cwd_wide))
}

pub(crate) fn build_windows_daemon_inputs(
    exe: &Path,
    data_dir: &Path,
    ready_event: Option<&str>,
) -> std::io::Result<(Vec<u16>, Vec<u16>, Vec<u16>)> {
    let mut app_wide: Vec<u16> = exe.as_os_str().encode_wide().collect();
    if app_wide.contains(&0) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "daemon path contains NUL",
        ));
    }
    app_wide.push(0);
    Ok((
        app_wide,
        build_windows_cmdline(exe, data_dir, ready_event)?,
        build_windows_env_block(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_arg_quoting_spaces_trailing_slashes() {
        let mut buf = Vec::new();
        quote_windows_arg(OsStr::new(r"C:\My Folder\dir\"), &mut buf);
        assert_eq!(String::from_utf16_lossy(&buf), r#""C:\My Folder\dir\\""#);
    }
}
