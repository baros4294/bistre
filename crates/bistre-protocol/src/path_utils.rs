//! Shared path normalization and ancestor canonicalization helpers across Bistre crates.

use std::ffi::OsString;
use std::path::{Component, Path, PathBuf};

#[cfg(any(windows, test))]
pub(crate) fn strip_windows_verbatim_path(path: PathBuf) -> PathBuf {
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

fn can_canonicalize_path(path: &Path) -> bool {
    path.is_absolute() || path.file_name().is_some()
}

/// Canonicalizes `path` or its deepest existing ancestor, stripping Windows verbatim prefixes
/// from canonicalized results and re-appending any non-existent trailing segments.
///
/// If no ancestor exists on disk, returns the lexically normalized input without prepending
/// `std::env::current_dir()` or stripping verbatim prefixes on the fallback.
#[must_use]
pub fn canonicalize_existing_ancestor(path: &Path) -> PathBuf {
    let lexical = normalize_path_lexical(path);
    if can_canonicalize_path(&lexical)
        && let Ok(canon) = std::fs::canonicalize(&lexical)
    {
        return normalize_windows_verbatim(canon);
    }
    let mut tail: Vec<OsString> = Vec::new();
    let mut cur = lexical.as_path();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if can_canonicalize_path(parent)
            && let Ok(canon_parent) = std::fs::canonicalize(parent)
        {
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

/// Canonicalizes `data_dir` identically across existing and not-yet-created paths so client,
/// daemon, and keyring always derive the exact same identity (`D5-2`).
#[must_use]
pub fn canonical_data_dir(data_dir: &Path) -> PathBuf {
    let abs = if data_dir.is_absolute() {
        data_dir.to_path_buf()
    } else {
        std::env::current_dir().map_or_else(|_| data_dir.to_path_buf(), |cwd| cwd.join(data_dir))
    };
    canonicalize_existing_ancestor(&abs)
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
    fn canonicalize_existing_ancestor_preserves_nonexistent_rooted_path_without_drive() {
        let missing_rooted = Path::new("/bistre_nonexistent_root_7f3a/project");
        assert_eq!(
            canonicalize_existing_ancestor(missing_rooted),
            PathBuf::from("/bistre_nonexistent_root_7f3a/project")
        );
        assert!(!can_canonicalize_path(Path::new("")));
        assert!(can_canonicalize_path(Path::new("nested/leaf")));
        #[cfg(windows)]
        {
            assert!(!can_canonicalize_path(Path::new(r"\")));
            assert!(!can_canonicalize_path(Path::new("C:")));
            assert!(can_canonicalize_path(Path::new(r"C:\")));
        }
    }
}
