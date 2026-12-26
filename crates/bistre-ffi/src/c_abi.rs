//! Direct C-ABI exports for `dart:ffi`.
//!
//! All async operations accept a `NativeCallable.listener` callback function pointer
//! invoked from the shared bounded Tokio runtime. Heap buffers returned across FFI
//! must be released by Dart via [`bistre_free_bytes`].

use std::borrow::Cow;
use std::future::Future;
use std::mem::MaybeUninit;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::api::runtime_handler::TOKIO_RUNTIME;
use crate::api::{self, EventFrame};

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
    match TOKIO_RUNTIME.as_ref() {
        Ok(rt) => {
            rt.spawn(async move {
                let (status, bytes) = fut.await;
                finish_async(req_id, cb, status, bytes);
            });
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

fn encode_event_payload(frame: &EventFrame) -> Vec<u8> {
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

/// Returns JSON array of provider dialect descriptors.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_provider_dialect_descriptors_json() -> BistreBuf {
    catch_unwind(api::provider_dialect_descriptors_json)
        .map_or_else(|_| string_to_buf("[]".to_owned()), string_to_buf)
}

/// Returns JSON array of static provider presets.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_provider_presets_json() -> BistreBuf {
    catch_unwind(api::provider_presets_json)
        .map_or_else(|_| string_to_buf("[]".to_owned()), string_to_buf)
}

/// Resolves chat and models endpoint URLs for a dialect and base URL.
///
/// # Safety
/// Pointer/length pairs must reference valid UTF-8 memory for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_resolve_provider_endpoint_json(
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
        string_to_buf(api::resolve_provider_endpoint_json(&dialect, &base_url))
    }))
    .unwrap_or_else(|_| string_to_buf("{}".to_owned()))
}

/// Returns the default chat-title prompt string.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_default_title_prompt() -> BistreBuf {
    catch_unwind(api::default_title_prompt)
        .map_or_else(|_| string_to_buf(String::new()), string_to_buf)
}

/// Parses Markdown into a serialized `MarkdownDocument` JSON AST synchronously.
///
/// # Safety
/// `md_ptr` must be valid for `md_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_parse_markdown_ast_json(
    md_ptr: *const u8,
    md_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let md = unsafe { borrow_utf8_lossy(md_ptr, md_len) };
        string_to_buf(api::parse_markdown_ast_json(&md))
    }))
    .unwrap_or_else(|_| string_to_buf(r#"{"schema_version":1,"blocks":[]}"#.to_owned()))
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
            Some(unsafe { read_bytes(vault_key_ptr, vault_key_len) })
        };
        match data_dir {
            Ok(dir) => spawn_async(req_id, cb, async move {
                result_string(api::init_runtime(dir, vault_key).await)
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

/// Fetches raw pre-image bytes for one workspace checkpoint.
///
/// # Safety
/// `cp_ptr` must be valid for `cp_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_get_checkpoint_blob(
    req_id: u64,
    cp_ptr: *const u8,
    cp_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        match unsafe { read_utf8(cp_ptr, cp_len) } {
            Ok(id) => spawn_async(req_id, cb, async move {
                match api::get_checkpoint_blob(id).await {
                    Ok(Some(bytes)) => (STATUS_OK, bytes),
                    Ok(None) => (STATUS_NONE, Vec::new()),
                    Err(err) => (STATUS_ERR, err.into_bytes()),
                }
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

/// Transcribes a desktop dictation WAV clip.
///
/// # Safety
/// `wav_ptr` must be valid for `wav_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_transcribe_dictation_audio(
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
                let buf = into_raw_buf(encode_event_payload(&frame));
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
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

/// Plays a short RIFF/WAVE clip on Linux.
///
/// # Safety
/// `wav_ptr` must be valid for `wav_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_linux_play_wav_bytes(
    req_id: u64,
    wav_ptr: *const u8,
    wav_len: usize,
    cb: BistreAsyncCallback,
) {
    if catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let wav = unsafe { read_bytes(wav_ptr, wav_len) };
        spawn_async(req_id, cb, async move {
            result_bytes(
                api::linux_play_wav_bytes(wav)
                    .await
                    .map(|ok| vec![u8::from(ok)]),
            )
        });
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
    }))
    .is_err()
    {
        report_panic(req_id, cb);
    }
}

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

/// Dispatches a JSON-encoded `ShellCommand` onto `handle` and returns a serialized
/// `ShellStateDelta` JSON payload.
///
/// # Safety
/// `cmd_ptr` must be valid for `cmd_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_shell_reducer_dispatch_json(
    handle: u64,
    cmd_ptr: *const u8,
    cmd_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let cmd = unsafe { borrow_utf8_lossy(cmd_ptr, cmd_len) };
        string_to_buf(api::shell_reducer_dispatch_json(handle, &cmd))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(r#"{"schema_version":1,"revision":0,"changed_slices":0}"#.to_owned())
    })
}

/// Returns the current serialized `ShellStateSnapshot` JSON payload for `handle`.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shell_reducer_snapshot_json(handle: u64) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        string_to_buf(api::shell_reducer_snapshot_json(handle))
    }))
    .unwrap_or_else(|_| string_to_buf(r#"{"schema_version":1,"revision":0}"#.to_owned()))
}

/// Destroys a `ShellReducer` handle and releases its Rust state.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub extern "C" fn bistre_shell_reducer_destroy(handle: u64) {
    if catch_unwind(AssertUnwindSafe(|| api::shell_reducer_destroy(handle))).is_err() {
        tracing::error!("panic caught in bistre_shell_reducer_destroy");
    }
}

/// Parses raw composer or palette input into a serialized `ActionTriggerRoute` JSON payload.
///
/// # Safety
/// `input_ptr` must be valid for `input_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_parse_action_trigger_json(
    input_ptr: *const u8,
    input_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let input = unsafe { borrow_utf8_lossy(input_ptr, input_len) };
        string_to_buf(api::parse_action_trigger_json(&input))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(
            r#"{"trigger":"palette","prefix":"","query":"","replace_start":0,"replace_end":0}"#
                .to_owned(),
        )
    })
}

/// Queries and ranks candidate actions from a JSON-serialized `ActionQueryRequest`.
///
/// # Safety
/// `req_ptr` must be valid for `req_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_query_action_stream_json(
    req_ptr: *const u8,
    req_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let req = unsafe { borrow_utf8_lossy(req_ptr, req_len) };
        string_to_buf(api::query_action_stream_json(&req))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(
            r#"{"schema_version":1,"route":{"trigger":"palette","prefix":"","query":"","replace_start":0,"replace_end":0},"total_matches":0,"items":[]}"#
                .to_owned(),
        )
    })
}

/// Projects inline DAG branch comparison metadata from a JSON-serialized `BranchCompareRequest`.
///
/// # Safety
/// `req_ptr` must be valid for `req_len` bytes for the duration of the call.
#[expect(unsafe_code, reason = "Audited C-ABI export.")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn bistre_project_branch_compare_json(
    req_ptr: *const u8,
    req_len: usize,
) -> BistreBuf {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds valid slice bounds for the call duration.
        let req = unsafe { borrow_utf8_lossy(req_ptr, req_len) };
        string_to_buf(api::project_branch_compare_json(&req))
    }))
    .unwrap_or_else(|_| {
        string_to_buf(
            r#"{"schema_version":1,"parent_key":"","active_index":0,"compare_index":0,"siblings":[],"added_lines":0,"removed_lines":0,"unchanged_lines":0,"word_delta":0}"#
                .to_owned(),
        )
    })
}

#[cfg(test)]
mod tests {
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
    #[expect(
        unsafe_code,
        reason = "Testing C-ABI alloc, parse, and free roundtrip."
    )]
    fn alloc_parse_free_roundtrip() {
        assert!(bistre_alloc_bytes(0).is_null());

        let md = b"# Heading\n\nBody text\n";
        let ptr = bistre_alloc_bytes(md.len());
        assert!(!ptr.is_null());
        // SAFETY: `ptr` was allocated for `md.len()` bytes and does not overlap `md`.
        unsafe {
            ptr::copy_nonoverlapping(md.as_ptr(), ptr, md.len());
        }
        // SAFETY: `ptr` now holds `md.len()` initialized UTF-8 bytes.
        let out = unsafe { bistre_parse_markdown_ast_json(ptr, md.len()) };
        // SAFETY: `ptr` and `md.len()` came from `bistre_alloc_bytes` and are freed once.
        unsafe {
            bistre_free_bytes(ptr, md.len());
        }
        assert!(!out.ptr.is_null());
        assert!(out.len > 0);
        // SAFETY: `out.ptr` is valid for `out.len` bytes until freed below.
        let json = unsafe { borrow_utf8_lossy(out.ptr, out.len) }.into_owned();
        // SAFETY: `out.ptr` and `out.len` came from `bistre_parse_markdown_ast_json` and are freed once.
        unsafe {
            bistre_free_bytes(out.ptr, out.len);
        }
        assert!(json.contains("\"kind\":\"heading\""));
        assert!(json.contains("\"kind\":\"paragraph\""));
    }
}
