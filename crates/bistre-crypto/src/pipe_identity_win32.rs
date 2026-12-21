//! Audited Win32 handle-based owner-only DACL hardening (`A-049`, `R2-E2`).

use bistre_protocol::BistreResult;

use super::{OwnerOnlyPipeSecurity, denied};

/// Applies an owner-only protected DACL to an already-open Windows file or directory handle (`R2-E2`).
pub(crate) fn restrict_handle_owner_only(
    handle: *mut core::ffi::c_void,
    is_dir: bool,
) -> BistreResult<()> {
    use windows_sys::Win32::Security::Authorization::{SE_FILE_OBJECT, SetSecurityInfo};
    use windows_sys::Win32::Security::{
        ACL, DACL_SECURITY_INFORMATION, GetSecurityDescriptorDacl,
        PROTECTED_DACL_SECURITY_INFORMATION,
    };

    let ace_flags = if is_dir { "OICI" } else { "" };
    let security = OwnerOnlyPipeSecurity::from_sddl_flags(ace_flags)?;
    let mut dacl_present = 0_i32;
    let mut dacl_defaulted = 0_i32;
    let mut dacl: *mut ACL = core::ptr::null_mut();
    let sd = security.descriptor as *mut core::ffi::c_void;
    // SAFETY: `sd` is a valid security descriptor owned by `security` for the duration of this call.
    if unsafe {
        GetSecurityDescriptorDacl(
            sd,
            &raw mut dacl_present,
            &raw mut dacl,
            &raw mut dacl_defaulted,
        )
    } == 0
        || dacl_present == 0
        || dacl.is_null()
    {
        return Err(denied("acl_extract"));
    }
    // SAFETY: `handle` is an open handle with `READ_CONTROL | WRITE_DAC` and `dacl` remains valid
    // while `security` lives.
    let status = unsafe {
        SetSecurityInfo(
            handle,
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            dacl,
            core::ptr::null_mut(),
        )
    };
    if status != 0 {
        return Err(denied("acl_apply"));
    }
    Ok(())
}

/// Applies an owner-only protected DACL (rejecting symlinks/reparse points) on Windows (`A-049`, `R2-E2`).
pub fn restrict_path_owner_only(path: &std::path::Path) -> BistreResult<()> {
    use std::os::windows::ffi::OsStrExt as _;
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, CreateFileW, FILE_ATTRIBUTE_DIRECTORY,
        FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
        FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
        GetFileInformationByHandle, OPEN_EXISTING, READ_CONTROL, WRITE_DAC,
    };

    let wide_path: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(core::iter::once(0))
        .collect();
    // SAFETY: `wide_path` is NUL-terminated UTF-16; `FILE_FLAG_OPEN_REPARSE_POINT` prevents following
    // symlinks/junctions while `FILE_FLAG_BACKUP_SEMANTICS` allows opening directories.
    // `READ_CONTROL` is required alongside `WRITE_DAC` by `SetSecurityInfo` when applying
    // `PROTECTED_DACL_SECURITY_INFORMATION`.
    let handle = unsafe {
        CreateFileW(
            wide_path.as_ptr(),
            READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            core::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
            core::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE || handle.is_null() {
        return Err(denied("acl_open"));
    }
    // SAFETY: `BY_HANDLE_FILE_INFORMATION` is POD initialized by Win32.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { core::mem::zeroed() };
    // SAFETY: `handle` is live and `info` is a valid out-pointer.
    let info_ok = unsafe { GetFileInformationByHandle(handle, &raw mut info) };
    let res = if info_ok == 0 {
        Err(denied("acl_stat"))
    } else if (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        Err(denied("acl_reparse_rejected"))
    } else {
        let is_dir = (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        restrict_handle_owner_only(handle, is_dir)
    };
    // SAFETY: `handle` was opened above and is closed exactly once.
    unsafe { CloseHandle(handle) };
    res
}
