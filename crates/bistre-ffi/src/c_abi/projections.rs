//! Synchronous display, diff, markdown, stream projector, shell reducer,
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

/// Pushes a UTF-8 delta chunk into a streaming projector and returns a compact binary
/// `DisplayFrameDelta` payload.
///
/// # Safety
/// `delta_ptr` must be valid for `delta_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_stream_projector_push_bin(
    handle: u64,
    delta_ptr: *const u8,
    delta_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let delta = unsafe { borrow_utf8_lossy(delta_ptr, delta_len) };
        into_raw_buf(api::stream_projector_push_bin(handle, &delta))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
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

/// Allocates a stateful Rust `ShellReducer` handle.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shell_reducer_create() -> u64 {
    catch_unwind(api::shell_reducer_create).unwrap_or(0)
}

/// Dispatches a JSON-encoded `ShellCommand` onto `handle` and returns a compact binary
/// `ShellStateDelta` payload.
///
/// # Safety
/// `cmd_ptr` must be valid for `cmd_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_shell_reducer_dispatch_bin(
    handle: u64,
    cmd_ptr: *const u8,
    cmd_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let cmd = unsafe { borrow_utf8_lossy(cmd_ptr, cmd_len) };
        into_raw_buf(api::shell_reducer_dispatch_bin(handle, &cmd))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Returns the current compact binary `ShellStateSnapshot` payload for `handle`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shell_reducer_snapshot_bin(handle: u64) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        into_raw_buf(api::shell_reducer_snapshot_bin(handle))
    }))
    .unwrap_or_else(|_| into_raw_buf(Vec::new()))
}

/// Destroys a `ShellReducer` handle and releases its Rust state.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shell_reducer_destroy(handle: u64) {
    if catch_unwind(AssertUnwindSafe(|| api::shell_reducer_destroy(handle))).is_err() {
        tracing::error!("panic caught in bistre_shell_reducer_destroy");
    }
}

/// Parses raw composer or palette input into a compact binary `ActionTriggerRoute` payload.
///
/// # Safety
/// `input_ptr` must be valid for `input_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_parse_action_trigger_bin(
    input_ptr: *const u8,
    input_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let input = unsafe { borrow_utf8_lossy(input_ptr, input_len) };
        into_raw_buf(api::parse_action_trigger_bin(&input))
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
