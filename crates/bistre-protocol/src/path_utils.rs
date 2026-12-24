//! Shared path normalization and ancestor canonicalization helpers across Bistre crates.

use std::ffi::OsString;
use std::path::{Component, Path, PathBuf};

/// Marker file shipped in Windows portable `.zip` archives to opt out of Inno Setup OTA.
pub const WINDOWS_PORTABLE_MARKER: &str = ".bistre-portable";

/// Inno Setup uninstaller placed alongside `bistre_app.exe` / `bistre-daemon.exe` by `-setup.exe`.
pub const WINDOWS_UNINSTALLER_MARKER: &str = "unins000.exe";

/// Ownership classification for a Windows executable directory.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WindowsInstallMode {
    /// Installed via Inno Setup (`unins000.exe` present and `.bistre-portable` absent).
    InstallerManaged,
    /// Portable `.zip`, local dev build, or ambiguous directory (fails closed to non-OTA).
    Portable,
}

impl WindowsInstallMode {
    /// Returns `true` only when the executable directory is verified as an Inno Setup install.
    #[must_use]
    pub const fn is_installer_managed(self) -> bool {
        matches!(self, Self::InstallerManaged)
    }

    /// Returns the canonical OTA ownership mode string for this Windows install mode.
    #[must_use]
    pub const fn ownership_mode(self) -> &'static str {
        match self {
            Self::InstallerManaged => "self_managed",
            Self::Portable => "portable",
        }
    }
}

/// Classifies a Windows executable directory from its filesystem markers.
///
/// Fails closed to [`WindowsInstallMode::Portable`] whenever `.bistre-portable` exists
/// (or cannot be inspected with `NotFound`) or `unins000.exe` is absent or not a regular file.
#[must_use]
pub fn classify_windows_install_dir(exe_dir: &Path) -> WindowsInstallMode {
    let portable_absent = matches!(
        std::fs::symlink_metadata(exe_dir.join(WINDOWS_PORTABLE_MARKER)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    );
    if !portable_absent {
        return WindowsInstallMode::Portable;
    }
    let has_uninstaller = std::fs::symlink_metadata(exe_dir.join(WINDOWS_UNINSTALLER_MARKER))
        .is_ok_and(|meta| meta.is_file());
    if has_uninstaller {
        WindowsInstallMode::InstallerManaged
    } else {
        WindowsInstallMode::Portable
    }
}

/// Classifies a Windows executable path by inspecting its parent directory.
///
/// Fails closed to [`WindowsInstallMode::Portable`] when `exe_path` has no parent directory.
#[must_use]
pub fn classify_windows_exe_path(exe_path: &Path) -> WindowsInstallMode {
    exe_path
        .parent()
        .map_or(WindowsInstallMode::Portable, classify_windows_install_dir)
}

/// Classifies the currently running executable's directory using Windows install markers.
///
/// Fails closed to [`WindowsInstallMode::Portable`] if `current_exe()` cannot be resolved.
#[must_use]
pub fn current_windows_install_mode() -> WindowsInstallMode {
    match std::env::current_exe() {
        Ok(exe) => classify_windows_exe_path(&exe),
        Err(_) => WindowsInstallMode::Portable,
    }
}

#[cfg(any(windows, test))]
fn strip_windows_verbatim_path(path: PathBuf) -> PathBuf {
    let raw = path.to_string_lossy();
    if let Some(unc) = raw
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| raw.strip_prefix(r"\\?\unc\"))
    {
        return PathBuf::from(format!(r"\\{unc}"));
    }
    if let Some(local) = raw.strip_prefix(r"\\?\") {
        return PathBuf::from(local);
    }
    path
}

/// Strips Windows `\\?\` verbatim prefixes (`\\?\C:\...` -> `C:\...`, `\\?\UNC\...` -> `\\...`,
/// `\\?\unc\...` -> `\\...`) so canonical roots and handle paths compare consistently.
///
/// On non-Windows targets, returns `path` unchanged.
#[must_use]
pub fn normalize_windows_verbatim(path: PathBuf) -> PathBuf {
    #[cfg(windows)]
    {
        strip_windows_verbatim_path(path)
    }
    #[cfg(not(windows))]
    {
        path
    }
}

/// Resolves `.` and `..` components lexically without accessing the filesystem.
#[must_use]
pub fn normalize_path_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(comp.as_os_str()),
            Component::Normal(seg) => out.push(seg),
        }
    }
    out
}

/// Canonicalizes `path` or its deepest existing ancestor, stripping Windows verbatim prefixes
/// from canonicalized results and re-appending any non-existent trailing segments.
///
/// If no ancestor exists on disk, returns the lexically normalized input without prepending
/// `std::env::current_dir()` or stripping verbatim prefixes on the fallback.
#[must_use]
pub fn canonicalize_existing_ancestor(path: &Path) -> PathBuf {
    let lexical = normalize_path_lexical(path);
    if let Ok(canon) = std::fs::canonicalize(&lexical) {
        return normalize_windows_verbatim(canon);
    }
    let mut tail: Vec<OsString> = Vec::new();
    let mut cur = lexical.as_path();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if let Ok(canon_parent) = std::fs::canonicalize(parent) {
            let mut base = normalize_windows_verbatim(canon_parent);
            for seg in tail.into_iter().rev() {
                base.push(seg);
            }
            return base;
        }
        cur = parent;
    }
    lexical
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_windows_verbatim_handles_drive_unc_lowercase_unc_and_plain_paths() {
        assert_eq!(
            strip_windows_verbatim_path(PathBuf::from(r"\\?\C:\Users\bistre\data")),
            PathBuf::from(r"C:\Users\bistre\data")
        );
        assert_eq!(
            strip_windows_verbatim_path(PathBuf::from(r"\\?\UNC\server\share\bistre")),
            PathBuf::from(r"\\server\share\bistre")
        );
        assert_eq!(
            strip_windows_verbatim_path(PathBuf::from(r"\\?\unc\server\share\bistre")),
            PathBuf::from(r"\\server\share\bistre")
        );
        assert_eq!(
            strip_windows_verbatim_path(PathBuf::from(r"C:\Users\bistre\data")),
            PathBuf::from(r"C:\Users\bistre\data")
        );
        assert_eq!(
            strip_windows_verbatim_path(PathBuf::from("/var/lib/bistre")),
            PathBuf::from("/var/lib/bistre")
        );
    }

    #[test]
    fn normalize_windows_verbatim_respects_target_platform() {
        let drive = PathBuf::from(r"\\?\C:\Users\bistre");
        let unc_upper = PathBuf::from(r"\\?\UNC\server\share\bistre");
        let unc_lower = PathBuf::from(r"\\?\unc\server\share\bistre");

        #[cfg(windows)]
        {
            assert_eq!(
                normalize_windows_verbatim(drive),
                PathBuf::from(r"C:\Users\bistre")
            );
            assert_eq!(
                normalize_windows_verbatim(unc_upper),
                PathBuf::from(r"\\server\share\bistre")
            );
            assert_eq!(
                normalize_windows_verbatim(unc_lower),
                PathBuf::from(r"\\server\share\bistre")
            );
        }

        #[cfg(not(windows))]
        {
            assert_eq!(normalize_windows_verbatim(drive.clone()), drive);
            assert_eq!(normalize_windows_verbatim(unc_upper.clone()), unc_upper);
            assert_eq!(normalize_windows_verbatim(unc_lower.clone()), unc_lower);
        }
    }

    #[test]
    fn normalize_path_lexical_cleans_curdir_and_parentdir_components() {
        assert_eq!(
            normalize_path_lexical(Path::new("/a/./b/../c/./d")),
            PathBuf::from("/a/c/d")
        );
        assert_eq!(
            normalize_path_lexical(Path::new("a/b/../c/./d")),
            PathBuf::from("a/c/d")
        );
        assert_eq!(
            normalize_path_lexical(Path::new("/a/b/../../c")),
            PathBuf::from("/c")
        );
    }

    #[test]
    fn canonicalize_existing_ancestor_resolves_existing_and_nonexistent_paths()
    -> Result<(), Box<dyn std::error::Error>> {
        let tmp = tempfile::tempdir()?;
        let expected_base = normalize_windows_verbatim(std::fs::canonicalize(tmp.path())?);

        assert_eq!(canonicalize_existing_ancestor(tmp.path()), expected_base);

        let nested_missing = tmp
            .path()
            .join("missing_a")
            .join(".")
            .join("discarded")
            .join("..")
            .join("leaf");
        assert_eq!(
            canonicalize_existing_ancestor(&nested_missing),
            expected_base.join("missing_a").join("leaf")
        );

        #[cfg(unix)]
        {
            let real_dir = tmp.path().join("real_dir");
            std::fs::create_dir(&real_dir)?;
            let link_dir = tmp.path().join("link_dir");
            std::os::unix::fs::symlink(&real_dir, &link_dir)?;

            let through_link = link_dir.join("future").join("nested.db");
            assert_eq!(
                canonicalize_existing_ancestor(&through_link),
                expected_base
                    .join("real_dir")
                    .join("future")
                    .join("nested.db")
            );
        }

        Ok(())
    }

    #[test]
    fn windows_install_dir_classifier_fails_closed() -> Result<(), Box<dyn std::error::Error>> {
        // 1. Neither file present (e.g. local target/ or build/ output) -> Portable.
        let neither = tempfile::tempdir()?;
        assert_eq!(
            classify_windows_install_dir(neither.path()),
            WindowsInstallMode::Portable
        );
        assert_eq!(
            classify_windows_exe_path(&neither.path().join("bistre_app.exe")),
            WindowsInstallMode::Portable
        );
        assert_eq!(WindowsInstallMode::Portable.ownership_mode(), "portable");
        assert!(!WindowsInstallMode::Portable.is_installer_managed());

        // 2. `.bistre-portable` only -> Portable.
        let portable_only = tempfile::tempdir()?;
        crate::atomic_write_bytes(&portable_only.path().join(WINDOWS_PORTABLE_MARKER), b"")?;
        assert_eq!(
            classify_windows_install_dir(portable_only.path()),
            WindowsInstallMode::Portable
        );

        // 3. `unins000.exe` only -> InstallerManaged.
        let installed_only = tempfile::tempdir()?;
        crate::atomic_write_bytes(&installed_only.path().join(WINDOWS_UNINSTALLER_MARKER), b"")?;
        assert_eq!(
            classify_windows_install_dir(installed_only.path()),
            WindowsInstallMode::InstallerManaged
        );
        assert_eq!(
            classify_windows_exe_path(&installed_only.path().join("bistre_app.exe")),
            WindowsInstallMode::InstallerManaged
        );
        assert_eq!(
            WindowsInstallMode::InstallerManaged.ownership_mode(),
            "self_managed"
        );
        assert!(WindowsInstallMode::InstallerManaged.is_installer_managed());

        // 4. Both files present -> fails closed to Portable.
        let both = tempfile::tempdir()?;
        crate::atomic_write_bytes(&both.path().join(WINDOWS_PORTABLE_MARKER), b"")?;
        crate::atomic_write_bytes(&both.path().join(WINDOWS_UNINSTALLER_MARKER), b"")?;
        assert_eq!(
            classify_windows_install_dir(both.path()),
            WindowsInstallMode::Portable
        );

        // 5. `unins000.exe` as a directory (not a regular file) -> fails closed to Portable.
        let dir_unins = tempfile::tempdir()?;
        std::fs::create_dir(dir_unins.path().join(WINDOWS_UNINSTALLER_MARKER))?;
        assert_eq!(
            classify_windows_install_dir(dir_unins.path()),
            WindowsInstallMode::Portable
        );

        // 6. Executable path with no parent -> fails closed to Portable.
        assert_eq!(
            classify_windows_exe_path(Path::new("")),
            WindowsInstallMode::Portable
        );
        Ok(())
    }
}
