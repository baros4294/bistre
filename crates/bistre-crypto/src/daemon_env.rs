//! Pure-safe environment scrubbing and Windows command-line quoting helpers for detached
//! `bistre-daemon` launches (shared by `containment::spawn_detached_daemon`).

use std::ffi::{OsStr, OsString};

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
    bistre_protocol::sort_by_thin(&mut pairs, &mut |a, b| {
        a.0.to_string_lossy()
            .to_ascii_uppercase()
            .cmp(&b.0.to_string_lossy().to_ascii_uppercase())
    });
    pairs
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
    ready_fd: Option<libc::c_int>,
) -> std::io::Result<(Vec<std::ffi::CString>, std::ffi::CString)> {
    let mut args = vec![
        os_to_cstring(exe.as_os_str())?,
        os_to_cstring(OsStr::new("--active-scoped"))?,
        os_to_cstring(OsStr::new("--data-dir"))?,
        os_to_cstring(data_dir.as_os_str())?,
    ];
    if let Some(fd) = ready_fd {
        args.push(os_to_cstring(OsStr::new("--ready-fd"))?);
        args.push(os_to_cstring(OsStr::new(&fd.to_string()))?);
    }
    Ok((args, os_to_cstring(OsStr::new("/dev/null"))?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn daemon_env_scrubs_keys_keeps_passphrase() {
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
}
