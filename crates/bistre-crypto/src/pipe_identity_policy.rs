//! Pure-safe Windows named-pipe SDDL, SID, token-buffer, and peer-integrity policy helpers.

#[cfg(any(windows, test))]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Minimum Mandatory Integrity Level RID (`SECURITY_MANDATORY_MEDIUM_RID`) required for local IPC peers.
#[cfg(any(windows, test))]
pub(crate) const MIN_REQUIRED_INTEGRITY_RID: u32 = 0x2000;

/// Mandatory Integrity Label SACL blocking Low-integrity and `AppContainer` clients at the kernel boundary.
#[cfg(any(windows, test))]
const MEDIUM_INTEGRITY_SACL: &str = "S:(ML;;NW;;;ME)";

/// Maximum byte size accepted from Win32 `GetTokenInformation` size probes.
#[cfg(any(windows, test))]
pub(crate) const MAX_TOKEN_INFO_BYTES: u32 = 4096;

#[cfg(any(windows, test))]
pub(crate) fn denied(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::DaemonUnavailable, detail)
}

/// Validates that `sid` is a well-formed numeric Windows SID (`S-1-...`) with no SDDL syntax characters.
#[cfg(any(windows, test))]
pub(crate) fn is_valid_windows_sid(sid: &str) -> bool {
    let Some(rest) = sid.strip_prefix("S-1-") else {
        return false;
    };
    !rest.is_empty()
        && rest
            .split('-')
            .all(|seg| !seg.is_empty() && seg.bytes().all(|b| b.is_ascii_digit()))
}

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

/// Validates `sid` and `ace_flags` before building the owner-only SDDL string.
#[cfg(any(windows, test))]
pub(crate) fn checked_owner_only_pipe_sddl(
    sid: &str,
    ace_flags: &str,
    include_medium_sacl: bool,
) -> BistreResult<String> {
    if !is_valid_windows_sid(sid) || !ace_flags.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(denied("pipe_sid_string"));
    }
    Ok(owner_only_pipe_sddl(sid, ace_flags, include_medium_sacl))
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

/// Validates a `GetTokenInformation` byte count and returns `(u64_word_count, aligned_byte_len)`.
#[cfg(any(windows, test))]
pub(crate) fn token_info_buffer_layout(needed_bytes: u32) -> BistreResult<(usize, u32)> {
    if needed_bytes == 0 || needed_bytes > MAX_TOKEN_INFO_BYTES {
        return Err(denied("pipe_token_size"));
    }
    let words = needed_bytes.div_ceil(8);
    let byte_len = words * 8;
    Ok((words as usize, byte_len))
}
