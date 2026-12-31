//! Synchronous display, diff, markdown, stream projector,
//! action stream, and branch compare C-ABI exports.

use std::panic::{AssertUnwindSafe, catch_unwind};

use super::{BistreBuf, borrow_bytes, borrow_utf8_lossy, into_raw_buf, string_to_buf};
use crate::api;

/// Projects Markdown into a compact binary `DisplayFrame` payload synchronously.
///
/// # Safety
/// `md_ptr` must be valid for `md_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_display_frame_bin(
    md_ptr: *const u8,
    md_len: usize,
    is_streaming: u8,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let md = unsafe { borrow_utf8_lossy(md_ptr, md_len) };
        into_raw_buf(api::project_display_frame_bin(&md, is_streaming != 0))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Projects unified diff text into a compact binary `DiffDisplayFrame` payload synchronously.
///
/// # Safety
/// `diff_ptr` must be valid for `diff_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_diff_frame_bin(
    diff_ptr: *const u8,
    diff_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let diff = unsafe { borrow_utf8_lossy(diff_ptr, diff_len) };
        into_raw_buf(api::project_diff_frame_bin(&diff))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Flattens Markdown to clean plain text synchronously.
///
/// # Safety
/// `md_ptr` must be valid for `md_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_markdown_plain_text(
    md_ptr: *const u8,
    md_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let md = unsafe { borrow_utf8_lossy(md_ptr, md_len) };
        string_to_buf(api::project_markdown_plain_text(&md))
    }))
    .unwrap_or_else(|_| string_to_buf(String::new()))
}

/// Allocates a stateful incremental streaming Markdown projector handle.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_stream_projector_create() -> u64 {
    catch_unwind(api::stream_projector_create).unwrap_or(0)
}

/// Result returned by value from [`bistre_stream_projector_push_into`].
///
/// `status` is `0` on success (`len` holds bytes written), `1` when `out_cap` is too small
/// (`len` holds required capacity for [`bistre_stream_projector_read_last_out`]), or `-1` on error.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BistreStreamPushResult {
    pub status: i32,
    pub len: usize,
}

/// Pushes a UTF-8 delta chunk into a streaming projector and writes the compact binary
/// `DisplayFrameDelta` into caller-provided `out_ptr[..out_cap]`.
///
/// Returns [`BistreStreamPushResult`] by value with `status == 0` on success (`len` = bytes
/// written), `status == 1` when `out_cap` is too small (`len` = required capacity for
/// [`bistre_stream_projector_read_last_out`]), or `status == -1` on error.
///
/// # Safety
/// `delta_ptr` must be valid for `delta_len` bytes and `out_ptr` valid for `out_cap` writable
/// bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_stream_projector_push_into(
    handle: u64,
    delta_ptr: *const u8,
    delta_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> BistreStreamPushResult {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let delta = unsafe { borrow_utf8_lossy(delta_ptr, delta_len) };
        let out_slice = if out_ptr.is_null() || out_cap == 0 {
            &mut []
        } else {
            // SAFETY: Caller upholds writable `out_ptr` for `out_cap` bytes.
            unsafe { core::slice::from_raw_parts_mut(out_ptr, out_cap) }
        };
        match api::stream_projector_push_into(handle, &delta, out_slice) {
            Ok(written) => BistreStreamPushResult {
                status: 0,
                len: written,
            },
            Err(required) => BistreStreamPushResult {
                status: 1,
                len: required,
            },
        }
    }))
    .unwrap_or(BistreStreamPushResult { status: -1, len: 0 })
}

/// Copies the cached encoded delta payload from the previous `bistre_stream_projector_push_into`
/// call into `out_ptr[..out_cap]`, returning the number of bytes written.
///
/// # Safety
/// `out_ptr` must be valid for `out_cap` writable bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_stream_projector_read_last_out(
    handle: u64,
    out_ptr: *mut u8,
    out_cap: usize,
) -> usize {
    if out_ptr.is_null() || out_cap == 0 {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds writable `out_ptr` for `out_cap` bytes.
        let out_slice = unsafe { core::slice::from_raw_parts_mut(out_ptr, out_cap) };
        api::stream_projector_read_last_out(handle, out_slice)
    }))
    .unwrap_or(0)
}

/// Resets an existing streaming projector handle.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_stream_projector_reset(handle: u64) {
    if catch_unwind(AssertUnwindSafe(|| api::stream_projector_reset(handle))).is_err() {
        tracing::error!("panic caught in bistre_stream_projector_reset");
    }
}

/// Destroys a streaming projector handle and releases its Rust buffer.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_stream_projector_destroy(handle: u64) {
    if catch_unwind(AssertUnwindSafe(|| api::stream_projector_destroy(handle))).is_err() {
        tracing::error!("panic caught in bistre_stream_projector_destroy");
    }
}

/// Parses raw composer or palette input up to `cursor_utf16` (negative = end of text)
/// into a compact binary `ActionTriggerRoute` payload.
///
/// # Safety
/// `input_ptr` must be valid for `input_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_parse_action_trigger_bin(
    input_ptr: *const u8,
    input_len: usize,
    cursor_utf16: isize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let input = unsafe { borrow_utf8_lossy(input_ptr, input_len) };
        let cursor = match usize::try_from(cursor_utf16) {
            Ok(offset) => Some(offset),
            Err(_) => None,
        };
        into_raw_buf(api::parse_action_trigger_bin(&input, cursor))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Queries and ranks candidate actions from a compact binary `ActionQueryRequest` payload.
///
/// # Safety
/// `req_ptr` must be valid for `req_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_query_action_stream_bin(
    req_ptr: *const u8,
    req_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let req = unsafe { borrow_bytes(req_ptr, req_len) };
        into_raw_buf(api::query_action_stream_bin(req))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Projects inline DAG branch comparison metadata from a compact binary `BranchCompareRequest`.
///
/// # Safety
/// `req_ptr` must be valid for `req_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_branch_compare_bin(
    req_ptr: *const u8,
    req_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let req = unsafe { borrow_bytes(req_ptr, req_len) };
        into_raw_buf(api::project_branch_compare_bin(req))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}
