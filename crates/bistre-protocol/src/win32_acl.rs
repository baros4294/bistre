//! Audited Win32 owner-only protected DACL helpers (`A-049`, `R2-E2`).
//!
//! Grants access exclusively to the signed-in user SID and `SYSTEM` with inheritance disabled
//! (`D:P(...)`), adding `OICI` inheritance flags on directories and rejecting symlinks or
//! NTFS reparse points via `FILE_FLAG_OPEN_REPARSE_POINT`.

use core::ffi::c_void;
use core::fmt;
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
        // SAFETY: `descriptor` came from ConvertStringSecurityDescriptorToSecurityDescriptorW
        // (LocalAlloc) and is freed only here.
        unsafe { LocalFree(self.descriptor as *mut c_void) };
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
    if needed == 0 || needed > 4096 {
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
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(buf)
}

/// Returns the current user's SID in string form (`S-1-5-21-...`).
#[expect(
    unsafe_code,
    reason = "Audited Win32 SID-to-string FFI for owner-only protected DACLs."
)]
pub fn current_user_sid_string() -> io::Result<String> {
    let aligned = current_process_token_user()?;
    // SAFETY: `aligned` holds a valid, 8-byte-aligned `TOKEN_USER` written by `GetTokenInformation`.
    let user = unsafe { &*aligned.as_ptr().cast::<TOKEN_USER>() };
    let mut wide: *mut u16 = ptr::null_mut();
    // SAFETY: `user.User.Sid` points into `aligned`, which stays alive; `wide` is a valid out-pointer.
    if unsafe { ConvertSidToStringSidW(user.User.Sid, &raw mut wide) } == 0 || wide.is_null() {
        return Err(io::Error::last_os_error());
    }
    let mut len = 0_usize;
    // SAFETY: `ConvertSidToStringSidW` returns a NUL-terminated UTF-16 string.
    while unsafe { *wide.add(len) } != 0 && len < 256 {
        len += 1;
    }
    // SAFETY: `len` UTF-16 units starting at `wide` were just walked and are initialized.
    let text = String::from_utf16(unsafe { core::slice::from_raw_parts(wide, len) })
        .map_err(|_| io::Error::other("acl_sid_string"));
    // SAFETY: `wide` was allocated by `ConvertSidToStringSidW` with `LocalAlloc`.
    unsafe { LocalFree(wide.cast()) };
    text
}

/// Applies an owner-only protected DACL to an already-open Windows file or directory handle (`R2-E2`).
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

/// Applies an owner-only protected DACL (rejecting symlinks/reparse points) on Windows (`A-049`, `R2-E2`).
#[expect(
    unsafe_code,
    reason = "Audited Win32 no-follow handle open and attribute check for owner-only DACL hardening (A-049, R2-E2)."
)]
pub fn restrict_path_owner_only(path: &Path) -> io::Result<()> {
    let mut wide_path: Vec<u16> = path.as_os_str().encode_wide().collect();
    if wide_path.contains(&0) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "acl_path_contains_nul",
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
mod tests {
    use super::*;
    use crate::atomic_io::{
        atomic_write_bytes, atomic_write_bytes_private, ensure_private_dir,
        restrict_file_permissions,
    };
    use windows_sys::Win32::Security::Authorization::{
        ConvertSecurityDescriptorToStringSecurityDescriptorW, ConvertStringSidToSidW,
        GetNamedSecurityInfoW,
    };

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[expect(
        unsafe_code,
        reason = "Audited Win32 SDDL readback in unit test to assert protected owner-only DACLs."
    )]
    fn read_dacl_sddl(path: &Path) -> io::Result<String> {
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
        let mut sddl_wide: *mut u16 = ptr::null_mut();
        let mut sddl_len = 0_u32;
        // SAFETY: `sd` is valid until `LocalFree` below; out-pointers are valid.
        let ok = unsafe {
            ConvertSecurityDescriptorToStringSecurityDescriptorW(
                sd,
                SDDL_REVISION_1,
                DACL_SECURITY_INFORMATION,
                &raw mut sddl_wide,
                &raw mut sddl_len,
            )
        };
        // SAFETY: `sd` was allocated by `GetNamedSecurityInfoW` with `LocalAlloc`.
        unsafe { LocalFree(sd) };
        if ok == 0 || sddl_wide.is_null() {
            return Err(io::Error::last_os_error());
        }
        let mut len = 0_usize;
        // SAFETY: `sddl_wide` is NUL-terminated UTF-16.
        while unsafe { *sddl_wide.add(len) } != 0 && len < 4096 {
            len += 1;
        }
        // SAFETY: `len` UTF-16 units starting at `sddl_wide` were just walked.
        let text = String::from_utf16(unsafe { core::slice::from_raw_parts(sddl_wide, len) })
            .map_err(|_| io::Error::other("read_dacl_sddl_utf16"));
        // SAFETY: `sddl_wide` was allocated with `LocalAlloc`.
        unsafe { LocalFree(sddl_wide.cast()) };
        text
    }

    #[expect(
        unsafe_code,
        reason = "Audited Win32 SDDL trustee SID canonicalization in unit test."
    )]
    fn canonicalize_sddl_trustee(trustee: &str) -> io::Result<String> {
        let wide_trustee: Vec<u16> = trustee.encode_utf16().chain(core::iter::once(0)).collect();
        let mut sid: *mut c_void = ptr::null_mut();
        // SAFETY: `wide_trustee` is NUL-terminated UTF-16 and `sid` receives a LocalAlloc'd SID.
        if unsafe { ConvertStringSidToSidW(wide_trustee.as_ptr(), &raw mut sid) } == 0
            || sid.is_null()
        {
            return Err(io::Error::last_os_error());
        }
        let mut wide_sid: *mut u16 = ptr::null_mut();
        // SAFETY: `sid` is valid until `LocalFree` below and `wide_sid` is a valid out-pointer.
        let ok = unsafe { ConvertSidToStringSidW(sid, &raw mut wide_sid) };
        // SAFETY: `sid` was allocated by `ConvertStringSidToSidW` with `LocalAlloc`.
        unsafe { LocalFree(sid) };
        if ok == 0 || wide_sid.is_null() {
            return Err(io::Error::last_os_error());
        }
        let mut len = 0_usize;
        // SAFETY: `ConvertSidToStringSidW` returns a NUL-terminated UTF-16 string.
        while unsafe { *wide_sid.add(len) } != 0 && len < 256 {
            len += 1;
        }
        // SAFETY: `len` UTF-16 units starting at `wide_sid` were just walked and are initialized.
        let text = String::from_utf16(unsafe { core::slice::from_raw_parts(wide_sid, len) })
            .map_err(|_| io::Error::other("canonicalize_sddl_trustee_utf16"));
        // SAFETY: `wide_sid` was allocated by `ConvertSidToStringSidW` with `LocalAlloc`.
        unsafe { LocalFree(wide_sid.cast()) };
        text
    }

    fn assert_owner_only_protected_dacl(
        sddl: &str,
        user_sid: &str,
        expect_oici: bool,
    ) -> io::Result<()> {
        assert!(
            sddl.starts_with("D:P"),
            "expected protected DACL (D:P), got: {sddl}"
        );
        let aces: Vec<&str> = sddl
            .split('(')
            .skip(1)
            .filter_map(|part| part.strip_suffix(')'))
            .collect();
        if expect_oici {
            // NTFS may store `(A;OICI;GA;;;SID)` as a single `(A;OICI;FA;;;SID)` ACE or split it
            // into `(A;;FA;;;SID)` + `(A;OICIIO;GA;;;SID)`, yielding 2 or 4 ACEs for 2 trustees.
            assert!(
                aces.len() == 2 || aces.len() == 4,
                "expected 2 or 4 directory ACEs, got {}: {sddl}",
                aces.len()
            );
        } else {
            assert_eq!(aces.len(), 2, "expected exactly 2 file ACEs, got: {sddl}");
        }
        let mut saw_user = false;
        let mut saw_system = false;
        let mut saw_user_oici = false;
        let mut saw_system_oici = false;
        for ace in aces {
            let fields: Vec<&str> = ace.split(';').collect();
            assert_eq!(fields.len(), 6, "unexpected ACE format: {ace}");
            assert_eq!(
                fields.first().copied(),
                Some("A"),
                "expected allow ACE: {ace}"
            );
            let flags = fields.get(1).copied().unwrap_or("");
            let has_oici = flags.contains("OI") && flags.contains("CI");
            let trustee = fields.get(5).copied();
            let is_system = trustee == Some("SY");
            let canonical_trustee = match trustee {
                Some(raw) if !is_system && raw != user_sid => Some(canonicalize_sddl_trustee(raw)?),
                _ => None,
            };
            let is_user =
                trustee == Some(user_sid) || canonical_trustee.as_deref() == Some(user_sid);
            assert!(
                is_user || is_system,
                "unexpected trustee SID {trustee:?} (resolved {canonical_trustee:?}, expected {user_sid} or SY) in {sddl}"
            );
            if is_user {
                saw_user = true;
                saw_user_oici |= has_oici;
            } else {
                saw_system = true;
                saw_system_oici |= has_oici;
            }
        }
        assert!(saw_user, "missing current user SID {user_sid} in {sddl}");
        assert!(saw_system, "missing SYSTEM (SY) ACE in {sddl}");
        if expect_oici {
            assert!(
                saw_user_oici,
                "missing OICI inheritance flags for user SID {user_sid} in {sddl}"
            );
            assert!(
                saw_system_oici,
                "missing OICI inheritance flags for SYSTEM (SY) in {sddl}"
            );
        }
        Ok(())
    }

    #[test]
    fn ensure_private_dir_and_file_helpers_apply_protected_owner_only_dacl() -> TestResult {
        let tmp = tempfile::tempdir()?;
        let sid = current_user_sid_string()?;

        let priv_dir = tmp.path().join("private_dir");
        ensure_private_dir(&priv_dir)?;
        let dir_sddl = read_dacl_sddl(&priv_dir)?;
        assert_owner_only_protected_dacl(&dir_sddl, &sid, true)?;

        let plain_file = priv_dir.join("plain.dat");
        atomic_write_bytes(&plain_file, b"hello")?;
        restrict_file_permissions(&plain_file)?;
        let file_sddl = read_dacl_sddl(&plain_file)?;
        assert_owner_only_protected_dacl(&file_sddl, &sid, false)?;

        let atomic_priv = priv_dir.join("secret.dat");
        atomic_write_bytes_private(&atomic_priv, b"secret")?;
        let atomic_sddl = read_dacl_sddl(&atomic_priv)?;
        assert_owner_only_protected_dacl(&atomic_sddl, &sid, false)?;
        Ok(())
    }

    #[test]
    fn acl_helpers_reject_reparse_points_without_following() -> TestResult {
        let tmp = tempfile::tempdir()?;
        let real_dir = tmp.path().join("real_dir");
        std::fs::create_dir_all(&real_dir)?;
        let real_file = tmp.path().join("real_file.txt");
        atomic_write_bytes(&real_file, b"target")?;

        let dir_link = tmp.path().join("dir_link");
        match std::os::windows::fs::symlink_dir(&real_dir, &dir_link) {
            Ok(()) => {
                let err = ensure_private_dir(&dir_link).err();
                assert_eq!(
                    err.as_ref().map(io::Error::kind),
                    Some(io::ErrorKind::PermissionDenied)
                );
            }
            Err(err)
                if err.kind() == io::ErrorKind::PermissionDenied
                    || err.raw_os_error() == Some(1314) => {}
            Err(err) => return Err(err.into()),
        }

        let file_link = tmp.path().join("file_link.txt");
        match std::os::windows::fs::symlink_file(&real_file, &file_link) {
            Ok(()) => {
                let err = restrict_file_permissions(&file_link).err();
                assert_eq!(
                    err.as_ref().map(io::Error::kind),
                    Some(io::ErrorKind::PermissionDenied)
                );
            }
            Err(err)
                if err.kind() == io::ErrorKind::PermissionDenied
                    || err.raw_os_error() == Some(1314) => {}
            Err(err) => return Err(err.into()),
        }
        Ok(())
    }
}
