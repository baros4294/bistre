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

#[cfg(windows)]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

#[cfg(windows)]
fn denied(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::DaemonUnavailable, detail)
}

/// A self-relative security descriptor granting the pipe to the current user and `SYSTEM`.
#[cfg(windows)]
pub struct OwnerOnlyPipeSecurity {
    /// `PSECURITY_DESCRIPTOR` from `LocalAlloc`, freed exactly once in `Drop`.
    descriptor: usize,
    /// Boxed so the pointer handed to the kernel stays stable for this value's lifetime.
    attributes: Box<windows_sys::Win32::Security::SECURITY_ATTRIBUTES>,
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
// kernel; it is freed once, in `Drop`.
unsafe impl Send for OwnerOnlyPipeSecurity {}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 token/SDDL FFI for owner-only daemon pipes (R29, ADR-0003)."
)]
impl OwnerOnlyPipeSecurity {
    /// Builds `D:P(A;;GA;;;<current user SID>)(A;;GA;;;SY)S:(ML;;NW;;;ME)` for named pipes.
    pub fn new() -> BistreResult<Self> {
        Self::build("", true)
    }

    pub(crate) fn from_sddl_flags(ace_flags: &str) -> BistreResult<Self> {
        Self::build(ace_flags, false)
    }

    fn build(ace_flags: &str, include_medium_sacl: bool) -> BistreResult<Self> {
        use windows_sys::Win32::Security::Authorization::{
            ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
        };
        use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;

        let sid = current_user_sid_string()?;
        let sddl: Vec<u16> = owner_only_pipe_sddl(&sid, ace_flags, include_medium_sacl)
            .encode_utf16()
            .chain(core::iter::once(0))
            .collect();
        let mut descriptor: *mut core::ffi::c_void = core::ptr::null_mut();
        // SAFETY: `sddl` is a NUL-terminated UTF-16 string that outlives the call; the
        // descriptor out-pointer is valid and the size out-pointer may be null.
        let ok = unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                sddl.as_ptr(),
                SDDL_REVISION_1,
                &raw mut descriptor,
                core::ptr::null_mut(),
            )
        };
        if ok == 0 || descriptor.is_null() {
            return Err(denied("pipe_security_descriptor"));
        }
        let len = u32::try_from(size_of::<SECURITY_ATTRIBUTES>())
            .map_err(|_| denied("pipe_security_descriptor"))?;
        Ok(Self {
            descriptor: descriptor as usize,
            attributes: Box::new(SECURITY_ATTRIBUTES {
                nLength: len,
                lpSecurityDescriptor: descriptor,
                bInheritHandle: 0,
            }),
        })
    }

    /// The `SECURITY_ATTRIBUTES*` for `CreateNamedPipeW`, valid while `self` lives.
    pub fn as_raw_attributes(&mut self) -> *mut core::ffi::c_void {
        (&raw mut *self.attributes).cast()
    }
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited: frees the LocalAlloc'd security descriptor exactly once (R29)."
)]
impl Drop for OwnerOnlyPipeSecurity {
    fn drop(&mut self) {
        use windows_sys::Win32::Foundation::LocalFree;
        // SAFETY: `descriptor` came from ConvertStringSecurityDescriptorToSecurityDescriptorW
        // (LocalAlloc) and is freed only here.
        unsafe { LocalFree(self.descriptor as *mut core::ffi::c_void) };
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

/// The `TOKEN_USER` of `process`'s primary token, in an 8-byte-aligned buffer.
#[cfg(windows)]
fn token_user(process: windows_sys::Win32::Foundation::HANDLE) -> BistreResult<Vec<u64>> {
    use windows_sys::Win32::Security::TokenUser;
    let token = open_process_token(process)?;
    query_token_info(token.0, TokenUser)
}

/// The current user's SID in string form (`S-1-5-21-...`).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 SID-to-string FFI for the owner-only pipe DACL (R29)."
)]
fn current_user_sid_string() -> BistreResult<String> {
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Authorization::ConvertSidToStringSidW;
    use windows_sys::Win32::Security::TOKEN_USER;
    use windows_sys::Win32::System::Threading::GetCurrentProcess;

    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing.
    let aligned = token_user(unsafe { GetCurrentProcess() })?;
    // SAFETY: the buffer holds a TOKEN_USER written by GetTokenInformation and is aligned.
    let user = unsafe { &*aligned.as_ptr().cast::<TOKEN_USER>() };
    let mut wide: *mut u16 = core::ptr::null_mut();
    // SAFETY: `user.User.Sid` points into `aligned`, which is alive; `wide` is a valid out-pointer.
    if unsafe { ConvertSidToStringSidW(user.User.Sid, &raw mut wide) } == 0 || wide.is_null() {
        return Err(denied("pipe_sid_string"));
    }
    let mut len = 0_usize;
    // SAFETY: ConvertSidToStringSidW returns a NUL-terminated UTF-16 string.
    while unsafe { *wide.add(len) } != 0 && len < 256 {
        len += 1;
    }
    // SAFETY: `len` UTF-16 units starting at `wide` were just walked and are initialized.
    let text = String::from_utf16(unsafe { core::slice::from_raw_parts(wide, len) })
        .map_err(|_| denied("pipe_sid_string"));
    // SAFETY: the string was allocated by ConvertSidToStringSidW with LocalAlloc.
    unsafe { LocalFree(wide.cast()) };
    text
}

/// Verifies that `peer_pid` runs as the current user, is not an `AppContainer`, and holds
/// at least `SECURITY_MANDATORY_MEDIUM_RID` integrity (allowing Medium-vs-High elevation pairs).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 peer token identity, IL, and AppContainer FFI (R29, A-032)."
)]
fn peer_pid_is_trusted_current_user(peer_pid: u32) -> BistreResult<bool> {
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
    let process = OwnedHandle(process);
    let peer_token = open_process_token(process.0)?;
    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing.
    let self_token = open_process_token(unsafe { GetCurrentProcess() })?;

    let theirs = query_token_info(peer_token.0, TokenUser)?;
    let mine = query_token_info(self_token.0, TokenUser)?;
    // SAFETY: both buffers hold aligned TOKEN_USER values that stay alive for these reads.
    let same_user = unsafe {
        let ua = &*theirs.as_ptr().cast::<TOKEN_USER>();
        let ub = &*mine.as_ptr().cast::<TOKEN_USER>();
        EqualSid(ua.User.Sid, ub.User.Sid) != 0
    };
    if !same_user {
        return Ok(false);
    }
    let is_app_container = token_is_app_container(peer_token.0)?;
    let peer_il = token_integrity_rid(peer_token.0)?;
    let min_il = u32::try_from(SECURITY_MANDATORY_MEDIUM_RID).unwrap_or(MIN_REQUIRED_INTEGRITY_RID);
    Ok(peer_identity_allowed(
        same_user,
        is_app_container,
        peer_il,
        min_il,
    ))
}

/// Whether the process serving `pipe` runs as the current user at Medium or higher integrity
/// (allowing same-user Medium-vs-High elevation pairs) and is NOT an `AppContainer` (`A-032`).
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

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 handle-based owner-only DACL hardening (SetSecurityInfo, CreateFileW, GetFileInformationByHandle) (R2-E2)."
)]
#[path = "pipe_identity_win32.rs"]
mod win32;

#[cfg(windows)]
pub(crate) use win32::restrict_handle_owner_only;
#[cfg(windows)]
pub use win32::restrict_path_owner_only;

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

        let sid = current_user_sid_string()?;
        assert!(sid.starts_with("S-1-"), "{sid}");
        let mut security = OwnerOnlyPipeSecurity::new()?;
        assert!(!security.as_raw_attributes().is_null());

        let mut sacl_present = 0_i32;
        let mut sacl_defaulted = 0_i32;
        let mut sacl: *mut ACL = core::ptr::null_mut();
        // SAFETY: `security.descriptor` is a valid security descriptor owned by `security`.
        let ok = unsafe {
            GetSecurityDescriptorSacl(
                security.descriptor as *mut core::ffi::c_void,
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
