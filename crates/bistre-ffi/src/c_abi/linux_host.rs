//! Linux desktop host and clipboard attachment C-ABI exports.

use std::panic::{AssertUnwindSafe, catch_unwind};

#[cfg(not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))))]
use super::finish_async;
use super::{BistreAsyncCallback, STATUS_ERR, report_panic};
#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
use super::{read_utf8, result_bytes, result_string, spawn_async, string_to_buf};
#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
use crate::api;

#[cfg(not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))))]
fn finish_desktop_host_disabled(req_id: u64, cb: BistreAsyncCallback) {
    let msg = format!(
        "{}:desktop_host_disabled",
        bistre_protocol::DiagnosticKey::InvalidInput.as_key()
    );
    finish_async(req_id, cb, STATUS_ERR, msg.into_bytes());
}

/// Dispatches Linux desktop helper actions.
///
/// # Safety
/// Pointer/length pairs must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_linux_host_call(
    req_id: u64,
    action_ptr: *const u8,
    action_len: usize,
    args_ptr: *const u8,
    args_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
        {
            // SAFETY: Caller upholds valid slice bounds for the call duration.
            let action = unsafe { read_utf8(action_ptr, action_len) };
            // SAFETY: Caller upholds valid slice bounds for the call duration.
            let args = unsafe { read_utf8(args_ptr, args_len) };
            match (action, args) {
                (Ok(a), Ok(j)) => spawn_async(req_id, cb, async move {
                    result_string(api::linux_host_call(a, j).await)
                }),
                (Err(err), _) | (_, Err(err)) => {
                    let buf = string_to_buf(err);
                    cb(req_id, STATUS_ERR, buf.ptr, buf.len);
                }
            }
        }
        #[cfg(not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))))]
        {
            let (_, _, _, _) = (action_ptr, action_len, args_ptr, args_len);
            finish_desktop_host_disabled(req_id, cb);
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Reads copied files or raw PNG bytes from the Linux clipboard.
/// Encodes as `[u32_le json_files_len][json_files_utf8][optional_png_bytes]`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_linux_clipboard_attachments(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
        spawn_async(req_id, cb, async move {
            result_bytes(api::linux_clipboard_attachments().await.map(|att| {
                let files_json = serde_json::to_vec(&att.files).unwrap_or_else(|_| b"[]".to_vec());
                let files_len = u32::try_from(files_json.len()).unwrap_or(u32::MAX);
                let png = att.png.unwrap_or_default();
                let mut out = Vec::with_capacity(4 + files_json.len() + png.len());
                out.extend_from_slice(&files_len.to_le_bytes());
                out.extend_from_slice(&files_json);
                out.extend_from_slice(&png);
                out
            }))
        });
        #[cfg(not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))))]
        finish_desktop_host_disabled(req_id, cb);
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}
