//! Pure-safe environment scrubbing and Windows command-line quoting helpers for detached
//! `bistre-daemon` launches (shared by `containment::spawn_detached_daemon`).

use std::ffi::{OsStr, OsString};
#[cfg(windows)]
use std::path::Path;

use crate::env_scrub::{SCRUBBED_ENV_SUFFIXES, SCRUBBED_EXACT_ENV_VARS};

/// Returns `true` when `key` must be stripped before launching `bistre-daemon`.
/// Preserves `BISTRE_VAULT_PASSPHRASE` because `bistre-daemon` is Bistre's own vault owner
/// on headless Linux/CI and scrubs that variable from every untrusted child it spawns.
pub(crate) fn should_scrub_daemon_env(key: &OsStr) -> bool {
    let upper = key.to_string_lossy().to_ascii_uppercase();
    if upper == "BISTRE_VAULT_PASSPHRASE" {
        return false;
    }
    SCRUBBED_EXACT_ENV_VARS.contains(&upper.as_str())
        || SCRUBBED_ENV_SUFFIXES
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
    build_windows_env_block_from(&scrubbed_daemon_env())
}

#[cfg(windows)]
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

#[cfg(windows)]
pub(crate) fn build_windows_env_block_from(env: &[(OsString, OsString)]) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    let mut pairs: Vec<(&OsStr, &OsStr)> = env
        .iter()
        .map(|(k, v)| (k.as_os_str(), v.as_os_str()))
        .collect();
    pairs.sort_by(|a, b| {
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

#[cfg(all(unix, not(target_os = "android")))]
pub(crate) fn os_to_cstring(s: &OsStr) -> std::io::Result<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;
    std::ffi::CString::new(s.as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "argument contains NUL"))
}

#[cfg(all(unix, not(target_os = "android")))]
pub(crate) fn build_unix_daemon_env() -> Vec<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;
    scrubbed_daemon_env()
        .into_iter()
        .filter_map(|(k, v)| {
            let mut kv = Vec::with_capacity(k.as_bytes().len() + 1 + v.as_bytes().len());
            kv.extend_from_slice(k.as_bytes());
            kv.push(b'=');
            kv.extend_from_slice(v.as_bytes());
            match std::ffi::CString::new(kv) {
                Ok(c) => Some(c),
                Err(_) => None,
            }
        })
        .collect()
}

/// Resolves the final Windows environment vector from a `std::process::Command`.
#[cfg(windows)]
fn resolve_windows_command_env(cmd: &std::process::Command) -> Vec<(OsString, OsString)> {
    use std::collections::BTreeMap;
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
#[cfg(windows)]
pub(crate) type WindowsSpawnInputs = (Vec<u16>, Vec<u16>, Option<Vec<u16>>);

/// Builds `(cmdline, env_block, cwd_wide)` UTF-16 buffers from a `std::process::Command`.
#[cfg(windows)]
pub(crate) fn build_command_spawn_inputs(
    cmd: &std::process::Command,
) -> std::io::Result<WindowsSpawnInputs> {
    use std::os::windows::ffi::OsStrExt;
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

#[cfg(all(unix, not(target_os = "android")))]
pub(crate) fn cstr_ptrs(items: &[std::ffi::CString]) -> Vec<*mut libc::c_char> {
    items
        .iter()
        .map(|s| s.as_ptr().cast_mut())
        .chain(core::iter::once(core::ptr::null_mut()))
        .collect()
}

#[cfg(all(unix, not(target_os = "android")))]
pub(crate) fn build_unix_detached_argv(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<(Vec<std::ffi::CString>, std::ffi::CString)> {
    let args = vec![
        os_to_cstring(exe.as_os_str())?,
        os_to_cstring(OsStr::new("--active-scoped"))?,
        os_to_cstring(OsStr::new("--data-dir"))?,
        os_to_cstring(data_dir.as_os_str())?,
    ];
    Ok((args, os_to_cstring(OsStr::new("/dev/null"))?))
}

#[cfg(windows)]
pub(crate) fn build_windows_daemon_inputs(
    exe: &Path,
    data_dir: &Path,
) -> std::io::Result<(Vec<u16>, Vec<u16>, Vec<u16>)> {
    use std::os::windows::ffi::OsStrExt;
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
        build_windows_cmdline(exe, data_dir)?,
        build_windows_env_block(),
    ))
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
