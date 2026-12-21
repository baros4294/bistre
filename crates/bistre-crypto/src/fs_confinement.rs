//! Audited OS filesystem confinement shims (`ADR-0010`, `A-050`, `A-051`, `A-054`, `A-177`).
//!
//! `bistre-core` forbids `unsafe`, so handle-level kernel confinement lives here:
//! - **Unix**: component-by-component `openat(..., O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)` traversal,
//!   `O_NOFOLLOW` leaf opens, `MetadataExt::nlink()`, and `SYS_renameat2(RENAME_NOREPLACE)`.
//! - **Windows**: `FILE_FLAG_OPEN_REPARSE_POINT` opens verified via `GetFileInformationByHandle`
//!   (`FILE_ATTRIBUTE_REPARSE_POINT` & `nNumberOfLinks`), `GetFinalPathNameByHandleW` canonical
//!   long-path containment, and `MoveFileExW` without `MOVEFILE_REPLACE_EXISTING`.

use std::ffi::OsString;
use std::fs::File;
use std::io;
use std::path::{Component, Path, PathBuf};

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

/// Generates `byte_len` cryptographically random bytes encoded as lowercase hex (`A-051`).
pub fn random_hex(byte_len: usize) -> io::Result<String> {
    let mut buf = vec![0_u8; byte_len];
    getrandom::fill(&mut buf).map_err(|err| io::Error::other(format!("getrandom:{err}")))?;
    Ok(hex::encode(buf))
}

/// Strips Windows `\\?\` verbatim prefixes (`\\?\C:\...` -> `C:\...`, `\\?\UNC\...` -> `\\...`)
/// so canonical roots and `GetFinalPathNameByHandleW` paths compare consistently.
#[must_use]
pub fn normalize_windows_verbatim(path: PathBuf) -> PathBuf {
    #[cfg(windows)]
    {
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
    #[cfg(not(windows))]
    {
        path
    }
}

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

/// Returns the number of hard links pointing to `file`'s underlying inode / file index (`A-054`).
pub fn file_link_count(file: &File) -> io::Result<u64> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(file.metadata()?.nlink())
    }
    #[cfg(windows)]
    {
        Ok(u64::from(win::handle_info(file)?.nNumberOfLinks))
    }
}

/// Returns `true` when an opened handle itself refers to a Windows reparse point.
#[cfg(windows)]
pub fn is_handle_reparse_point(file: &File) -> io::Result<bool> {
    use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
    Ok((win::handle_info(file)?.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
}

/// Returns `true` when an opened handle itself refers to a Windows reparse point.
#[cfg(not(windows))]
pub fn is_handle_reparse_point(_file: &File) -> io::Result<bool> {
    Ok(false)
}

/// Queries the kernel's normalized canonical path for an already-opened `File` handle.
pub fn final_path_for_file(file: &File) -> io::Result<PathBuf> {
    #[cfg(windows)]
    {
        win::final_path(file)
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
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
    #[cfg(not(any(windows, target_os = "linux", target_os = "android")))]
    {
        let _unused = file;
        Err(io_err(io::ErrorKind::Unsupported, "final_path_unsupported"))
    }
}

/// Opens a single path without following a leaf symlink or Windows reparse point.
pub fn open_file_nofollow(path: &Path, write: bool) -> io::Result<File> {
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true).write(write);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
        opts.open(path).map_err(unix::map_eloop_denied)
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

/// Opens or creates `rel` strictly inside `root` without following any symlink or Windows
/// junction/reparse point in any component, returning `(File, handle_verified_relative_path)`.
pub fn open_confined(root: &Path, rel: &Path, mode: ConfinedOpen) -> io::Result<(File, PathBuf)> {
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    #[cfg(unix)]
    let file = unix::open_confined(&canon_root, &parts, mode)?;
    #[cfg(windows)]
    let file = win::open_confined(&canon_root, &parts, mode)?;
    let verified = match final_path_for_file(&file) {
        Ok(final_path) => strip_confined_prefix(&canon_root, &final_path)?,
        Err(err) if err.kind() == io::ErrorKind::Unsupported => join_parts(Path::new(""), &parts),
        Err(err) => return Err(err),
    };
    Ok((file, verified))
}

/// Unlinks one regular non-symlink file strictly inside `root` without crossing any symlink or
/// Windows junction directory component (`A-050`).
pub fn unlink_confined_file(root: &Path, rel: &Path) -> io::Result<()> {
    let parts = clean_relative_parts(rel)?;
    let canon_root = normalize_windows_verbatim(std::fs::canonicalize(root)?);
    #[cfg(unix)]
    {
        unix::unlink_confined(&canon_root, &parts)
    }
    #[cfg(windows)]
    {
        win::unlink_confined(&canon_root, &parts)
    }
}

/// Atomically renames `src` to `dst` without overwriting an existing `dst` (`A-177`).
pub fn rename_noreplace(src: &Path, dst: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        win::rename_noreplace(src, dst)
    }
    #[cfg(target_os = "linux")]
    {
        unix::linux_rename_noreplace(src, dst)
    }
    #[cfg(all(unix, not(target_os = "linux")))]
    {
        unix::hard_link_rename_noreplace(src, dst)
    }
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

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 handle-confinement FFI (GetFileInformationByHandle, GetFinalPathNameByHandleW, MoveFileExW)."
)]
mod win {
    use super::{
        ConfinedOpen, denied, invalid, is_handle_reparse_point, is_path_reparse_or_symlink,
        join_parts, normalize_windows_verbatim, open_file_nofollow, strip_confined_prefix,
    };
    use std::ffi::OsString;
    use std::fs::File;
    use std::io;
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use std::path::{Path, PathBuf};
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, DELETE, FILE_DISPOSITION_INFO, FILE_FLAG_OPEN_REPARSE_POINT,
        FILE_NAME_NORMALIZED, FileDispositionInfo, GetFileInformationByHandle,
        GetFinalPathNameByHandleW, MOVEFILE_WRITE_THROUGH, MoveFileExW, SetFileInformationByHandle,
        VOLUME_NAME_DOS, WRITE_DAC,
    };

    pub(super) fn handle_info(file: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
        // SAFETY: all-zero `BY_HANDLE_FILE_INFORMATION` is valid POD initialized by Win32.
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { core::mem::zeroed() };
        // SAFETY: `file.as_raw_handle()` is live and `info` is a valid out-pointer.
        if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &raw mut info) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(info)
    }

    pub(super) fn final_path(file: &File) -> io::Result<PathBuf> {
        let flags = FILE_NAME_NORMALIZED | VOLUME_NAME_DOS;
        let handle = file.as_raw_handle();
        // SAFETY: null buffer with size 0 queries only the required UTF-16 buffer length.
        let needed = unsafe { GetFinalPathNameByHandleW(handle, core::ptr::null_mut(), 0, flags) };
        if needed == 0 || needed > 32_768 {
            return Err(io::Error::last_os_error());
        }
        let mut buf = vec![0_u16; needed as usize];
        // SAFETY: `buf` has length `needed` UTF-16 code units writable by Win32.
        let written = unsafe { GetFinalPathNameByHandleW(handle, buf.as_mut_ptr(), needed, flags) };
        if written == 0 || written >= needed {
            return Err(io::Error::last_os_error());
        }
        let slice = buf
            .get(..written as usize)
            .ok_or_else(|| io::Error::other("final_path_bounds"))?;
        Ok(normalize_windows_verbatim(PathBuf::from(
            OsString::from_wide(slice),
        )))
    }

    pub(super) fn verify_ancestors(canon_root: &Path, parts: &[OsString]) -> io::Result<()> {
        let mut cur = canon_root.to_path_buf();
        let Some((_, ancestors)) = parts.split_last() else {
            return Ok(());
        };
        for seg in ancestors {
            cur.push(seg);
            if is_path_reparse_or_symlink(&cur)? {
                return Err(denied("reparse_ancestor_rejected"));
            }
        }
        Ok(())
    }

    pub(super) fn open_confined(
        canon_root: &Path,
        parts: &[OsString],
        mode: ConfinedOpen,
    ) -> io::Result<File> {
        verify_ancestors(canon_root, parts)?;
        let full = join_parts(canon_root, parts);
        match mode {
            ConfinedOpen::Read => open_file_nofollow(&full, false),
            ConfinedOpen::ReadWrite => open_file_nofollow(&full, true),
            ConfinedOpen::CreateNew { private } => {
                let mut opts = std::fs::OpenOptions::new();
                opts.write(true)
                    .create_new(true)
                    .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
                if private {
                    opts.access_mode(windows_sys::Win32::Foundation::GENERIC_WRITE | WRITE_DAC);
                }
                let file = opts.open(&full)?;
                if is_handle_reparse_point(&file)? {
                    return Err(denied("reparse_point_rejected"));
                }
                if private {
                    crate::pipe_identity::restrict_handle_owner_only(file.as_raw_handle(), false)
                        .map_err(|_| denied("acl_apply"))?;
                }
                Ok(file)
            }
        }
    }

    pub(super) fn unlink_confined(canon_root: &Path, parts: &[OsString]) -> io::Result<()> {
        verify_ancestors(canon_root, parts)?;
        let full = join_parts(canon_root, parts);
        let file = std::fs::OpenOptions::new()
            .access_mode(DELETE | windows_sys::Win32::Storage::FileSystem::FILE_READ_ATTRIBUTES)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(&full)?;
        if is_handle_reparse_point(&file)? {
            return Err(denied("reparse_point_rejected"));
        }
        if !file.metadata()?.is_file() {
            return Err(invalid("not_a_regular_file"));
        }
        let _verified = strip_confined_prefix(canon_root, &final_path(&file)?)?;
        let disp = FILE_DISPOSITION_INFO { DeleteFile: 1 };
        let size = u32::try_from(core::mem::size_of::<FILE_DISPOSITION_INFO>())
            .map_err(|_| invalid("disposition_size"))?;
        // SAFETY: `file.as_raw_handle()` is an open file handle with `DELETE` access and `disp`
        // points to a valid `FILE_DISPOSITION_INFO` struct of `size` bytes.
        let ok = unsafe {
            SetFileInformationByHandle(
                file.as_raw_handle(),
                FileDispositionInfo,
                (&raw const disp).cast(),
                size,
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub(super) fn rename_noreplace(src: &Path, dst: &Path) -> io::Result<()> {
        let encode = |p: &Path| -> io::Result<Vec<u16>> {
            let mut wide: Vec<u16> = p.as_os_str().encode_wide().collect();
            if wide.contains(&0) {
                return Err(invalid("path_contains_nul"));
            }
            wide.push(0);
            Ok(wide)
        };
        let (src_w, dst_w) = (encode(src)?, encode(dst)?);
        // SAFETY: both buffers are NUL-terminated UTF-16 strings; omitting
        // `MOVEFILE_REPLACE_EXISTING` fails atomically if `dst` already exists.
        if unsafe { MoveFileExW(src_w.as_ptr(), dst_w.as_ptr(), MOVEFILE_WRITE_THROUGH) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "Audited POSIX openat/fstatat/unlinkat/renameat2 FFI for zero-TOCTOU confinement (A-050, A-177)."
)]
mod unix {
    use super::{ConfinedOpen, denied, invalid};
    use std::ffi::{CString, OsStr, OsString};
    use std::fs::File;
    use std::io;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::io::{AsRawFd, FromRawFd, OwnedFd};
    use std::path::Path;

    pub(super) fn map_eloop_denied(err: io::Error) -> io::Error {
        if err.raw_os_error() == Some(libc::ELOOP) {
            denied("symlink_rejected")
        } else {
            err
        }
    }

    fn os_to_cstring(s: &OsStr) -> io::Result<CString> {
        CString::new(s.as_bytes()).map_err(|_| invalid("path_contains_nul"))
    }

    fn walk_to_parent(canon_root: &Path, ancestors: &[OsString]) -> io::Result<OwnedFd> {
        let root_c = os_to_cstring(canon_root.as_os_str())?;
        let dir_flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
        // SAFETY: `root_c` is NUL-terminated; returned fd >= 0 is owned by `OwnedFd`.
        let raw_root = unsafe { libc::open(root_c.as_ptr(), dir_flags) };
        if raw_root < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `raw_root >= 0` is a freshly opened directory descriptor owned exclusively here.
        let mut cur = unsafe { OwnedFd::from_raw_fd(raw_root) };
        for seg in ancestors {
            let seg_c = os_to_cstring(seg.as_os_str())?;
            // SAFETY: `cur` is a live directory fd and `seg_c` is a single NUL-terminated segment.
            let next = unsafe {
                libc::openat(
                    cur.as_raw_fd(),
                    seg_c.as_ptr(),
                    dir_flags | libc::O_NOFOLLOW,
                )
            };
            if next < 0 {
                return Err(map_eloop_denied(io::Error::last_os_error()));
            }
            // SAFETY: `next >= 0` is a freshly opened directory fd; previous `cur` closes on drop.
            cur = unsafe { OwnedFd::from_raw_fd(next) };
        }
        Ok(cur)
    }

    fn open_parent_and_leaf(
        canon_root: &Path,
        parts: &[OsString],
    ) -> io::Result<(OwnedFd, CString)> {
        let Some((leaf, ancestors)) = parts.split_last() else {
            return Err(invalid("empty_path"));
        };
        Ok((
            walk_to_parent(canon_root, ancestors)?,
            os_to_cstring(leaf.as_os_str())?,
        ))
    }

    pub(super) fn open_confined(
        canon_root: &Path,
        parts: &[OsString],
        mode: ConfinedOpen,
    ) -> io::Result<File> {
        let (parent_fd, leaf_c) = open_parent_and_leaf(canon_root, parts)?;
        let base = libc::O_NOFOLLOW | libc::O_CLOEXEC;
        let raw = match mode {
            ConfinedOpen::CreateNew { private } => {
                let perm: libc::c_uint = if private { 0o600 } else { 0o644 };
                let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | base;
                // SAFETY: `parent_fd` is live, `leaf_c` is NUL-terminated, `perm` is `c_uint`.
                unsafe { libc::openat(parent_fd.as_raw_fd(), leaf_c.as_ptr(), flags, perm) }
            }
            ConfinedOpen::Read => {
                // SAFETY: `parent_fd` is live and `leaf_c` is NUL-terminated.
                unsafe {
                    libc::openat(
                        parent_fd.as_raw_fd(),
                        leaf_c.as_ptr(),
                        libc::O_RDONLY | base,
                    )
                }
            }
            ConfinedOpen::ReadWrite => {
                // SAFETY: `parent_fd` is live and `leaf_c` is NUL-terminated.
                unsafe { libc::openat(parent_fd.as_raw_fd(), leaf_c.as_ptr(), libc::O_RDWR | base) }
            }
        };
        if raw < 0 {
            return Err(map_eloop_denied(io::Error::last_os_error()));
        }
        // SAFETY: `raw >= 0` is a freshly opened file descriptor owned by `File`.
        Ok(File::from(unsafe { OwnedFd::from_raw_fd(raw) }))
    }

    pub(super) fn unlink_confined(canon_root: &Path, parts: &[OsString]) -> io::Result<()> {
        let (parent_fd, leaf_c) = open_parent_and_leaf(canon_root, parts)?;
        // SAFETY: zeroed `libc::stat` is initialized by `fstatat`.
        let mut st: libc::stat = unsafe { core::mem::zeroed() };
        // SAFETY: `parent_fd` is live and `leaf_c` is NUL-terminated.
        let rc = unsafe {
            libc::fstatat(
                parent_fd.as_raw_fd(),
                leaf_c.as_ptr(),
                &raw mut st,
                libc::AT_SYMLINK_NOFOLLOW,
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        match st.st_mode & libc::S_IFMT {
            libc::S_IFLNK => Err(denied("symlink_rejected")),
            libc::S_IFREG => {
                // SAFETY: `parent_fd` is live and `leaf_c` is a verified regular file entry.
                if unsafe { libc::unlinkat(parent_fd.as_raw_fd(), leaf_c.as_ptr(), 0) } != 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(())
                }
            }
            _ => Err(invalid("not_a_regular_file")),
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn linux_rename_noreplace(src: &Path, dst: &Path) -> io::Result<()> {
        let (src_c, dst_c) = (
            os_to_cstring(src.as_os_str())?,
            os_to_cstring(dst.as_os_str())?,
        );
        // SAFETY: `AT_FDCWD`, both NUL-terminated paths, and `RENAME_NOREPLACE` (1) match Linux ABI.
        let rc = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                libc::AT_FDCWD,
                src_c.as_ptr(),
                libc::AT_FDCWD,
                dst_c.as_ptr(),
                1_u32,
            )
        };
        if rc == 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        if matches!(err.raw_os_error(), Some(libc::ENOSYS | libc::EINVAL)) {
            return hard_link_rename_noreplace(src, dst);
        }
        Err(err)
    }

    pub(super) fn hard_link_rename_noreplace(src: &Path, dst: &Path) -> io::Result<()> {
        std::fs::hard_link(src, dst)?;
        if let Err(err) = std::fs::remove_file(src) {
            if let Err(clean) = std::fs::remove_file(dst) {
                debug_assert_eq!(clean.kind(), io::ErrorKind::NotFound);
            }
            return Err(err);
        }
        Ok(())
    }
}
