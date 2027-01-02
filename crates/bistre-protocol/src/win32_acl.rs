//! Audited Win32 owner-only protected DACL helpers.
//!
//! Grants access exclusively to the signed-in user SID and `SYSTEM` with inheritance disabled
//! (`D:P(...)`), adding `OICI` inheritance flags on directories and rejecting symlinks or
//! NTFS reparse points via `FILE_FLAG_OPEN_REPARSE_POINT`.

use core::ffi::c_void;
use core::fmt;
use core::mem::size_of;
use core::ptr;
use std::io;
use std::os::windows::ffi::OsStrExt as _;
use std::os::windows::io::{AsRawHandle as _, BorrowedHandle};
use std::path::Path;

use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE, LocalFree};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
    SE_FILE_OBJECT, SetSecurityInfo,
};
use windows_sys::Win32::Security::{
    ACL, DACL_SECURITY_INFORMATION, GetSecurityDescriptorDacl, GetTokenInformation,
    PROTECTED_DACL_SECURITY_INFORMATION, TOKEN_QUERY, TOKEN_USER, TokenUser,
};
use windows_sys::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, CreateFileW, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
    GetFileInformationByHandle, OPEN_EXISTING, READ_CONTROL, WRITE_DAC,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

const MAX_TOKEN_USER_BYTES: u32 = 4096;
const MAX_SID_WIDE_LEN: usize = 256;

/// Owned Win32 `HANDLE`, closed exactly once on drop.
struct OwnedHandle(HANDLE);

#[expect(
    unsafe_code,
    reason = "Audited: closes an owned Win32 handle exactly once."
)]
impl Drop for OwnedHandle {
    fn drop(&mut self) {
        // SAFETY: the handle was returned open by CreateFileW/OpenProcessToken and is owned here.
        unsafe { CloseHandle(self.0) };
    }
}

/// Owned `LocalAlloc` pointer, freed exactly once on drop.
struct OwnedLocalPtr(*mut c_void);

#[expect(
    unsafe_code,
    reason = "Audited: frees a LocalAlloc Win32 buffer exactly once."
)]
impl Drop for OwnedLocalPtr {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: pointer was returned by a Win32 API backed by LocalAlloc and is owned here.
            unsafe { LocalFree(self.0) };
        }
    }
}

/// A self-relative Win32 security descriptor granting access only to the current user and `SYSTEM`.
pub struct OwnerOnlySecurityDescriptor {
    /// `PSECURITY_DESCRIPTOR` from `LocalAlloc`, freed exactly once in `Drop`.
    descriptor: usize,
}

impl fmt::Debug for OwnerOnlySecurityDescriptor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OwnerOnlySecurityDescriptor")
            .finish_non_exhaustive()
    }
}

#[expect(
    unsafe_code,
    reason = "Audited: the owned security descriptor is immutable and freed once in Drop."
)]
// SAFETY: the descriptor is an immutable heap block owned by this value and only read by the
// kernel; it is freed once, in `Drop`.
unsafe impl Send for OwnerOnlySecurityDescriptor {}

impl OwnerOnlySecurityDescriptor {
    /// Builds `D:P(A;;GA;;;<current user SID>)(A;;GA;;;SY)` for files and named pipes.
    pub fn new() -> io::Result<Self> {
        Self::from_sddl_flags("")
    }

    /// Builds `D:P(A;OICI;GA;;;<current user SID>)(A;OICI;GA;;;SY)` for private directories.
    pub fn for_directory() -> io::Result<Self> {
        Self::from_sddl_flags("OICI")
    }

    /// Builds `D:P(A;{ace_flags};GA;;;<current user SID>)(A;{ace_flags};GA;;;SY)`.
    pub fn from_sddl_flags(ace_flags: &str) -> io::Result<Self> {
        if !ace_flags.bytes().all(|b| b.is_ascii_uppercase()) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "acl_invalid_ace_flags",
            ));
        }
        let sid = current_user_sid_string()?;
        Self::from_sddl(&format!(
            "D:P(A;{ace_flags};GA;;;{sid})(A;{ace_flags};GA;;;SY)"
        ))
    }

    /// Builds a self-relative Win32 security descriptor from an SDDL string.
    #[expect(
        unsafe_code,
        reason = "Audited Win32 SDDL conversion FFI for owner-only protected DACLs (A-049, R2-E2)."
    )]
    pub fn from_sddl(sddl: &str) -> io::Result<Self> {
        if sddl.is_empty() || sddl.contains('\0') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "acl_invalid_sddl",
            ));
        }
        let wide: Vec<u16> = sddl.encode_utf16().chain(core::iter::once(0)).collect();
        let mut descriptor: *mut c_void = ptr::null_mut();
        // SAFETY: `wide` is a NUL-terminated UTF-16 string that outlives the call; the
        // descriptor out-pointer is valid and the size out-pointer may be null.
        let ok = unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                wide.as_ptr(),
                SDDL_REVISION_1,
                &raw mut descriptor,
                ptr::null_mut(),
            )
        };
        if ok == 0 || descriptor.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            descriptor: descriptor as usize,
        })
    }

    /// Returns the raw `PSECURITY_DESCRIPTOR` pointer, valid while `self` lives.
    pub const fn as_raw_ptr(&self) -> *mut c_void {
        self.descriptor as *mut c_void
    }
}

#[expect(
    unsafe_code,
    reason = "Audited: frees the LocalAlloc'd security descriptor exactly once."
)]
impl Drop for OwnerOnlySecurityDescriptor {
    fn drop(&mut self) {
        if self.descriptor != 0 {
            // SAFETY: `descriptor` came from ConvertStringSecurityDescriptorToSecurityDescriptorW
            // (LocalAlloc) and is freed only here.
            unsafe { LocalFree(self.descriptor as *mut c_void) };
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Audited Win32 OpenProcessToken and GetTokenInformation FFI for current-user SID."
)]
fn current_process_token_user() -> io::Result<Vec<u64>> {
    let mut token: HANDLE = ptr::null_mut();
    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing; `token` is a valid out-pointer.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw mut token) } == 0
        || token.is_null()
    {
        return Err(io::Error::last_os_error());
    }
    let token = OwnedHandle(token);

    let mut needed = 0_u32;
    // SAFETY: a null buffer with length 0 queries only the required byte size.
    unsafe { GetTokenInformation(token.0, TokenUser, ptr::null_mut(), 0, &raw mut needed) };
    let min_bytes = u32::try_from(size_of::<TOKEN_USER>()).unwrap_or(MAX_TOKEN_USER_BYTES);
    if needed < min_bytes || needed > MAX_TOKEN_USER_BYTES {
        return Err(io::Error::other("acl_token_size"));
    }
    let words = (needed as usize).div_ceil(8);
    let mut buf = vec![0_u64; words];
    let byte_len = u32::try_from(words * 8).map_err(|_| io::Error::other("acl_token_size"))?;
    // SAFETY: `buf` is writable, 8-byte aligned, and at least `needed` bytes long.
    let ok = unsafe {
        GetTokenInformation(
            token.0,
            TokenUser,
            buf.as_mut_ptr().cast(),
            byte_len,
            &raw mut needed,
        )
    };
    if ok == 0 || needed < min_bytes {
        return Err(io::Error::last_os_error());
    }
    Ok(buf)
}

#[expect(
    unsafe_code,
    reason = "Audited Win32 NUL-terminated UTF-16 read for LocalAlloc buffers."
)]
fn read_bounded_wide_string(
    wide: *const u16,
    max_units: usize,
    err_tag: &'static str,
) -> io::Result<String> {
    let mut len = 0_usize;
    let mut found_nul = false;
    while len < max_units {
        // SAFETY: `wide` points to a NUL-terminated UTF-16 string returned by Win32.
        if unsafe { *wide.add(len) } == 0 {
            found_nul = true;
            break;
        }
        len += 1;
    }
    if !found_nul || len == 0 {
        return Err(io::Error::other(err_tag));
    }
    // SAFETY: `len` UTF-16 units starting at `wide` were just walked and are initialized.
    String::from_utf16(unsafe { core::slice::from_raw_parts(wide, len) })
        .map_err(|_| io::Error::other(err_tag))
}

/// Returns the current user's SID in string form (`S-1-5-21-...`).
#[expect(
    unsafe_code,
    reason = "Audited Win32 SID-to-string FFI for owner-only protected DACLs."
)]
pub fn current_user_sid_string() -> io::Result<String> {
    static CACHED_SID: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    if let Some(sid) = CACHED_SID.get() {
        return Ok(sid.clone());
    }
    let aligned = current_process_token_user()?;
    // SAFETY: `aligned` holds a valid, 8-byte-aligned `TOKEN_USER` written by `GetTokenInformation`.
    let user = unsafe { &*aligned.as_ptr().cast::<TOKEN_USER>() };
    if user.User.Sid.is_null() {
        return Err(io::Error::other("acl_sid_null"));
    }
    let mut wide: *mut u16 = ptr::null_mut();
    // SAFETY: `user.User.Sid` points into `aligned`, which stays alive; `wide` is a valid out-pointer.
    if unsafe { ConvertSidToStringSidW(user.User.Sid, &raw mut wide) } == 0 || wide.is_null() {
        return Err(io::Error::last_os_error());
    }
    let _guard = OwnedLocalPtr(wide.cast());
    let text = read_bounded_wide_string(wide, MAX_SID_WIDE_LEN, "acl_sid_string")?;
    if !text.starts_with("S-1-") || text.contains([';', '(', ')', '\0']) {
        return Err(io::Error::other("acl_sid_format"));
    }
    Ok(CACHED_SID.get_or_init(|| text).clone())
}

/// Applies an owner-only protected DACL to an already-open Windows file or directory handle.
#[expect(
    unsafe_code,
    reason = "Audited Win32 handle-based owner-only DACL hardening (GetSecurityDescriptorDacl, SetSecurityInfo) (A-049, R2-E2)."
)]
pub fn restrict_handle_owner_only(handle: BorrowedHandle<'_>, is_dir: bool) -> io::Result<()> {
    let security = if is_dir {
        OwnerOnlySecurityDescriptor::for_directory()?
    } else {
        OwnerOnlySecurityDescriptor::new()?
    };
    let mut dacl_present = 0_i32;
    let mut dacl_defaulted = 0_i32;
    let mut dacl: *mut ACL = ptr::null_mut();
    let sd = security.as_raw_ptr();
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
        return Err(io::Error::other("acl_extract"));
    }
    // SAFETY: `handle` is an open handle with `READ_CONTROL | WRITE_DAC` and `dacl` remains valid
    // while `security` lives.
    let status = unsafe {
        SetSecurityInfo(
            handle.as_raw_handle().cast(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            dacl,
            ptr::null_mut(),
        )
    };
    if status != 0 {
        return Err(i32::try_from(status).map_or_else(
            |_| io::Error::other("acl_apply"),
            io::Error::from_raw_os_error,
        ));
    }
    Ok(())
}

/// Applies an owner-only protected DACL (rejecting symlinks/reparse points) on Windows.
#[expect(
    unsafe_code,
    reason = "Audited Win32 no-follow handle open and attribute check for owner-only DACL hardening (A-049, R2-E2)."
)]
pub fn restrict_path_owner_only(path: &Path) -> io::Result<()> {
    let mut wide_path: Vec<u16> = path.as_os_str().encode_wide().collect();
    if wide_path.is_empty() || wide_path.contains(&0) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "acl_path_invalid",
        ));
    }
    wide_path.push(0);

    // SAFETY: `wide_path` is NUL-terminated UTF-16; `FILE_FLAG_OPEN_REPARSE_POINT` prevents following
    // symlinks/junctions while `FILE_FLAG_BACKUP_SEMANTICS` allows opening directories.
    // `READ_CONTROL` is required alongside `WRITE_DAC` by `SetSecurityInfo` when applying
    // `PROTECTED_DACL_SECURITY_INFORMATION`.
    let handle = unsafe {
        CreateFileW(
            wide_path.as_ptr(),
            READ_CONTROL | WRITE_DAC | FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
            ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE || handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    let handle = OwnedHandle(handle);

    // SAFETY: `BY_HANDLE_FILE_INFORMATION` is POD initialized by Win32.
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { core::mem::zeroed() };
    // SAFETY: `handle.0` is live and `info` is a valid out-pointer.
    if unsafe { GetFileInformationByHandle(handle.0, &raw mut info) } == 0 {
        return Err(io::Error::last_os_error());
    }
    if (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "acl_reparse_rejected",
        ));
    }
    let is_dir = (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    // SAFETY: `handle.0` is an open, non-null, valid Win32 handle owned by `handle` for this call.
    let borrowed = unsafe { BorrowedHandle::borrow_raw(handle.0) };
    restrict_handle_owner_only(borrowed, is_dir)
}

#[cfg(test)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 SDDL readback in unit test to assert protected owner-only DACLs."
)]
fn read_dacl_sddl(path: &Path) -> io::Result<String> {
    use windows_sys::Win32::Security::Authorization::{
        ConvertSecurityDescriptorToStringSecurityDescriptorW, GetNamedSecurityInfoW,
    };

    let wide_path: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(core::iter::once(0))
        .collect();
    let mut sd: *mut c_void = ptr::null_mut();
    // SAFETY: `wide_path` is NUL-terminated UTF-16 and `sd` receives a LocalAlloc'd descriptor.
    let status = unsafe {
        GetNamedSecurityInfoW(
            wide_path.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            &raw mut sd,
        )
    };
    if status != 0 || sd.is_null() {
        return Err(io::Error::other("read_dacl_sddl_get"));
    }
    let _sd_guard = OwnedLocalPtr(sd);
    let mut sddl_wide: *mut u16 = ptr::null_mut();
    let mut sddl_len = 0_u32;
    // SAFETY: `sd` is valid until `_sd_guard` drops; out-pointers are valid.
    let ok = unsafe {
        ConvertSecurityDescriptorToStringSecurityDescriptorW(
            sd,
            SDDL_REVISION_1,
            DACL_SECURITY_INFORMATION,
            &raw mut sddl_wide,
            &raw mut sddl_len,
        )
    };
    if ok == 0 || sddl_wide.is_null() {
        return Err(io::Error::last_os_error());
    }
    let _sddl_guard = OwnedLocalPtr(sddl_wide.cast());
    read_bounded_wide_string(sddl_wide, 4096, "read_dacl_sddl_utf16")
}

#[cfg(test)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 SDDL trustee SID canonicalization in unit test."
)]
fn canonicalize_sddl_trustee(trustee: &str) -> io::Result<String> {
    use windows_sys::Win32::Security::Authorization::ConvertStringSidToSidW;

    let wide_trustee: Vec<u16> = trustee.encode_utf16().chain(core::iter::once(0)).collect();
    let mut sid: *mut c_void = ptr::null_mut();
    // SAFETY: `wide_trustee` is NUL-terminated UTF-16 and `sid` receives a LocalAlloc'd SID.
    if unsafe { ConvertStringSidToSidW(wide_trustee.as_ptr(), &raw mut sid) } == 0 || sid.is_null()
    {
        return Err(io::Error::last_os_error());
    }
    let _sid_guard = OwnedLocalPtr(sid);
    let mut wide_sid: *mut u16 = ptr::null_mut();
    // SAFETY: `sid` is valid until `_sid_guard` drops and `wide_sid` is a valid out-pointer.
    if unsafe { ConvertSidToStringSidW(sid, &raw mut wide_sid) } == 0 || wide_sid.is_null() {
        return Err(io::Error::last_os_error());
    }
    let _wide_guard = OwnedLocalPtr(wide_sid.cast());
    read_bounded_wide_string(
        wide_sid,
        MAX_SID_WIDE_LEN,
        "canonicalize_sddl_trustee_utf16",
    )
}

#[cfg(test)]
mod tests;
