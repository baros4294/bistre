//! Audited identity checks for the local daemon IPC channel (ADR-0003).
//!
//! The daemon endpoint name is derived from the data directory, so another local user can
//! predict it. Two checks keep the channel private to the signed-in user:
//! - **Server**: [`OwnerOnlyPipeSecurity`] is a security descriptor that grants the pipe only
//!   to the current user and `SYSTEM` (protected DACL, so nothing is inherited), passed to
//!   every pipe instance the daemon creates.
//! - **Client**: [`pipe_server_is_current_user`] asks the kernel which process serves the pipe
//!   and compares that process's user SID with ours, so a pipe squatted by another account is
//!   refused before any request (and its steering text) is written. On Unix,
//!   [`current_uid`] lets the client compare the socket peer's uid.

#[cfg(windows)]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

#[cfg(windows)]
fn denied(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::DaemonUnavailable, detail)
}

/// A self-relative security descriptor granting the pipe to the current user and `SYSTEM`.
#[cfg(windows)]
pub struct OwnerOnlyPipeSecurity {
    /// Boxed so the pointer handed to the kernel stays stable for this value's lifetime.
    attributes: Box<windows_sys::Win32::Security::SECURITY_ATTRIBUTES>,
    /// Owned `PSECURITY_DESCRIPTOR` freed in `OwnerOnlySecurityDescriptor::drop`.
    _descriptor: bistre_protocol::win32_acl::OwnerOnlySecurityDescriptor,
}

#[cfg(windows)]
impl core::fmt::Debug for OwnerOnlyPipeSecurity {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("OwnerOnlyPipeSecurity")
            .finish_non_exhaustive()
    }
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited: the owned security descriptor is immutable and freed once (R29)."
)]
// SAFETY: the descriptor is an immutable heap block owned by this value and only read by the
// kernel; it is freed once, in `OwnerOnlySecurityDescriptor::drop`.
unsafe impl Send for OwnerOnlyPipeSecurity {}

#[cfg(windows)]
impl OwnerOnlyPipeSecurity {
    /// Builds `D:P(A;;GA;;;<current user SID>)(A;;GA;;;SY)` for owner-only daemon pipes.
    pub fn new() -> BistreResult<Self> {
        use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;

        let descriptor = bistre_protocol::win32_acl::OwnerOnlySecurityDescriptor::new()
            .map_err(|_| denied("pipe_security_descriptor"))?;
        let len = u32::try_from(size_of::<SECURITY_ATTRIBUTES>())
            .map_err(|_| denied("pipe_security_descriptor"))?;
        let raw_sd = descriptor.as_raw_ptr();
        Ok(Self {
            attributes: Box::new(SECURITY_ATTRIBUTES {
                nLength: len,
                lpSecurityDescriptor: raw_sd,
                bInheritHandle: 0,
            }),
            _descriptor: descriptor,
        })
    }

    /// The `SECURITY_ATTRIBUTES*` for `CreateNamedPipeW`, valid while `self` lives.
    pub fn as_raw_attributes(&mut self) -> *mut core::ffi::c_void {
        (&raw mut *self.attributes).cast()
    }
}

/// Owned Win32 `HANDLE`, closed on drop.
#[cfg(windows)]
struct OwnedHandle(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited: closes an owned Win32 handle exactly once."
)]
impl Drop for OwnedHandle {
    fn drop(&mut self) {
        // SAFETY: the handle was returned open by OpenProcess/OpenProcessToken and is owned here.
        unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
    }
}

/// Opens `process`'s primary token for read-only security queries.
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 OpenProcessToken FFI for daemon pipe identity (R29, A-032)."
)]
fn open_process_token(
    process: windows_sys::Win32::Foundation::HANDLE,
) -> BistreResult<OwnedHandle> {
    use windows_sys::Win32::Security::TOKEN_QUERY;
    use windows_sys::Win32::System::Threading::OpenProcessToken;

    let mut token: windows_sys::Win32::Foundation::HANDLE = core::ptr::null_mut();
    // SAFETY: `process` is a live process handle with query access; `token` is a valid out-pointer.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &raw mut token) } == 0 || token.is_null() {
        return Err(denied("pipe_token_open"));
    }
    Ok(OwnedHandle(token))
}

/// Queries a variable-sized `TOKEN_INFORMATION_CLASS` into an 8-byte-aligned buffer.
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 GetTokenInformation FFI for daemon pipe identity (R29, A-032)."
)]
fn query_token_info(
    token: windows_sys::Win32::Foundation::HANDLE,
    class: windows_sys::Win32::Security::TOKEN_INFORMATION_CLASS,
) -> BistreResult<Vec<u64>> {
    use windows_sys::Win32::Security::GetTokenInformation;

    let mut needed = 0_u32;
    // SAFETY: a null buffer with length 0 asks only for the required size.
    unsafe { GetTokenInformation(token, class, core::ptr::null_mut(), 0, &raw mut needed) };
    if needed == 0 || needed > 4096 {
        return Err(denied("pipe_token_size"));
    }
    let words = (needed as usize).div_ceil(8);
    let mut buf = vec![0_u64; words];
    let byte_len = u32::try_from(words * 8).map_err(|_| denied("pipe_token_size"))?;
    // SAFETY: `buf` is writable, 8-byte aligned, and at least `needed` bytes long.
    let ok = unsafe {
        GetTokenInformation(
            token,
            class,
            buf.as_mut_ptr().cast(),
            byte_len,
            &raw mut needed,
        )
    };
    if ok == 0 {
        return Err(denied("pipe_token_query"));
    }
    Ok(buf)
}

/// Whether `token` belongs to a sandboxed `AppContainer` (`A-032`).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 TokenIsAppContainer query (A-032)."
)]
fn token_is_app_container(token: windows_sys::Win32::Foundation::HANDLE) -> BistreResult<bool> {
    use windows_sys::Win32::Security::{GetTokenInformation, TokenIsAppContainer};

    let mut is_app_container = 0_u32;
    let mut returned = 0_u32;
    let byte_len = u32::try_from(size_of::<u32>()).map_err(|_| denied("pipe_token_size"))?;
    // SAFETY: `is_app_container` is a valid 4-byte out-buffer matching `TokenIsAppContainer`.
    let ok = unsafe {
        GetTokenInformation(
            token,
            TokenIsAppContainer,
            (&raw mut is_app_container).cast(),
            byte_len,
            &raw mut returned,
        )
    };
    if ok == 0 {
        return Err(denied("pipe_appcontainer_query"));
    }
    Ok(is_app_container != 0)
}

/// Extracts the Mandatory Integrity Level RID (`SECURITY_MANDATORY_*_RID`) from `token` (`A-032`).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 TokenIntegrityLevel SID sub-authority query (A-032)."
)]
fn token_integrity_rid(token: windows_sys::Win32::Foundation::HANDLE) -> BistreResult<u32> {
    use windows_sys::Win32::Security::{
        GetSidSubAuthority, GetSidSubAuthorityCount, TOKEN_MANDATORY_LABEL, TokenIntegrityLevel,
    };

    let aligned = query_token_info(token, TokenIntegrityLevel)?;
    // SAFETY: `aligned` holds a valid `TOKEN_MANDATORY_LABEL` written by `GetTokenInformation`.
    let sid = unsafe {
        (*aligned.as_ptr().cast::<TOKEN_MANDATORY_LABEL>())
            .Label
            .Sid
    };
    if sid.is_null() {
        return Err(denied("pipe_integrity_sid"));
    }
    // SAFETY: `sid` is a valid SID pointer owned by `aligned`.
    let count_ptr = unsafe { GetSidSubAuthorityCount(sid) };
    if count_ptr.is_null() {
        return Err(denied("pipe_integrity_sid"));
    }
    // SAFETY: `count_ptr` is non-null and points into the initialized SID header inside `aligned`.
    let count = u32::from(unsafe { *count_ptr });
    let last_idx = count
        .checked_sub(1)
        .ok_or_else(|| denied("pipe_integrity_sid"))?;
    // SAFETY: `last_idx < count` for the live SID inside `aligned`.
    let rid_ptr = unsafe { GetSidSubAuthority(sid, last_idx) };
    if rid_ptr.is_null() {
        return Err(denied("pipe_integrity_sid"));
    }
    // SAFETY: `rid_ptr` is non-null and points to the integrity RID inside `aligned`.
    Ok(unsafe { *rid_ptr })
}

/// Whether the process serving `pipe` runs as the current user at a matching Medium/High+
/// integrity level and is NOT a sandboxed `AppContainer` (`A-032`).
///
/// Fails closed: any lookup error is an `Err`, which the caller treats as "do not talk".
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 named-pipe server identity, IL, and AppContainer FFI (R29, A-032)."
)]
pub fn pipe_server_is_current_user(
    pipe: std::os::windows::io::BorrowedHandle<'_>,
) -> BistreResult<bool> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Security::{EqualSid, TOKEN_USER, TokenUser};
    use windows_sys::Win32::System::Pipes::GetNamedPipeServerProcessId;
    use windows_sys::Win32::System::SystemServices::SECURITY_MANDATORY_MEDIUM_RID;
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    let mut server_pid = 0_u32;
    // SAFETY: `pipe` is the live client end of a named pipe; `server_pid` is a valid out-pointer.
    if unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle().cast(), &raw mut server_pid) } == 0
    {
        return Err(denied("pipe_server_pid"));
    }
    // SAFETY: OpenProcess with limited query rights on a PID; null means failure.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, server_pid) };
    if process.is_null() {
        return Err(denied("pipe_server_open"));
    }
    let process = OwnedHandle(process);
    let server_token = open_process_token(process.0)?;
    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing.
    let client_token = open_process_token(unsafe { GetCurrentProcess() })?;

    let theirs = query_token_info(server_token.0, TokenUser)?;
    let mine = query_token_info(client_token.0, TokenUser)?;
    // SAFETY: both buffers hold aligned TOKEN_USER values that stay alive for these reads.
    let same_user = unsafe {
        let ua = &*theirs.as_ptr().cast::<TOKEN_USER>();
        let ub = &*mine.as_ptr().cast::<TOKEN_USER>();
        EqualSid(ua.User.Sid, ub.User.Sid) != 0
    };
    if !same_user {
        return Ok(false);
    }
    if token_is_app_container(server_token.0)? {
        return Ok(false);
    }
    let server_il = token_integrity_rid(server_token.0)?;
    let client_il = token_integrity_rid(client_token.0)?;
    let min_il = u32::try_from(SECURITY_MANDATORY_MEDIUM_RID).unwrap_or(0x2000);
    Ok(server_il == client_il && server_il >= min_il)
}

/// Applies an owner-only protected DACL to an already-open Windows handle (`R2-E2`).
#[cfg(windows)]
pub(crate) fn restrict_handle_owner_only(
    handle: std::os::windows::io::BorrowedHandle<'_>,
    is_dir: bool,
) -> BistreResult<()> {
    bistre_protocol::win32_acl::restrict_handle_owner_only(handle, is_dir)
        .map_err(|_| denied("acl_apply"))
}

/// Applies an owner-only protected DACL (rejecting symlinks/reparse points) on Windows (`A-049`, `R2-E2`).
#[cfg(windows)]
pub fn restrict_path_owner_only(path: &std::path::Path) -> BistreResult<()> {
    bistre_protocol::win32_acl::restrict_path_owner_only(path).map_err(|_| denied("acl_apply"))
}

/// Enforces `0o700` (directories) or `0o600` (files) on Unix, rejecting symlinks (`A-049`, `R2-E2`).
#[cfg(unix)]
pub fn restrict_path_owner_only(path: &std::path::Path) -> bistre_protocol::BistreResult<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let meta = std::fs::symlink_metadata(path).map_err(|_| {
        bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::InternalError,
            "acl_stat",
        )
    })?;
    if meta.file_type().is_symlink() {
        return Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::InternalError,
            "acl_symlink_rejected",
        ));
    }
    let mode = if meta.is_dir() { 0o700 } else { 0o600 };
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).map_err(|_| {
        bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::InternalError,
            "acl_apply",
        )
    })
}

/// The calling process's real user id (Unix), for comparing a socket peer's credentials.
#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "Audited: getuid has no preconditions and cannot fail."
)]
pub fn current_uid() -> u32 {
    // SAFETY: getuid takes no arguments, has no preconditions, and always succeeds.
    unsafe { libc::getuid() }
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    #[test]
    fn the_owner_only_descriptor_names_the_current_user() -> BistreResult<()> {
        let sid = bistre_protocol::win32_acl::current_user_sid_string()
            .map_err(|_| denied("pipe_sid_string"))?;
        assert!(sid.starts_with("S-1-"), "{sid}");
        let mut security = OwnerOnlyPipeSecurity::new()?;
        assert!(!security.as_raw_attributes().is_null());
        Ok(())
    }
}
