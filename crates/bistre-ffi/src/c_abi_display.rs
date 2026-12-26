//! Direct C-ABI exports for Rust-projected Display Frames, unified/split diffs,
//! and incremental streaming Markdown projection.

use std::panic::{AssertUnwindSafe, catch_unwind};

use crate::api;
use crate::c_abi::{BistreBuf, borrow_utf8_lossy, string_to_buf};

/// Projects Markdown into a serialized `DisplayFrame` JSON payload synchronously.
///
/// # Safety
/// `md_ptr` must be valid for `md_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_display_frame_json(
    md_ptr: *const u8,
    md_len: usize,
    is_streaming: u8,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let md = unsafe { borrow_utf8_lossy(md_ptr, md_len) };
        string_to_buf(api::project_display_frame_json(&md, is_streaming != 0))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(r#"{"schema_version":1,"frame_seq":0,"blocks":[]}"#.to_owned())
    })
}

/// Projects unified diff text into a serialized `DiffDisplayFrame` JSON payload synchronously.
///
/// # Safety
/// `diff_ptr` must be valid for `diff_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_diff_frame_json(
    diff_ptr: *const u8,
    diff_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let diff = unsafe { borrow_utf8_lossy(diff_ptr, diff_len) };
        string_to_buf(api::project_diff_frame_json(&diff))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(
            r#"{"schema_version":1,"added":0,"removed":0,"lines":[],"split_rows":[]}"#.to_owned(),
        )
    })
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

/// Pushes a UTF-8 delta chunk into a streaming projector and returns a serialized
/// `DisplayFrameDelta` JSON payload.
///
/// # Safety
/// `delta_ptr` must be valid for `delta_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_stream_projector_push_json(
    handle: u64,
    delta_ptr: *const u8,
    delta_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let delta = unsafe { borrow_utf8_lossy(delta_ptr, delta_len) };
        string_to_buf(api::stream_projector_push_json(handle, &delta))
    }))
    .unwrap_or_else(|_| string_to_buf(r#"{"schema_version":1,"frame_seq":0,"ops":[]}"#.to_owned()))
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
