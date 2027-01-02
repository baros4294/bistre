//! Runtime lifecycle, provider metadata, RPC, speech/dictation/checkpoint,
//! and event-stream C-ABI exports.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use super::{
    BistreAsyncCallback, BistreBuf, BistreEventCallback, EVENT_KIND_CLOSED, STATUS_ERR, STATUS_OK,
    borrow_utf8_lossy, into_raw_buf, read_bytes, read_utf8, report_panic, result_bytes,
    result_string, result_unit, spawn_async, string_to_buf,
};
use crate::api::runtime_handler::TOKIO_RUNTIME;
use crate::api::{self, EventFrame};

fn encode_event_payload(frame: EventFrame) -> Vec<u8> {
    if frame.kind == 4 {
        return frame.payload;
    }
    let t = frame.thread_id.as_bytes();
    let n = frame.node_id.as_bytes();
    let body = frame.text.as_bytes();
    let t_len = u32::try_from(t.len()).unwrap_or(u32::MAX);
    let n_len = u32::try_from(n.len()).unwrap_or(u32::MAX);
    let mut out = Vec::with_capacity(8 + t.len() + n.len() + body.len());
    out.extend_from_slice(&t_len.to_le_bytes());
    out.extend_from_slice(t);
    out.extend_from_slice(&n_len.to_le_bytes());
    out.extend_from_slice(n);
    out.extend_from_slice(body);
    out
}

/// Returns compact binary array of provider dialect descriptors.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_dialect_descriptors_bin() -> BistreBuf {
    catch_unwind(api::provider_dialect_descriptors_bin)
        .map_or_else(|_| into_raw_buf(vec![0, 0, 0, 0]), into_raw_buf)
}

/// Returns compact binary array of static provider presets.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_provider_presets_bin() -> BistreBuf {
    catch_unwind(api::provider_presets_bin)
        .map_or_else(|_| into_raw_buf(vec![0, 0, 0, 0]), into_raw_buf)
}

/// Resolves chat and models endpoint URLs for a dialect and base URL (compact binary).
///
/// # Safety
/// Pointer/length pairs must reference valid UTF-8 memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_resolve_endpoint_bin(
    dialect_ptr: *const u8,
    dialect_len: usize,
    base_url_ptr: *const u8,
    base_url_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let dialect = unsafe { borrow_utf8_lossy(dialect_ptr, dialect_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let base_url = unsafe { borrow_utf8_lossy(base_url_ptr, base_url_len) };
        into_raw_buf(api::resolve_provider_endpoint_bin(&dialect, &base_url))
    }))
    .unwrap_or_else(|_| into_raw_buf(vec![0; 8]))
}

/// Returns the default chat-title prompt string.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_default_title_prompt() -> BistreBuf {
    catch_unwind(api::default_title_prompt)
        .map_or_else(|_| string_to_buf(String::new()), string_to_buf)
}

/// Prewarms `TOKIO_RUNTIME` and starts `open_engine_with_boot_snapshot` in the background
/// so `bistre_init_boot_snapshot_bin` can consume the completed snapshot immediately.
///
/// Returns [`STATUS_OK`] when prewarm was scheduled, or [`STATUS_ERR`] on invalid input or panic.
///
/// # Safety
/// `data_dir_ptr` must reference valid readable UTF-8 memory for `data_dir_len` bytes.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_prewarm_boot_snapshot(
    data_dir_ptr: *const u8,
    data_dir_len: usize,
    node_window_limit: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let Ok(data_dir) = (unsafe { read_utf8(data_dir_ptr, data_dir_len) }) else {
            return STATUS_ERR;
        };
        match api::prewarm_boot_snapshot(data_dir, node_window_limit) {
            Ok(()) => STATUS_OK,
            Err(err) => {
                tracing::warn!(error = %err, "bistre_prewarm_boot_snapshot failed");
                STATUS_ERR
            }
        }
    }))
    .unwrap_or(STATUS_ERR)
}

/// Initializes the local Rust engine or connects to `bistre-daemon` via a single `ipc_mux_boot`
/// handshake, returning compact binary `BootSnapshotBytes` in one FFI call.
///
/// # Safety
/// Pointer/length arguments must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_init_boot_snapshot_bin(
    req_id: u64,
    data_dir_ptr: *const u8,
    data_dir_len: usize,
    vault_key_ptr: *const u8,
    vault_key_len: usize,
    node_window_limit: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let data_dir = unsafe { read_utf8(data_dir_ptr, data_dir_len) };
        let vault_key = if vault_key_ptr.is_null() || vault_key_len == 0 {
            None
        } else {
            // SAFETY: Caller upholds valid slice bounds for the call duration.
            Some(zeroize::Zeroizing::new(unsafe {
                read_bytes(vault_key_ptr, vault_key_len)
            }))
        };
        match data_dir {
            Ok(dir) => spawn_async(req_id, cb, async move {
                let key = vault_key.map(|mut z| std::mem::take(&mut *z));
                result_bytes(api::init_boot_snapshot_bin(dir, key, node_window_limit).await)
            }),
            Err(err) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Initializes the local Rust engine or connects to `bistre-daemon`.
///
/// # Safety
/// Pointer/length arguments must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_init_runtime(
    req_id: u64,
    data_dir_ptr: *const u8,
    data_dir_len: usize,
    vault_key_ptr: *const u8,
    vault_key_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let data_dir = unsafe { read_utf8(data_dir_ptr, data_dir_len) };
        let vault_key = if vault_key_ptr.is_null() || vault_key_len == 0 {
            None
        } else {
            // SAFETY: Caller upholds valid slice bounds for the call duration.
            Some(zeroize::Zeroizing::new(unsafe {
                read_bytes(vault_key_ptr, vault_key_len)
            }))
        };
        match data_dir {
            Ok(dir) => spawn_async(req_id, cb, async move {
                let key = vault_key.map(|mut z| std::mem::take(&mut *z));
                result_string(api::init_runtime(dir, key).await)
            }),
            Err(err) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Shuts down the active engine.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shutdown_runtime(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_unit(api::shutdown_runtime().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Reclaims idle SQLite caches and returns freed native heap pages to the OS allocator.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_reclaim_idle_memory(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        spawn_async(req_id, cb, async move {
            result_unit(api::reclaim_idle_memory().await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Dispatches an engine RPC method by name with positional JSON array arguments.
///
/// # Safety
/// Pointer/length pairs must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_rpc_call(
    req_id: u64,
    method_ptr: *const u8,
    method_len: usize,
    params_ptr: *const u8,
    params_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let method = unsafe { read_utf8(method_ptr, method_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let params = unsafe { read_utf8(params_ptr, params_len) };
        match (method, params) {
            (Ok(m), Ok(p)) => spawn_async(req_id, cb, async move {
                result_string(api::rpc_call(m, p).await)
            }),
            (Err(err), _) | (_, Err(err)) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Dispatches a hot-path projection RPC returning compact binary bytes.
///
/// # Safety
/// Pointer/length pairs must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_rpc_call_bin(
    req_id: u64,
    method_ptr: *const u8,
    method_len: usize,
    params_ptr: *const u8,
    params_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let method = unsafe { read_utf8(method_ptr, method_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let params = unsafe { read_utf8(params_ptr, params_len) };
        match (method, params) {
            (Ok(m), Ok(p)) => spawn_async(req_id, cb, async move {
                result_bytes(api::rpc_call_bin(m, p).await)
            }),
            (Err(err), _) | (_, Err(err)) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Synthesizes text to raw audio bytes.
///
/// # Safety
/// Pointer/length pairs must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_synthesize_speech(
    req_id: u64,
    provider_ptr: *const u8,
    provider_len: usize,
    model_ptr: *const u8,
    model_len: usize,
    text_ptr: *const u8,
    text_len: usize,
    voice_ptr: *const u8,
    voice_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let provider = unsafe { read_utf8(provider_ptr, provider_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let model = unsafe { read_utf8(model_ptr, model_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let text = unsafe { read_utf8(text_ptr, text_len) };
        let voice = if voice_ptr.is_null() {
            Ok(None)
        } else {
            // SAFETY: Caller upholds valid slice bounds for the call duration.
            unsafe { read_utf8(voice_ptr, voice_len) }.map(Some)
        };
        match (provider, model, text, voice) {
            (Ok(p), Ok(m), Ok(t), Ok(v)) => spawn_async(req_id, cb, async move {
                result_bytes(api::synthesize_speech(p, m, t, v).await)
            }),
            (Err(err), _, _, _)
            | (_, Err(err), _, _)
            | (_, _, Err(err), _)
            | (_, _, _, Err(err)) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Transcribes a desktop dictation WAV clip.
///
/// # Safety
/// `wav_ptr` must be valid for `wav_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_transcribe_audio(
    req_id: u64,
    wav_ptr: *const u8,
    wav_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let wav = unsafe { read_bytes(wav_ptr, wav_len) };
        spawn_async(req_id, cb, async move {
            result_string(api::transcribe_dictation_audio(wav).await)
        });
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Streams raw 16 kHz PCM16 mic bytes for an active live voice session without base64.
///
/// # Safety
/// Pointer/length pairs must reference valid readable memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_send_live_voice_pcm_chunk(
    req_id: u64,
    session_ptr: *const u8,
    session_len: usize,
    pcm_ptr: *const u8,
    pcm_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let session_id = unsafe { read_utf8(session_ptr, session_len) };
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let pcm = unsafe { read_bytes(pcm_ptr, pcm_len) };
        match session_id {
            Ok(sid) => spawn_async(req_id, cb, async move {
                result_unit(api::send_live_voice_pcm_chunk(sid, pcm).await)
            }),
            Err(err) => {
                let buf = string_to_buf(err);
                cb(req_id, STATUS_ERR, buf.ptr, buf.len);
            }
        }
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Resets the IPC relaunch circuit-breaker budget and wakes the event-stream supervisor.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_reconnect_event_stream(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        let (status, bytes) = result_unit(api::reconnect_event_stream());
        let buf = into_raw_buf(bytes);
        cb(req_id, status, buf.ptr, buf.len);
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Cancels any active event stream subscriber task.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_unsubscribe_events(req_id: u64, cb: BistreAsyncCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        let (status, bytes) = result_unit(api::unsubscribe_events());
        let buf = into_raw_buf(bytes);
        cb(req_id, status, buf.ptr, buf.len);
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Subscribes to coalesced engine events, invoking `cb` for each frame and `EVENT_KIND_CLOSED` on exit.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_subscribe_events(cb: BistreEventCallback) {
    if catch_unwind(AssertUnwindSafe(|| {
        let Ok(rt) = TOKIO_RUNTIME.as_ref() else {
            cb(EVENT_KIND_CLOSED, ptr::null_mut(), 0);
            return;
        };
        rt.spawn(async move {
            if let Err(err) = api::subscribe_events_with(|frame| {
                let kind = frame.kind;
                let buf = into_raw_buf(encode_event_payload(frame));
                cb(kind, buf.ptr, buf.len);
                true
            })
            .await
            {
                tracing::warn!(error = %err, "event stream subscription ended with error");
            }
            cb(EVENT_KIND_CLOSED, ptr::null_mut(), 0);
        });
    }))
    .is_err()
    {
        cb(EVENT_KIND_CLOSED, ptr::null_mut(), 0);
    }
}
