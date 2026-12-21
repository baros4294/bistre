//! Win32 handle-confinement FFI (`GetFileInformationByHandle`, `GetFinalPathNameByHandleW`,
//! `SetFileInformationByHandle`, `MoveFileExW`).

use super::{
    ConfinedOpen, denied, invalid, is_handle_reparse_point, is_path_reparse_or_symlink, join_parts,
    normalize_windows_verbatim, open_file_nofollow, strip_confined_prefix,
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
    FILE_NAME_NORMALIZED, FILE_READ_ATTRIBUTES, FileDispositionInfo, GetFileInformationByHandle,
    GetFinalPathNameByHandleW, MOVEFILE_WRITE_THROUGH, MoveFileExW, READ_CONTROL,
    SetFileInformationByHandle, VOLUME_NAME_DOS, WRITE_DAC,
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
                opts.access_mode(
                    windows_sys::Win32::Foundation::GENERIC_WRITE
                        | READ_CONTROL
                        | WRITE_DAC
                        | FILE_READ_ATTRIBUTES,
                );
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
        .access_mode(DELETE | FILE_READ_ATTRIBUTES)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(&full)?;
    if is_handle_reparse_point(&file)? {
        return Err(denied("reparse_point_rejected"));
    }
    if !file.metadata()?.is_file() {
        return Err(invalid("not_a_regular_file"));
    }
    let _verified = strip_confined_prefix(canon_root, &final_path(&file)?)?;
    let disp = FILE_DISPOSITION_INFO { DeleteFile: true };
    let size = u32::try_from(size_of::<FILE_DISPOSITION_INFO>())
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
