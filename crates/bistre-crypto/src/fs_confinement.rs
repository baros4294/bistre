//! Capability-based OS filesystem confinement powered by `cap-std`.
//!
//! Replaces hand-rolled POSIX `openat` and Win32 handle traversal with `cap_std::fs::Dir`
//! capability handles while preserving no-follow leaf opens and link-count checks.

use std::ffi::OsString;
use std::fs::File;
use std::io;
use std::path::{Component, Path, PathBuf};

#[cfg(feature = "cap-fs")]
use cap_std::ambient_authority;
#[cfg(feature = "cap-fs")]
use cap_std::fs::{Dir, OpenOptions as CapOpenOptions};

/// Open mode for [`open_confined`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConfinedOpen {
    Read,
    ReadWrite,
    CreateNew { private: bool },
}

fn io_err(kind: io::ErrorKind, msg: &'static str) -> io::Error {
    io::Error::new(kind, msg)
}

fn denied(msg: &'static str) -> io::Error {
    io_err(io::ErrorKind::PermissionDenied, msg)
}

fn invalid(msg: &'static str) -> io::Error {
    io_err(io::ErrorKind::InvalidInput, msg)
}

/// Generates `byte_len` cryptographically random bytes encoded as lowercase hex.
pub fn random_hex(byte_len: usize) -> io::Result<String> {
    let mut buf = vec![0_u8; byte_len];
    getrandom::fill(&mut buf).map_err(|err| io::Error::other(format!("getrandom:{err}")))?;
    Ok(hex::encode(buf))
}

pub use bistre_protocol::normalize_windows_verbatim;

/// Returns `true` when `path` is a symlink or (on Windows) any NTFS reparse point (including
/// directory junctions).
pub fn is_path_reparse_or_symlink(path: &Path) -> io::Result<bool> {
    let meta = std::fs::symlink_metadata(path)?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        Ok(meta.file_type().is_symlink()
            || (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
    }
    #[cfg(not(windows))]
    {
        Ok(meta.file_type().is_symlink())
    }
}

/// Returns the number of hard links pointing to `file`'s underlying inode / file index.
pub fn file_link_count(file: &File) -> io::Result<u64> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(file.metadata()?.nlink())
    }
    #[cfg(windows)]
    {
        Ok(u64::from(win_handle_info(file)?.nNumberOfLinks))
    }
}

/// Returns `true` when an opened handle itself refers to a Windows reparse point.
#[cfg(windows)]
pub fn is_handle_reparse_point(file: &File) -> io::Result<bool> {
    use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
    Ok((win_handle_info(file)?.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
}

/// Returns `true` when an opened handle itself refers to a Windows reparse point.
#[cfg(not(windows))]
pub fn is_handle_reparse_point(_file: &File) -> io::Result<bool> {
    Ok(false)
}

/// Queries the kernel's normalized canonical path for an already-opened `File` handle.
#[cfg(any(target_os = "linux", target_os = "android"))]
pub fn final_path_for_file(file: &File) -> io::Result<PathBuf> {
    use std::os::unix::io::AsRawFd;
    match std::fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd())) {
        Ok(path) => Ok(path),
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied
            ) =>
        {
            Err(io_err(io::ErrorKind::Unsupported, "proc_fd_unavailable"))
        }
        Err(err) => Err(err),
    }
}

/// Queries the kernel's normalized canonical path for an already-opened `File` handle.
#[cfg(target_os = "macos")]
pub fn final_path_for_file(file: &File) -> io::Result<PathBuf> {
    macos_final_path(file)
}

/// Queries the kernel's normalized canonical path for an already-opened `File` handle.
#[cfg(windows)]
pub fn final_path_for_file(file: &File) -> io::Result<PathBuf> {
    win_final_path(file)
}

/// Queries the kernel's normalized canonical path for an already-opened `File` handle.
#[cfg(not(any(
    target_os = "linux",
    target_os = "android",
    target_os = "macos",
    windows
)))]
pub fn final_path_for_file(_file: &File) -> io::Result<PathBuf> {
    Err(io_err(io::ErrorKind::Unsupported, "final_path_unsupported"))
}

/// Opens a single path without following a leaf symlink or Windows reparse point.
pub fn open_file_nofollow(path: &Path, write: bool) -> io::Result<File> {
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true).write(write);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
        opts.open(path).map_err(|err| {
            if err.raw_os_error() == Some(libc::ELOOP) {
                denied("symlink_rejected")
            } else {
                err
            }
        })
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        opts.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
        let file = opts.open(path)?;
        if is_handle_reparse_point(&file)? {
            return Err(denied("reparse_point_rejected"));
        }
        Ok(file)
    }
}

/// Resolves `child` strictly inside `parent_root`, rejecting any symlink or Windows reparse
/// point on every path segment between the canonical parent root and the child directory.
/// Returns the canonical child directory path guaranteed to be equal to or inside `canon_parent`.
pub fn resolve_confined_dir(parent_root: &Path, child: &Path) -> io::Result<PathBuf> {
    let canon_parent = normalize_windows_verbatim(std::fs::canonicalize(parent_root)?);
    if !std::fs::metadata(&canon_parent)?.is_dir() {
        return Err(invalid("parent_not_a_directory"));
    }
    let rel = if child.is_absolute() {
        let norm_parent = normalize_windows_verbatim(parent_root.to_path_buf());
        let norm_child = normalize_windows_verbatim(child.to_path_buf());
        norm_child
            .strip_prefix(&canon_parent)
            .or_else(|_| norm_child.strip_prefix(&norm_parent))
            .map_err(|_| denied("path_outside_root"))?
            .to_path_buf()
    } else {
        child.to_path_buf()
    };
    let mut parts = Vec::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(seg) => {
                if seg.is_empty() || seg.to_string_lossy().contains('\0') {
                    return Err(invalid("invalid_path_component"));
                }
                parts.push(seg.to_os_string());
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(denied("path_traversal_rejected"));
            }
        }
    }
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
    verify_opened_handle(&canon_root, cap_file.into_std())
}

/// Opens or creates `rel` strictly inside `root` without following any symlink or Windows
/// junction/reparse point in any component, returning `(File, handle_verified_relative_path)`.
#[cfg(not(feature = "cap-fs"))]
pub fn open_confined(root: &Path, rel: &Path, mode: ConfinedOpen) -> io::Result<(File, PathBuf)> {
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    reject_reparse_segments(
        &canon_root,
        &parts,
        matches!(mode, ConfinedOpen::CreateNew { .. }),
    )?;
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
    verify_opened_handle(&canon_root, file)
}

fn verify_opened_handle(canon_root: &Path, file: File) -> io::Result<(File, PathBuf)> {
    if is_handle_reparse_point(&file)? {
        return Err(denied("reparse_point_rejected"));
    }
    let final_path = final_path_for_file(&file)?;
    let verified = strip_confined_prefix(canon_root, &final_path)?;
    Ok((file, verified))
}

/// Unlinks one regular non-symlink file strictly inside `root` without crossing any symlink or
/// Windows junction directory component.
#[cfg(feature = "cap-fs")]
pub fn unlink_confined_file(root: &Path, rel: &Path) -> io::Result<()> {
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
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

/// Atomically renames `src` to `dst` inside `dir` without overwriting an existing `dst`
/// and without escaping the `cap_std::fs::Dir` capability handle.
#[cfg(feature = "cap-fs")]
pub fn rename_noreplace_in_dir(dir: &Dir, src: &Path, dst: &Path) -> io::Result<()> {
    dir.hard_link(src, dir, dst).map_err(map_cap_err)?;
    if let Err(err) = dir.remove_file(src).map_err(map_cap_err) {
        if let Err(clean) = dir.remove_file(dst) {
            debug_assert_eq!(clean.kind(), io::ErrorKind::NotFound);
        }
        return Err(err);
    }
    Ok(())
}

/// Atomically renames `src` to `dst` without overwriting an existing `dst`.
pub fn rename_noreplace(src: &Path, dst: &Path) -> io::Result<()> {
    std::fs::hard_link(src, dst)?;
    if let Err(err) = std::fs::remove_file(src) {
        if let Err(clean) = std::fs::remove_file(dst) {
            debug_assert_eq!(clean.kind(), io::ErrorKind::NotFound);
        }
        return Err(err);
    }
    Ok(())
}

/// Opens a regular file without following symlinks/reparse points and returns `(file, byte_len)`,
/// failing closed with typed `DiagnosticKey::SyncFailed` details on missing, symlink, non-file,
/// or unreadable targets.
pub fn open_regular_file_nofollow(full: &Path) -> bistre_protocol::BistreResult<(File, u64)> {
    let err = |detail: &'static str| {
        bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::SyncFailed,
            detail,
        )
    };
    let map_io = |e: io::Error| {
        if e.kind() == io::ErrorKind::NotFound {
            err("sync_att_missing")
        } else {
            err("sync_att_unreadable")
        }
    };
    if is_path_reparse_or_symlink(full).map_err(map_io)? {
        return Err(err("sync_att_symlink"));
    }
    let pre_meta = std::fs::symlink_metadata(full).map_err(map_io)?;
    if !pre_meta.is_file() {
        return Err(err("sync_att_not_file"));
    }
    let file = open_file_nofollow(full, false).map_err(map_io)?;
    let meta = file.metadata().map_err(|_| err("sync_att_unreadable"))?;
    if !meta.is_file() {
        return Err(err("sync_att_not_file"));
    }
    Ok((file, meta.len()))
}

fn reject_reparse_segments(
    canon_root: &Path,
    parts: &[OsString],
    allow_missing_leaf: bool,
) -> io::Result<()> {
    let mut cur = canon_root.to_path_buf();
    for (idx, part) in parts.iter().enumerate() {
        cur.push(part);
        let is_last = idx + 1 == parts.len();
        match is_path_reparse_or_symlink(&cur) {
            Ok(true) => return Err(denied("symlink_rejected")),
            Ok(false) => {}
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

fn map_cap_err(err: io::Error) -> io::Error {
    #[cfg(unix)]
    if err.raw_os_error() == Some(libc::ELOOP) {
        return denied("symlink_rejected");
    }
    err
}

fn clean_relative_parts(rel: &Path) -> io::Result<Vec<OsString>> {
    let mut parts = Vec::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(seg) => {
                if seg.is_empty() || seg.to_string_lossy().contains('\0') {
                    return Err(invalid("invalid_path_component"));
                }
                parts.push(seg.to_os_string());
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(denied("path_traversal_rejected"));
            }
        }
    }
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

fn strip_confined_prefix(canon_root: &Path, candidate: &Path) -> io::Result<PathBuf> {
    let root_comps: Vec<Component<'_>> = canon_root.components().collect();
    let cand_comps: Vec<Component<'_>> = candidate.components().collect();
    let prefix_ok = cand_comps.len() > root_comps.len()
        && root_comps.iter().zip(cand_comps.iter()).all(|(r, c)| {
            if cfg!(windows) {
                r.as_os_str()
                    .to_string_lossy()
                    .eq_ignore_ascii_case(&c.as_os_str().to_string_lossy())
            } else {
                r == c
            }
        });
    if !prefix_ok {
        return Err(io_err(io::ErrorKind::PermissionDenied, "path_outside_root"));
    }
    let mut rel = PathBuf::new();
    for comp in cand_comps.iter().skip(root_comps.len()) {
        rel.push(comp.as_os_str());
    }
    Ok(rel)
}

#[cfg(target_os = "macos")]
#[expect(
    unsafe_code,
    reason = "Audited Darwin fcntl(F_GETPATH) wrapper for canonical handle path verification."
)]
fn macos_final_path(file: &File) -> io::Result<PathBuf> {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::AsRawFd;

    const MIN_PATH_BUF: usize = 1024;
    let buf_len = match usize::try_from(libc::PATH_MAX) {
        Ok(n) => n.max(MIN_PATH_BUF),
        Err(_) => MIN_PATH_BUF,
    };
    let mut buf = vec![0_u8; buf_len];
    // SAFETY: `file.as_raw_fd()` is a live OS file descriptor and `buf` is at least `MAXPATHLEN`
    // (`PATH_MAX`) writable bytes as required by Darwin `fcntl(F_GETPATH)`.
    let rc = unsafe {
        libc::fcntl(
            file.as_raw_fd(),
            libc::F_GETPATH,
            buf.as_mut_ptr().cast::<libc::c_char>(),
        )
    };
    if rc == -1 {
        return Err(io::Error::last_os_error());
    }
    let end = buf
        .iter()
        .position(|&b| b == 0)
        .ok_or_else(|| io_err(io::ErrorKind::InvalidData, "unterminated_f_getpath"))?;
    if end == 0 {
        return Err(io_err(io::ErrorKind::InvalidData, "empty_f_getpath"));
    }
    let bytes = buf
        .get(..end)
        .ok_or_else(|| io_err(io::ErrorKind::InvalidData, "f_getpath_slice"))?;
    Ok(PathBuf::from(OsStr::from_bytes(bytes)))
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 GetFinalPathNameByHandleW wrapper for canonical handle path verification."
)]
fn win_final_path(file: &File) -> io::Result<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_NAME_NORMALIZED, GetFinalPathNameByHandleW, VOLUME_NAME_DOS,
    };

    const INITIAL_CHARS: usize = 512;
    const MAX_CHARS: usize = 32_768;

    let flags = FILE_NAME_NORMALIZED | VOLUME_NAME_DOS;
    let mut buf = vec![0_u16; INITIAL_CHARS];
    for _ in 0..3 {
        let cap = u32::try_from(buf.len())
            .map_err(|_| io_err(io::ErrorKind::InvalidData, "final_path_len"))?;
        // SAFETY: `file.as_raw_handle()` is a live OS file handle and `buf` has `cap` writable
        // UTF-16 code units.
        let written = unsafe {
            GetFinalPathNameByHandleW(file.as_raw_handle(), buf.as_mut_ptr(), cap, flags)
        };
        if written == 0 {
            return Err(io::Error::last_os_error());
        }
        let written_usize = usize::try_from(written)
            .map_err(|_| io_err(io::ErrorKind::InvalidData, "final_path_len"))?;
        if written_usize < buf.len() {
            let slice = buf
                .get(..written_usize)
                .ok_or_else(|| io_err(io::ErrorKind::InvalidData, "final_path_slice"))?;
            return Ok(normalize_windows_verbatim(PathBuf::from(
                OsString::from_wide(slice),
            )));
        }
        if written_usize > MAX_CHARS {
            return Err(io_err(io::ErrorKind::InvalidData, "final_path_too_long"));
        }
        buf.resize(written_usize, 0);
    }
    Err(io_err(io::ErrorKind::InvalidData, "final_path_retry_limit"))
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 GetFileInformationByHandle wrapper for link count and reparse-point checks."
)]
fn win_handle_info(
    file: &File,
) -> io::Result<windows_sys::Win32::Storage::FileSystem::BY_HANDLE_FILE_INFORMATION> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle,
    };
    // SAFETY: `BY_HANDLE_FILE_INFORMATION` is a plain C struct zero-initialized before Win32 fills it.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { core::mem::zeroed() };
    // SAFETY: `file.as_raw_handle()` is a live OS file handle and `info` is a valid out-pointer.
    let ok = unsafe { GetFileInformationByHandle(file.as_raw_handle(), &raw mut info) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}
