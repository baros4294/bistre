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

/// Minimum Mandatory Integrity Level RID (`SECURITY_MANDATORY_MEDIUM_RID`) required for local IPC peers.
#[cfg(any(windows, test))]
pub(crate) const MIN_REQUIRED_INTEGRITY_RID: u32 = 0x2000;

/// Mandatory Integrity Label SACL blocking Low-integrity and `AppContainer` clients at the kernel boundary.
#[cfg(any(windows, test))]
const MEDIUM_INTEGRITY_SACL: &str = "S:(ML;;NW;;;ME)";

/// Builds the owner-only SDDL string (`D:P` protected DACL, optionally paired with a Medium-integrity SACL).
#[cfg(any(windows, test))]
pub(crate) fn owner_only_pipe_sddl(
    sid: &str,
    ace_flags: &str,
    include_medium_sacl: bool,
) -> String {
    if include_medium_sacl {
        format!("D:P(A;{ace_flags};GA;;;{sid})(A;{ace_flags};GA;;;SY){MEDIUM_INTEGRITY_SACL}")
    } else {
        format!("D:P(A;{ace_flags};GA;;;{sid})(A;{ace_flags};GA;;;SY)")
    }
}

/// Pure policy check for Windows named-pipe peers: same user SID, not an `AppContainer`, and
/// integrity level at or above `min_il` (`SECURITY_MANDATORY_MEDIUM_RID`), allowing same-user
/// Medium-vs-High elevation pairs.
#[cfg(any(windows, test))]
pub(crate) const fn peer_identity_allowed(
    same_user: bool,
    is_app_container: bool,
    peer_il: u32,
    min_il: u32,
) -> bool {
    same_user && !is_app_container && peer_il >= min_il
}

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

#[cfg(any(windows, test))]
fn denied(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::DaemonUnavailable, detail)
}

/// Maximum byte size accepted from Win32 `GetTokenInformation` size probes.
#[cfg(any(windows, test))]
const MAX_TOKEN_INFO_BYTES: u32 = 4096;

/// Validates a `GetTokenInformation` byte count and returns `(u64_word_count, aligned_byte_len)`.
#[cfg(any(windows, test))]
fn token_info_buffer_layout(needed_bytes: u32) -> BistreResult<(usize, u32)> {
    if needed_bytes == 0 || needed_bytes > MAX_TOKEN_INFO_BYTES {
        return Err(denied("pipe_token_size"));
    }
    let words = needed_bytes.div_ceil(8);
    let byte_len = words * 8;
    Ok((words as usize, byte_len))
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
    /// Builds `D:P(A;;GA;;;<current user SID>)(A;;GA;;;SY)S:(ML;;NW;;;ME)` for owner-only daemon pipes.
    pub fn new() -> BistreResult<Self> {
        use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;

        let sid = bistre_protocol::win32_acl::current_user_sid_string()
            .map_err(|_| denied("pipe_sid_string"))?;
        let sddl = owner_only_pipe_sddl(&sid, "", true);
        let descriptor = bistre_protocol::win32_acl::OwnerOnlySecurityDescriptor::from_sddl(&sddl)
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

/// Opens `process`'s primary token for read-only security queries.
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 OpenProcessToken FFI for daemon pipe identity (R29, A-032)."
)]
fn open_process_token(
    process: windows_sys::Win32::Foundation::HANDLE,
) -> BistreResult<std::os::windows::io::OwnedHandle> {
    use std::os::windows::io::{FromRawHandle, OwnedHandle};
    use windows_sys::Win32::Security::TOKEN_QUERY;
    use windows_sys::Win32::System::Threading::OpenProcessToken;

    let mut token: windows_sys::Win32::Foundation::HANDLE = core::ptr::null_mut();
    // SAFETY: `process` is a live process handle with query access; `token` is a valid out-pointer.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &raw mut token) } == 0 {
        return Err(denied("pipe_token_open"));
    }
    // SAFETY: `OpenProcessToken` succeeded, returning a valid non-null owned handle.
    Ok(unsafe { OwnedHandle::from_raw_handle(token.cast()) })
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
    let (words, byte_len) = token_info_buffer_layout(needed)?;
    let mut buf = vec![0_u64; words];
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

/// Whether `token` belongs to a sandboxed `AppContainer`.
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

/// Extracts the Mandatory Integrity Level RID (`SECURITY_MANDATORY_*_RID`) from `token`.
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

/// Verifies that `peer_pid` runs as the current user, is not an `AppContainer`, and holds
/// at least `SECURITY_MANDATORY_MEDIUM_RID` integrity (allowing Medium-vs-High elevation pairs).
///
/// Fails closed: any lookup error is an `Err`, which the caller treats as "do not talk".
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 peer token identity, IL, and AppContainer FFI (R29, A-032)."
)]
fn peer_pid_is_trusted_current_user(peer_pid: u32) -> BistreResult<bool> {
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use windows_sys::Win32::Security::{EqualSid, TOKEN_USER, TokenUser};
    use windows_sys::Win32::System::SystemServices::SECURITY_MANDATORY_MEDIUM_RID;
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    // SAFETY: OpenProcess with limited query rights on a PID; null means failure.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, peer_pid) };
    if process.is_null() {
        return Err(denied("pipe_peer_open"));
    }
    // SAFETY: `process` is a non-null owned handle returned by `OpenProcess`.
    let process = unsafe { OwnedHandle::from_raw_handle(process.cast()) };
    let peer_token = open_process_token(process.as_raw_handle().cast())?;
    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing.
    let self_token = open_process_token(unsafe { GetCurrentProcess() })?;

    let theirs = query_token_info(peer_token.as_raw_handle().cast(), TokenUser)?;
    let mine = query_token_info(self_token.as_raw_handle().cast(), TokenUser)?;
    // SAFETY: both buffers hold aligned TOKEN_USER values that stay alive for these reads.
    let same_user = unsafe {
        let ua = &*theirs.as_ptr().cast::<TOKEN_USER>();
        let ub = &*mine.as_ptr().cast::<TOKEN_USER>();
        EqualSid(ua.User.Sid, ub.User.Sid) != 0
    };
    if !same_user {
        return Ok(false);
    }
    let is_app_container = token_is_app_container(peer_token.as_raw_handle().cast())?;
    let peer_il = token_integrity_rid(peer_token.as_raw_handle().cast())?;
    let min_il = u32::try_from(SECURITY_MANDATORY_MEDIUM_RID).unwrap_or(MIN_REQUIRED_INTEGRITY_RID);
    Ok(peer_identity_allowed(
        same_user,
        is_app_container,
        peer_il,
        min_il,
    ))
}

/// Whether the process serving `pipe` runs as the current user at Medium or higher integrity
/// (allowing same-user Medium-vs-High elevation pairs) and is NOT an `AppContainer`.
///
/// Fails closed: any lookup error is an `Err`, which the caller treats as "do not talk".
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 GetNamedPipeServerProcessId FFI for client-side verification (R29, A-032)."
)]
pub fn pipe_server_is_current_user(
    pipe: std::os::windows::io::BorrowedHandle<'_>,
) -> BistreResult<bool> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::System::Pipes::GetNamedPipeServerProcessId;

    let mut server_pid = 0_u32;
    // SAFETY: `pipe` is the live client end of a named pipe; `server_pid` is a valid out-pointer.
    if unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle().cast(), &raw mut server_pid) } == 0
    {
        return Err(denied("pipe_server_pid"));
    }
    peer_pid_is_trusted_current_user(server_pid)
}

/// Whether the client connected to `pipe` runs as the current user at Medium or higher integrity
/// and is NOT an `AppContainer` (server-side defense-in-depth alongside the Medium-IL SACL).
///
/// Fails closed: any lookup error is an `Err`, which the server rejects immediately.
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 GetNamedPipeClientProcessId FFI for server-side peer verification (R29, A-032)."
)]
pub fn pipe_client_is_current_user(
    pipe: std::os::windows::io::BorrowedHandle<'_>,
) -> BistreResult<bool> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::System::Pipes::GetNamedPipeClientProcessId;

    let mut client_pid = 0_u32;
    // SAFETY: `pipe` is the live connected server end of a named pipe; `client_pid` is a valid out-pointer.
    if unsafe { GetNamedPipeClientProcessId(pipe.as_raw_handle().cast(), &raw mut client_pid) } == 0
    {
        return Err(denied("pipe_client_pid"));
    }
    peer_pid_is_trusted_current_user(client_pid)
}

/// Enforces owner-only permissions (`0o700`/`0o600` on Unix, protected DACL on Windows),
/// rejecting symlinks and NTFS reparse points.
pub fn restrict_path_owner_only(path: &std::path::Path) -> BistreResult<()> {
    #[cfg(windows)]
    {
        bistre_protocol::win32_acl::restrict_path_owner_only(path).map_err(|_| denied("acl_apply"))
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let meta = std::fs::symlink_metadata(path)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "acl_stat"))?;
        if meta.file_type().is_symlink() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "acl_symlink_rejected",
            ));
        }
        let mode = if meta.is_dir() { 0o700 } else { 0o600 };
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "acl_apply"))
    }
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

#[cfg(test)]
#[path = "pipe_identity_tests.rs"]
mod tests;

#[cfg(all(test, windows))]
mod win32_tests {
    use super::*;

    #[test]
    #[expect(
        unsafe_code,
        reason = "Audited Win32 GetSecurityDescriptorSacl inspection in unit test."
    )]
    fn owner_only_pipe_security_contains_medium_integrity_sacl() -> BistreResult<()> {
        use windows_sys::Win32::Security::{ACL, GetSecurityDescriptorSacl};

        let sid = bistre_protocol::win32_acl::current_user_sid_string()
            .map_err(|_| denied("pipe_sid_string"))?;
        assert!(sid.starts_with("S-1-"), "{sid}");
        let mut security = OwnerOnlyPipeSecurity::new()?;
        assert!(!security.as_raw_attributes().is_null());

        let mut sacl_present = 0_i32;
        let mut sacl_defaulted = 0_i32;
        let mut sacl: *mut ACL = core::ptr::null_mut();
        // SAFETY: `security.attributes.lpSecurityDescriptor` is a valid security descriptor owned by `security`.
        let ok = unsafe {
            GetSecurityDescriptorSacl(
                security.attributes.lpSecurityDescriptor,
                &raw mut sacl_present,
                &raw mut sacl,
                &raw mut sacl_defaulted,
            )
        };
        assert_ne!(ok, 0);
        assert_ne!(sacl_present, 0);
        assert!(!sacl.is_null());
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn current_process_passes_peer_pid_verification() -> BistreResult<()> {
        assert!(peer_pid_is_trusted_current_user(std::process::id())?);
        assert!(peer_pid_is_trusted_current_user(0).is_err());
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn token_helpers_reject_null_handle() {
        use windows_sys::Win32::Security::TokenUser;

        assert!(open_process_token(core::ptr::null_mut()).is_err());
        assert!(query_token_info(core::ptr::null_mut(), TokenUser).is_err());
    }

    #[cfg(windows)]
    #[test]
    #[expect(
        unsafe_code,
        reason = "Audited Win32 CreateNamedPipeW/ConnectNamedPipe in live pipe identity unit test."
    )]
    fn live_named_pipe_pair_verifies_server_and_client_are_current_user() -> BistreResult<()> {
        use std::os::windows::io::{AsHandle, AsRawHandle, FromRawHandle, OwnedHandle};
        use windows_sys::Win32::Foundation::{
            ERROR_PIPE_CONNECTED, GetLastError, INVALID_HANDLE_VALUE,
        };
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_ACCESS_DUPLEX,
        };
        use windows_sys::Win32::System::Pipes::{
            ConnectNamedPipe, CreateNamedPipeW, PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_TYPE_BYTE, PIPE_WAIT,
        };

        let pipe_name = format!(r"\\.\pipe\bistre-pipe-identity-test-{}", std::process::id());
        let wide_name: Vec<u16> = pipe_name
            .encode_utf16()
            .chain(core::iter::once(0))
            .collect();
        let mut security = OwnerOnlyPipeSecurity::new()?;
        // SAFETY: `wide_name` is NUL-terminated UTF-16 and `security` outlives the call.
        let raw_server = unsafe {
            CreateNamedPipeW(
                wide_name.as_ptr(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                1,
                4096,
                4096,
                0,
                security.as_raw_attributes().cast(),
            )
        };
        assert_ne!(raw_server, INVALID_HANDLE_VALUE);
        // SAFETY: `raw_server` is a valid owned handle returned by `CreateNamedPipeW`.
        let server = unsafe { OwnedHandle::from_raw_handle(raw_server.cast()) };
        let client = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&pipe_name)
            .map_err(|_| denied("pipe_test_client_open"))?;
        // SAFETY: `server` is a live named-pipe server handle; client is already connected.
        let connected =
            unsafe { ConnectNamedPipe(server.as_raw_handle().cast(), core::ptr::null_mut()) };
        // SAFETY: `GetLastError` reads thread-local Win32 error state.
        assert!(connected != 0 || unsafe { GetLastError() } == ERROR_PIPE_CONNECTED);
        assert!(pipe_server_is_current_user(client.as_handle())?);
        assert!(pipe_client_is_current_user(server.as_handle())?);
        let non_pipe = tempfile::tempfile().map_err(|_| denied("pipe_test_tempfile"))?;
        assert!(pipe_server_is_current_user(non_pipe.as_handle()).is_err());
        assert!(pipe_client_is_current_user(non_pipe.as_handle()).is_err());
        Ok(())
    }
}
