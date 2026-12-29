//! Pure-safe confined directory resolution, capability-bounded opens, and unlinks.

use std::ffi::OsString;
use std::fs::File;
use std::io;
use std::path::{Component, Path, PathBuf};

#[cfg(feature = "cap-fs")]
use cap_std::ambient_authority;
#[cfg(feature = "cap-fs")]
use cap_std::fs::{Dir, OpenOptions as CapOpenOptions};

use super::{
    ConfinedOpen, denied, final_path_for_file, invalid, io_err, is_handle_reparse_point,
    is_path_reparse_or_symlink, normalize_windows_verbatim,
};

fn is_windows_verbatim_drive(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    bytes.len() >= 7
        && bytes.starts_with(br"\\?\")
        && bytes.get(4).is_some_and(u8::is_ascii_alphabetic)
        && bytes.get(5) == Some(&b':')
        && bytes.get(6) == Some(&b'\\')
}

fn validate_not_unc_or_device(path: &Path) -> io::Result<()> {
    let raw = path.to_string_lossy();
    if raw.contains('\0') {
        return Err(invalid("invalid_path_component"));
    }
    if raw.starts_with("//") {
        return Err(denied("unc_or_device_path_rejected"));
    }
    if raw.starts_with(r"\\") && !is_windows_verbatim_drive(&raw) {
        return Err(denied("unc_or_device_path_rejected"));
    }
    #[cfg(windows)]
    {
        use std::path::Prefix;
        if let Some(Component::Prefix(prefix)) = path.components().next()
            && matches!(
                prefix.kind(),
                Prefix::UNC(_, _) | Prefix::VerbatimUNC(_, _) | Prefix::DeviceNS(_)
            )
        {
            return Err(denied("unc_or_device_path_rejected"));
        }
    }
    Ok(())
}

/// Resolves `child` strictly inside `parent_root`, rejecting any symlink, mount-point, UNC/device
/// path, or Windows reparse point on every path segment between the canonical parent root and the
/// child directory.
/// Returns the canonical child directory path guaranteed to be equal to or inside `canon_parent`.
pub fn resolve_confined_dir(parent_root: &Path, child: &Path) -> io::Result<PathBuf> {
    validate_not_unc_or_device(parent_root)?;
    validate_not_unc_or_device(child)?;
    let canon_parent = normalize_windows_verbatim(std::fs::canonicalize(parent_root)?);
    if !std::fs::metadata(&canon_parent)?.is_dir() {
        return Err(invalid("parent_not_a_directory"));
    }
    let rel = if child.is_absolute() {
        let norm_parent = normalize_windows_verbatim(parent_root.to_path_buf());
        let norm_child = normalize_windows_verbatim(child.to_path_buf());
        strip_prefix_allow_equal(&canon_parent, &norm_child)
            .or_else(|_| strip_prefix_allow_equal(&norm_parent, &norm_child))?
    } else {
        child.to_path_buf()
    };
    let parts = collect_relative_parts(&rel)?;
    if parts.is_empty() {
        return Ok(canon_parent);
    }
    reject_reparse_segments(&canon_parent, &parts, false)?;
    let joined = join_parts(&canon_parent, &parts);
    let canon_child = normalize_windows_verbatim(std::fs::canonicalize(&joined)?);
    if !std::fs::metadata(&canon_child)?.is_dir() {
        return Err(invalid("child_not_a_directory"));
    }
    if canon_child != canon_parent {
        strip_confined_prefix(&canon_parent, &canon_child)?;
    }
    Ok(canon_child)
}

/// Opens or creates `rel` strictly inside `root` without following any symlink or Windows
/// junction/reparse point in any component, returning `(File, handle_verified_relative_path)`.
#[cfg(feature = "cap-fs")]
pub fn open_confined(root: &Path, rel: &Path, mode: ConfinedOpen) -> io::Result<(File, PathBuf)> {
    validate_not_unc_or_device(root)?;
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    reject_reparse_segments(
        &canon_root,
        &parts,
        matches!(mode, ConfinedOpen::CreateNew { .. }),
    )?;
    let clean_rel = join_parts(Path::new(""), &parts);
    let dir = Dir::open_ambient_dir(&canon_root, ambient_authority())?;

    let mut opts = CapOpenOptions::new();
    match mode {
        ConfinedOpen::Read => {
            opts.read(true);
        }
        ConfinedOpen::ReadWrite => {
            opts.read(true).write(true);
        }
        #[cfg(unix)]
        ConfinedOpen::CreateNew { private } => {
            use cap_std::fs::OpenOptionsExt;
            opts.write(true).create_new(true);
            opts.mode(if private { 0o600 } else { 0o644 });
        }
        #[cfg(not(unix))]
        ConfinedOpen::CreateNew { .. } => {
            opts.write(true).create_new(true);
        }
    }
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use cap_std::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        opts.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }

    let cap_file = dir.open_with(&clean_rel, &opts).map_err(map_cap_err)?;
    verify_opened_handle(&canon_root, &clean_rel, cap_file.into_std())
}

/// Opens or creates `rel` strictly inside `root` without following any symlink or Windows
/// junction/reparse point in any component, returning `(File, handle_verified_relative_path)`.
#[cfg(not(feature = "cap-fs"))]
pub fn open_confined(root: &Path, rel: &Path, mode: ConfinedOpen) -> io::Result<(File, PathBuf)> {
    validate_not_unc_or_device(root)?;
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    reject_reparse_segments(
        &canon_root,
        &parts,
        matches!(mode, ConfinedOpen::CreateNew { .. }),
    )?;
    let clean_rel = join_parts(Path::new(""), &parts);
    let target = join_parts(&canon_root, &parts);
    let mut opts = std::fs::OpenOptions::new();
    match mode {
        ConfinedOpen::Read => {
            opts.read(true);
        }
        ConfinedOpen::ReadWrite => {
            opts.read(true).write(true);
        }
        #[cfg(unix)]
        ConfinedOpen::CreateNew { private } => {
            use std::os::unix::fs::OpenOptionsExt;
            opts.write(true).create_new(true);
            opts.mode(if private { 0o600 } else { 0o644 });
        }
        #[cfg(not(unix))]
        ConfinedOpen::CreateNew { .. } => {
            opts.write(true).create_new(true);
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        opts.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = opts.open(&target).map_err(map_cap_err)?;
    verify_opened_handle(&canon_root, &clean_rel, file)
}

fn verify_opened_handle(
    canon_root: &Path,
    expected_rel: &Path,
    file: File,
) -> io::Result<(File, PathBuf)> {
    if is_handle_reparse_point(&file)? {
        return Err(denied("reparse_point_rejected"));
    }
    let final_path = final_path_for_file(&file)?;
    let verified = strip_confined_prefix(canon_root, &final_path)?;
    if !relative_paths_match(expected_rel, &verified) {
        return Err(denied("symlink_rejected"));
    }
    Ok((file, verified))
}

fn relative_paths_match(expected: &Path, actual: &Path) -> bool {
    let exp: Vec<Component<'_>> = expected.components().collect();
    let act: Vec<Component<'_>> = actual.components().collect();
    if exp.len() != act.len() {
        return false;
    }
    exp.iter().zip(act.iter()).all(|(e, a)| {
        if cfg!(any(windows, target_os = "macos")) {
            e.as_os_str()
                .to_string_lossy()
                .eq_ignore_ascii_case(&a.as_os_str().to_string_lossy())
        } else {
            e == a
        }
    })
}

/// Unlinks one regular non-symlink file strictly inside `root` without crossing any symlink or
/// Windows junction directory component.
#[cfg(feature = "cap-fs")]
pub fn unlink_confined_file(root: &Path, rel: &Path) -> io::Result<()> {
    validate_not_unc_or_device(root)?;
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    reject_reparse_segments(&canon_root, &parts, false)?;
    let clean_rel = join_parts(Path::new(""), &parts);
    let dir = Dir::open_ambient_dir(&canon_root, ambient_authority())?;
    let meta = dir.symlink_metadata(&clean_rel).map_err(map_cap_err)?;
    if meta.file_type().is_symlink() {
        return Err(denied("symlink_rejected"));
    }
    if !meta.is_file() {
        return Err(invalid("not_a_regular_file"));
    }
    dir.remove_file(&clean_rel).map_err(map_cap_err)
}

/// Unlinks one regular non-symlink file strictly inside `root` without crossing any symlink or
/// Windows junction directory component.
#[cfg(not(feature = "cap-fs"))]
pub fn unlink_confined_file(root: &Path, rel: &Path) -> io::Result<()> {
    validate_not_unc_or_device(root)?;
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    reject_reparse_segments(&canon_root, &parts, false)?;
    let target = join_parts(&canon_root, &parts);
    if let Some(parent) = target.parent() {
        let canon_parent = normalize_windows_verbatim(std::fs::canonicalize(parent)?);
        if canon_parent != canon_root {
            strip_confined_prefix(&canon_root, &canon_parent)?;
        }
    }
    let meta = std::fs::symlink_metadata(&target)?;
    if meta.file_type().is_symlink() || is_path_reparse_or_symlink(&target)? {
        return Err(denied("symlink_rejected"));
    }
    if !meta.is_file() {
        return Err(invalid("not_a_regular_file"));
    }
    std::fs::remove_file(&target)
}

pub(super) fn map_cap_err(err: io::Error) -> io::Error {
    #[cfg(unix)]
    if err.raw_os_error() == Some(libc::ELOOP) {
        return denied("symlink_rejected");
    }
    err
}

fn reject_reparse_segments(
    canon_root: &Path,
    parts: &[OsString],
    allow_missing_leaf: bool,
) -> io::Result<()> {
    #[cfg(unix)]
    let root_dev = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(canon_root)?.dev()
    };
    let mut cur = canon_root.to_path_buf();
    for (idx, part) in parts.iter().enumerate() {
        cur.push(part);
        let is_last = idx + 1 == parts.len();
        match is_path_reparse_or_symlink(&cur) {
            Ok(true) => return Err(denied("symlink_rejected")),
            Ok(false) => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::MetadataExt;
                    let meta = std::fs::symlink_metadata(&cur)?;
                    if meta.is_dir() && meta.dev() != root_dev {
                        return Err(denied("mount_point_rejected"));
                    }
                }
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                if allow_missing_leaf && is_last {
                    break;
                }
                return Err(err);
            }
            Err(err) => return Err(err),
        }
    }
    Ok(())
}

fn collect_relative_parts(rel: &Path) -> io::Result<Vec<OsString>> {
    validate_not_unc_or_device(rel)?;
    let mut parts = Vec::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(seg) => {
                let text = seg.to_string_lossy();
                if seg.is_empty() || text.contains('\0') {
                    return Err(invalid("invalid_path_component"));
                }
                if text.contains('\\') || text.contains(':') {
                    return Err(denied("path_traversal_rejected"));
                }
                parts.push(seg.to_os_string());
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(denied("path_traversal_rejected"));
            }
        }
    }
    Ok(parts)
}

fn clean_relative_parts(rel: &Path) -> io::Result<Vec<OsString>> {
    let parts = collect_relative_parts(rel)?;
    if parts.is_empty() {
        return Err(invalid("empty_path"));
    }
    Ok(parts)
}

fn join_parts(root: &Path, parts: &[OsString]) -> PathBuf {
    let mut out = root.to_path_buf();
    out.extend(parts);
    out
}

fn components_equal(a: &Component<'_>, b: &Component<'_>) -> bool {
    if cfg!(windows) {
        a.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
    } else {
        a == b
    }
}

fn strip_prefix_allow_equal(root: &Path, candidate: &Path) -> io::Result<PathBuf> {
    let root_comps: Vec<Component<'_>> = root.components().collect();
    let cand_comps: Vec<Component<'_>> = candidate.components().collect();
    let prefix_ok = cand_comps.len() >= root_comps.len()
        && root_comps
            .iter()
            .zip(cand_comps.iter())
            .all(|(r, c)| components_equal(r, c));
    if !prefix_ok {
        return Err(io_err(io::ErrorKind::PermissionDenied, "path_outside_root"));
    }
    let mut rel = PathBuf::new();
    for comp in cand_comps.iter().skip(root_comps.len()) {
        rel.push(comp.as_os_str());
    }
    Ok(rel)
}

fn strip_confined_prefix(canon_root: &Path, candidate: &Path) -> io::Result<PathBuf> {
    let rel = strip_prefix_allow_equal(canon_root, candidate)?;
    if rel.as_os_str().is_empty() {
        return Err(io_err(io::ErrorKind::PermissionDenied, "path_outside_root"));
    }
    Ok(rel)
}
