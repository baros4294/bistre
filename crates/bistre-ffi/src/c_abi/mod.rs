//! Direct C-ABI exports for `dart:ffi`.
//!
//! All async operations accept a `NativeCallable.listener` callback function pointer
//! invoked from the shared bounded Tokio runtime. Heap buffers returned across FFI
//! must be released by Dart via [`bistre_free_bytes`].

mod audio;
mod linux_host;
mod projections;
mod runtime;
#[cfg(test)]
mod tests;

use std::borrow::Cow;
use std::future::Future;
use std::mem::MaybeUninit;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::ptr;

pub use self::audio::{
    bistre_audio_list_devices, bistre_audio_play_wav_bytes, bistre_audio_probe,
    bistre_audio_set_volume, bistre_audio_start_mic_capture, bistre_audio_stop_mic_capture,
    bistre_audio_stop_playback,
};
pub use self::linux_host::{bistre_linux_clipboard_attachments, bistre_linux_host_call};
pub use self::projections::{
    BistreStreamPushResult, bistre_parse_action_trigger_bin, bistre_project_branch_compare_bin,
    bistre_project_diff_frame_bin, bistre_project_display_frame_bin,
    bistre_project_markdown_plain_text, bistre_query_action_stream_bin,
    bistre_stream_projector_create, bistre_stream_projector_destroy,
    bistre_stream_projector_push_into, bistre_stream_projector_read_last_out,
    bistre_stream_projector_reset,
};
pub use self::runtime::{
    bistre_default_title_prompt, bistre_get_checkpoint_blob, bistre_init_and_boot_snapshot_bin,
    bistre_init_runtime, bistre_prewarm_boot_snapshot, bistre_provider_dialect_descriptors_bin,
    bistre_provider_presets_bin, bistre_reclaim_idle_memory, bistre_reconnect_event_stream,
    bistre_resolve_provider_endpoint_bin, bistre_rpc_call, bistre_rpc_call_bin,
    bistre_shutdown_runtime, bistre_subscribe_events, bistre_synthesize_speech,
    bistre_transcribe_dictation_audio, bistre_unsubscribe_events,
};
use crate::api::runtime_handler::TOKIO_RUNTIME;

/// Status code `0`: success with payload bytes (UTF-8 string or raw binary).
pub const STATUS_OK: i32 = 0;
/// Status code `1`: error with UTF-8 diagnostic string.
pub const STATUS_ERR: i32 = 1;
/// Status code `2`: success with `None` / null result.
pub const STATUS_NONE: i32 = 2;
/// Sentinel event kind signaling that the event stream has ended.
pub const EVENT_KIND_CLOSED: u8 = 255;

/// Owned heap byte buffer returned synchronously across C-ABI.
/// Must be freed with [`bistre_free_bytes`].
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct BistreBuf {
    pub ptr: *mut u8,
    pub len: usize,
}

/// Callback invoked when an async FFI request completes.
pub type BistreAsyncCallback = extern "C" fn(req_id: u64, status: i32, ptr: *mut u8, len: usize);

/// Callback invoked for each coalesced event frame on the event stream.
pub type BistreEventCallback = extern "C" fn(kind: u8, ptr: *mut u8, len: usize);

fn into_raw_buf(bytes: Vec<u8>) -> BistreBuf {
    if bytes.is_empty() {
        return BistreBuf {
            ptr: ptr::null_mut(),
            len: 0,
        };
    }
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let len = boxed.len();
    let ptr = Box::into_raw(boxed).cast::<u8>();
    BistreBuf { ptr, len }
}

fn string_to_buf(s: String) -> BistreBuf {
    into_raw_buf(s.into_bytes())
}

#[expect(
    unsafe_code,
    reason = "Audited C-ABI boundary reading caller-owned UTF-8 slices."
)]
unsafe fn read_bytes(ptr: *const u8, len: usize) -> Vec<u8> {
    if ptr.is_null() || len == 0 {
        return Vec::new();
    }
    // SAFETY: Caller guarantees `ptr` is valid for `len` bytes for the duration of the call.
    unsafe { core::slice::from_raw_parts(ptr, len) }.to_vec()
}

#[expect(
    unsafe_code,
    reason = "Audited C-ABI boundary decoding caller-owned UTF-8 strings."
)]
unsafe fn read_utf8(ptr: *const u8, len: usize) -> Result<String, String> {
    // SAFETY: Caller guarantees `ptr` is valid for `len` bytes for the duration of the call.
    let bytes = unsafe { read_bytes(ptr, len) };
    String::from_utf8(bytes).map_err(|_| "diag.invalid_input:utf8".to_owned())
}

#[expect(
    unsafe_code,
    reason = "Audited C-ABI boundary borrowing caller-owned byte slices without copying."
)]
unsafe fn borrow_bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        return &[];
    }
    // SAFETY: Caller guarantees `ptr` is valid for `len` bytes for the duration of `'a`.
    unsafe { core::slice::from_raw_parts(ptr, len) }
}

#[expect(
    unsafe_code,
    reason = "Audited C-ABI boundary borrowing caller-owned UTF-8 slices without copying."
)]
unsafe fn borrow_utf8_lossy<'a>(ptr: *const u8, len: usize) -> Cow<'a, str> {
    if ptr.is_null() || len == 0 {
        return Cow::Borrowed("");
    }
    // SAFETY: Caller guarantees `ptr` is valid for `len` bytes for the duration of `'a`.
    let bytes = unsafe { core::slice::from_raw_parts(ptr, len) };
    std::str::from_utf8(bytes).map_or_else(
        |_| Cow::Owned(String::from_utf8_lossy(bytes).into_owned()),
        Cow::Borrowed,
    )
}

fn report_panic(req_id: u64, cb: BistreAsyncCallback) {
    let buf = string_to_buf("diag.internal.panic".to_owned());
    cb(req_id, STATUS_ERR, buf.ptr, buf.len);
}

fn finish_async(req_id: u64, cb: BistreAsyncCallback, status: i32, bytes: Vec<u8>) {
    let buf = into_raw_buf(bytes);
    cb(req_id, status, buf.ptr, buf.len);
}

fn spawn_async<F>(req_id: u64, cb: BistreAsyncCallback, fut: F)
where
    F: Future<Output = (i32, Vec<u8>)> + Send + 'static,
{
    spawn_async_erased(req_id, cb, Box::pin(fut));
}

#[inline(never)]
fn spawn_async_erased(
    req_id: u64,
    cb: BistreAsyncCallback,
    fut: Pin<Box<dyn Future<Output = (i32, Vec<u8>)> + Send>>,
) {
    match TOKIO_RUNTIME.as_ref() {
        Ok(rt) => {
            rt.spawn_boxed(Box::pin(async move {
                let (status, bytes) = fut.await;
                finish_async(req_id, cb, status, bytes);
            }));
        }
        Err(err) => finish_async(req_id, cb, STATUS_ERR, err.as_bytes().to_vec()),
    }
}

fn result_bytes(res: Result<Vec<u8>, String>) -> (i32, Vec<u8>) {
    match res {
        Ok(bytes) => (STATUS_OK, bytes),
        Err(err) => (STATUS_ERR, err.into_bytes()),
    }
}

fn result_string(res: Result<String, String>) -> (i32, Vec<u8>) {
    result_bytes(res.map(String::into_bytes))
}

fn result_unit(res: Result<(), String>) -> (i32, Vec<u8>) {
    result_bytes(res.map(|()| Vec::new()))
}

/// Allocates an uninitialized byte buffer of length `len` for passing inputs across C-ABI.
/// Caller must initialize bytes before reading and free with [`bistre_free_bytes`].
#[expect(
    unsafe_code,
    reason = "Audited C-ABI allocator matching bistre_free_bytes."
)]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_alloc_bytes(len: usize) -> *mut u8 {
    if len == 0 {
        return ptr::null_mut();
    }
    catch_unwind(|| {
        let boxed: Box<[MaybeUninit<u8>]> = Box::new_uninit_slice(len);
        Box::into_raw(boxed).cast::<u8>()
    })
    .unwrap_or(ptr::null_mut())
}

/// Non-blocking check returning an already-completed prewarmed `BootSnapshotBytes` buffer
/// (empty `{ null, 0 }` if prewarm is still in flight or mismatched).
///
/// # Safety
/// `data_dir_ptr` must reference valid readable UTF-8 memory for `data_dir_len` bytes.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_try_take_prewarmed_boot_snapshot_bin(
    data_dir_ptr: *const u8,
    data_dir_len: usize,
    node_window_limit: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let Ok(data_dir) = (unsafe { read_utf8(data_dir_ptr, data_dir_len) }) else {
            return BistreBuf {
                ptr: ptr::null_mut(),
                len: 0,
            };
        };
        match crate::state::try_take_ready_prewarmed_boot_snapshot(&data_dir, node_window_limit) {
            Some(bytes) => into_raw_buf(bytes),
            None => BistreBuf {
                ptr: ptr::null_mut(),
                len: 0,
            },
        }
    }))
    .unwrap_or(BistreBuf {
        ptr: ptr::null_mut(),
        len: 0,
    })
}

/// Frees a byte buffer previously allocated and returned by a `bistre_*` C-ABI function.
///
/// # Safety
/// `ptr` and `len` must match a buffer returned by this library and must be freed at most once.
#[expect(
    unsafe_code,
    reason = "Audited C-ABI deallocator matching Box::into_raw allocations."
)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_free_bytes(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    if catch_unwind(AssertUnwindSafe(|| {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr.cast::<MaybeUninit<u8>>(), len);
        // SAFETY: `ptr` and `len` originate from `into_raw_buf` or `bistre_alloc_bytes`,
        // both backed by `Box<[u8]>` / `Box<[MaybeUninit<u8>]>` with identical layout.
        drop(unsafe { Box::from_raw(slice_ptr) });
    }))
    .is_err()
    {
        tracing::error!("panic caught in bistre_free_bytes");
    }
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    #[expect(unsafe_code, reason = "Testing C-ABI UTF-8 borrow helper.")]
    fn borrow_utf8_lossy_zero_copy_valid() {
        let valid = "hello **world**";
        // SAFETY: `valid` is a live `&str` slice valid for `valid.len()` bytes.
        let borrowed = unsafe { borrow_utf8_lossy(valid.as_ptr(), valid.len()) };
        assert!(matches!(borrowed, Cow::Borrowed(_)));
        assert_eq!(borrowed.as_ref(), valid);
        assert_eq!(borrowed.as_ptr(), valid.as_ptr());

        let invalid = [b'a', 0xFF, b'b'];
        // SAFETY: `invalid` is a live stack array valid for `invalid.len()` bytes.
        let owned = unsafe { borrow_utf8_lossy(invalid.as_ptr(), invalid.len()) };
        assert!(matches!(owned, Cow::Owned(_)));
        assert_eq!(owned.as_ref(), "a\u{FFFD}b");

        // SAFETY: Null pointer with length 0 is explicitly handled as empty.
        let empty = unsafe { borrow_utf8_lossy(ptr::null(), 0) };
        assert!(matches!(empty, Cow::Borrowed("")));
    }

    #[test]
    #[expect(unsafe_code, reason = "Testing C-ABI stream projector value return.")]
    fn stream_projector_push_into_returns_result_by_value() {
        let handle = bistre_stream_projector_create();
        assert_ne!(handle, 0);

        let chunk = b"hello **world**\n\n";
        let mut out = vec![0_u8; 4096];
        // SAFETY: `chunk` and `out` are valid live slices for the duration of the call.
        let ok_res = unsafe {
            bistre_stream_projector_push_into(
                handle,
                chunk.as_ptr(),
                chunk.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(ok_res.status, 0);
        assert!(ok_res.len > 0);
        assert!(ok_res.len <= out.len());

        let mut copied = 0;
        let mut expected = 0;
        for _ in 0..3 {
            let burst = "## Heading\n\n".repeat(40);
            let mut tiny = [0_u8; 4];
            // SAFETY: `burst` and `tiny` are valid live slices for the duration of the call.
            let small_res = unsafe {
                bistre_stream_projector_push_into(
                    handle,
                    burst.as_ptr(),
                    burst.len(),
                    tiny.as_mut_ptr(),
                    tiny.len(),
                )
            };
            assert_eq!(small_res.status, 1);
            assert!(small_res.len > tiny.len());
            expected = small_res.len;

            let mut grown = vec![0_u8; small_res.len];
            // SAFETY: `grown` has capacity `small_res.len`.
            copied = unsafe {
                bistre_stream_projector_read_last_out(handle, grown.as_mut_ptr(), grown.len())
            };
            if copied == expected {
                break;
            }
        }
        assert_eq!(copied, expected);

        bistre_stream_projector_destroy(handle);
    }
}
