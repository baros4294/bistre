//! Android OS-native HTTP (`HttpURLConnection`) JNI transport.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};

use bytes::Bytes;
use jni_sys::{JNIEnv, JavaVM, jobject, jstring};
use tokio::sync::{mpsc, oneshot};

use crate::http_types::{HeaderMap, HeaderName, HeaderValue, StatusCode};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::jni_raw::{GlobalRef, JniEnv, JniError, LocalRef, RawJavaVm, jval_int, jval_obj};

const BODY_CHANNEL_CAP: usize = 32;
pub(super) const READ_CHUNK_SIZE: i32 = 16 * 1024;
const MAX_EXCEPTION_CAUSE_DEPTH: usize = 8;

pub(super) struct AndroidJniBridge {
    pub(super) vm: RawJavaVm,
    pub(super) bridge_class: GlobalRef,
}

static ANDROID_JVM: OnceLock<RawJavaVm> = OnceLock::new();
static ANDROID_CLASS_LOADER: OnceLock<GlobalRef> = OnceLock::new();
static ANDROID_BRIDGE: OnceLock<AndroidJniBridge> = OnceLock::new();

/// Captures only the Android `JavaVM` during `JNI_OnLoad`; `AndroidHttpBridge` is resolved
/// lazily on the first HTTP request.
#[must_use]
pub fn register_android_jvm(vm_ptr: *mut JavaVM) -> bool {
    let Some(vm) = RawJavaVm::from_raw(vm_ptr) else {
        return false;
    };
    if ANDROID_JVM.set(vm).is_err() {
        tracing::debug!("Android JavaVM already registered");
    }
    true
}

/// Caches the application `ClassLoader` so Rust worker threads can lazily resolve app classes.
#[must_use]
pub fn register_android_class_loader(env_ptr: *mut JNIEnv, class_loader: jobject) -> bool {
    let (Some(&vm), Some(env)) = (ANDROID_JVM.get(), JniEnv::from_raw(env_ptr)) else {
        return false;
    };
    if class_loader.is_null() {
        return false;
    }
    match env.new_global_ref(vm, class_loader) {
        Ok(global_ref) => {
            if ANDROID_CLASS_LOADER.set(global_ref).is_err() {
                tracing::debug!("Android ClassLoader already registered");
            }
            true
        }
        Err(err) => {
            clear_pending_exception(&env);
            tracing::warn!(%err, "failed to pin Android ClassLoader global ref");
            false
        }
    }
}

/// Converts a JNI `jstring` from an active native callback into a Rust `String`, clearing any exception.
#[must_use]
pub fn android_jstring_to_string(env_ptr: *mut JNIEnv, raw: jstring) -> Option<String> {
    let env = JniEnv::from_raw(env_ptr)?;
    if let Ok(s) = env.jstring_to_string(raw) {
        Some(s)
    } else {
        clear_pending_exception(&env);
        None
    }
}

pub(super) fn android_bridge() -> Result<&'static AndroidJniBridge, HttpError> {
    if let Some(bridge) = ANDROID_BRIDGE.get() {
        return Ok(bridge);
    }
    let vm = *ANDROID_JVM
        .get()
        .ok_or_else(|| HttpError::msg("android_jni_bridge_not_initialized"))?;
    let bridge = resolve_android_bridge(vm)?;
    if ANDROID_BRIDGE.set(bridge).is_err() {
        tracing::debug!("Android JNI HTTP bridge resolved concurrently");
    }
    ANDROID_BRIDGE
        .get()
        .ok_or_else(|| HttpError::msg("android_jni_bridge_not_initialized"))
}

fn resolve_android_bridge(vm: RawJavaVm) -> Result<AndroidJniBridge, HttpError> {
    let mut resolved: Result<GlobalRef, HttpError> =
        Err(HttpError::msg("android_jni_bridge_lookup_failed"));
    let attach_res = vm.attach_current_thread(|env| {
        let cls = find_bridge_class(env).map_err(|err| map_jni_error(env, err));
        resolved = cls.and_then(|local| {
            env.new_global_ref(vm, local.as_raw())
                .map_err(|err| map_jni_error(env, err))
        });
        Ok(())
    });
    if let Err(err) = attach_res {
        return Err(HttpError::msg(format!("android_jni_attach:{err}")));
    }
    Ok(AndroidJniBridge {
        vm,
        bridge_class: resolved?,
    })
}

fn find_bridge_class<'local>(env: &JniEnv<'local>) -> Result<LocalRef<'local>, JniError> {
    if let Some(loader) = ANDROID_CLASS_LOADER.get() {
        return load_class_with_loader(env, loader.as_raw());
    }
    if let Ok(cls) = env.find_class(c"dev/bistre/bistre_app/AndroidHttpBridge") {
        return Ok(cls);
    }
    clear_pending_exception(env);
    let thread_cls = env.find_class(c"java/lang/Thread")?;
    let thread = env.call_static_object_method(
        thread_cls.as_raw(),
        c"currentThread",
        c"()Ljava/lang/Thread;",
        &[],
    )?;
    let loader = env.call_object_method(
        thread.as_raw(),
        c"getContextClassLoader",
        c"()Ljava/lang/ClassLoader;",
        &[],
    )?;
    if loader.is_null() {
        return Err(JniError::NullResult("context_class_loader"));
    }
    load_class_with_loader(env, loader.as_raw())
}

fn load_class_with_loader<'local>(
    env: &JniEnv<'local>,
    loader: jobject,
) -> Result<LocalRef<'local>, JniError> {
    let name = env.new_string("dev.bistre.bistre_app.AndroidHttpBridge")?;
    let cls = env.call_object_method(
        loader,
        c"loadClass",
        c"(Ljava/lang/String;)Ljava/lang/Class;",
        &[jval_obj(name.as_raw())],
    )?;
    if cls.is_null() {
        return Err(JniError::NullResult("load_class"));
    }
    Ok(cls)
}

struct AndroidCallHandle {
    bridge: &'static AndroidJniBridge,
    call: GlobalRef,
    done: AtomicBool,
}

impl AndroidCallHandle {
    fn mark_done(&self) {
        self.done.store(true, Ordering::Release);
    }

    fn cancel(&self) {
        if self.done.swap(true, Ordering::AcqRel) {
            return;
        }
        let res = self.bridge.vm.attach_current_thread(|env| {
            if let Err(err) = env.call_void_method(self.call.as_raw(), c"cancel", c"()V", &[]) {
                clear_pending_exception(env);
                tracing::debug!(%err, "failed to cancel AndroidHttpCall");
            }
            Ok(())
        });
        if let Err(err) = res {
            tracing::debug!(%err, "failed to attach thread to cancel AndroidHttpCall");
        }
    }
}

struct PreHeaderCancelGuard {
    call: Arc<AndroidCallHandle>,
    armed: bool,
}

impl Drop for PreHeaderCancelGuard {
    fn drop(&mut self) {
        if self.armed {
            self.call.cancel();
        }
    }
}

fn create_android_call(bridge: &'static AndroidJniBridge) -> Result<AndroidCallHandle, HttpError> {
    let mut call_res: Result<GlobalRef, HttpError> =
        Err(HttpError::msg("android_jni_attach_failed"));
    let attach_res = bridge.vm.attach_current_thread(|env| {
        call_res = env
            .call_static_object_method(
                bridge.bridge_class.as_raw(),
                c"createCall",
                c"()Ldev/bistre/bistre_app/AndroidHttpCall;",
                &[],
            )
            .and_then(|local| env.new_global_ref(bridge.vm, local.as_raw()))
            .map_err(|err| map_jni_error(env, err));
        Ok(())
    });
    if let Err(err) = attach_res {
        return Err(HttpError::msg(format!("android_jni_attach:{err}")));
    }
    Ok(AndroidCallHandle {
        bridge,
        call: call_res?,
        done: AtomicBool::new(false),
    })
}

#[derive(Clone)]
pub(super) struct PlatformTransport {
    cfg: TransportConfig,
}

impl PlatformTransport {
    #[expect(
        clippy::unnecessary_wraps,
        reason = "Matches fallible PlatformTransport::new signature on Linux and Windows."
    )]
    pub(super) fn new(cfg: TransportConfig) -> Result<Self, HttpError> {
        Ok(Self { cfg })
    }

    pub(super) async fn send(&self, req: TransportRequest) -> Result<TransportResponse, HttpError> {
        let bridge = android_bridge()?;
        let call = Arc::new(create_android_call(bridge)?);
        let worker_call = Arc::clone(&call);
        let cfg = self.cfg.clone();
        let (resp_tx, resp_rx) = oneshot::channel();
        crate::task_spawn::spawn_blocking_erased(move || {
            execute_android_http(bridge, &worker_call, &cfg, &req, resp_tx);
        });
        let mut cancel_guard = PreHeaderCancelGuard { call, armed: true };
        let res = resp_rx.await;
        cancel_guard.armed = false;
        res.map_err(|_| HttpError::msg("android_http_response_dropped"))?
    }
}

fn execute_android_http(
    bridge: &'static AndroidJniBridge,
    call: &Arc<AndroidCallHandle>,
    cfg: &TransportConfig,
    req: &TransportRequest,
    resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
) {
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    let attach_res = bridge.vm.attach_current_thread(|env| {
        match open_android_connection(env, &bridge.bridge_class, &call.call, cfg, req) {
            Ok((handle, status, headers)) => {
                let cancel_call = Arc::clone(call);
                let resp = TransportResponse {
                    status,
                    headers,
                    body: body_rx,
                    unpause: None,
                    cancel: Some(Box::new(move || cancel_call.cancel())),
                };
                if resp_tx.send(Ok(resp)).is_ok() {
                    stream_android_body(env, handle.as_raw(), &body_tx);
                }
                close_java_handle(env, handle.as_raw());
            }
            Err(err) => {
                if resp_tx.send(Err(err)).is_err() {
                    tracing::trace!("android http error dropped");
                }
            }
        }
        call.mark_done();
        Ok(())
    });
    if let Err(err) = attach_res {
        call.mark_done();
        tracing::debug!(%err, "failed to attach thread to Android JVM");
    }
}

fn open_android_connection<'local>(
    env: &JniEnv<'local>,
    bridge_cls: &GlobalRef,
    call: &GlobalRef,
    cfg: &TransportConfig,
    req: &TransportRequest,
) -> Result<(LocalRef<'local>, StatusCode, HeaderMap), HttpError> {
    let header_pairs = req
        .headers
        .iter()
        .map(|(k, v)| {
            v.to_str()
                .map(|val| (k.as_str(), val))
                .map_err(|_| HttpError::msg("invalid_header_val"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let handle = invoke_open_connection(env, bridge_cls, call, cfg, req, &header_pairs)
        .map_err(|err| map_jni_error(env, err))?;
    let head_res = (|| -> Result<(StatusCode, HeaderMap), HttpError> {
        let code = env
            .call_int_method(handle.as_raw(), c"getStatusCode", c"()I", &[])
            .map_err(|err| map_jni_error(env, err))?;
        let code_u16 = u16::try_from(code).map_err(|_| HttpError::msg("android_invalid_status"))?;
        let status =
            StatusCode::from_u16(code_u16).map_err(|_| HttpError::msg("android_invalid_status"))?;
        let headers =
            read_java_headers(env, handle.as_raw()).map_err(|err| map_jni_error(env, err))?;
        Ok((status, headers))
    })();
    match head_res {
        Ok((status, headers)) => Ok((handle, status, headers)),
        Err(err) => {
            close_java_handle(env, handle.as_raw());
            Err(err)
        }
    }
}

fn invoke_open_connection<'local>(
    env: &JniEnv<'local>,
    bridge_cls: &GlobalRef,
    call: &GlobalRef,
    cfg: &TransportConfig,
    req: &TransportRequest,
    header_pairs: &[(&str, &str)],
) -> Result<LocalRef<'local>, JniError> {
    let j_method = env.new_string(req.method.as_str())?;
    let j_url = env.new_string(req.url.as_str())?;
    let (j_names, j_vals) = build_header_arrays(env, header_pairs)?;
    let j_body = env.byte_array_from_slice(&req.body)?;
    let connect_ms = i32::try_from(cfg.connect_timeout.as_millis()).unwrap_or(15_000);
    let read_ms = req
        .read_timeout
        .map_or(0, |d| i32::try_from(d.as_millis()).unwrap_or(60_000));
    let proxy_host = req.proxy.as_ref().map_or("", |p| p.host.as_str());
    let proxy_port = req.proxy.as_ref().map_or(0_i32, |p| i32::from(p.port));
    let pinned_ip = req
        .resolved_addrs
        .as_ref()
        .and_then(|v| v.first())
        .map_or_default(|a| a.ip().to_string());
    let j_proxy_host = env.new_string(proxy_host)?;
    let j_pinned_ip = env.new_string(&pinned_ip)?;
    env.call_static_object_method(
        bridge_cls.as_raw(),
        c"openConnection",
        c"(Ldev/bistre/bistre_app/AndroidHttpCall;Ljava/lang/String;Ljava/lang/String;[Ljava/lang/String;[Ljava/lang/String;[BIILjava/lang/String;ILjava/lang/String;)Ldev/bistre/bistre_app/AndroidHttpResponseHandle;",
        &[
            jval_obj(call.as_raw()),
            jval_obj(j_method.as_raw()),
            jval_obj(j_url.as_raw()),
            jval_obj(j_names.as_raw()),
            jval_obj(j_vals.as_raw()),
            jval_obj(j_body.as_raw()),
            jval_int(connect_ms),
            jval_int(read_ms),
            jval_obj(j_proxy_host.as_raw()),
            jval_int(proxy_port),
            jval_obj(j_pinned_ip.as_raw()),
        ],
    )
}

fn build_header_arrays<'local>(
    env: &JniEnv<'local>,
    headers: &[(&str, &str)],
) -> Result<(LocalRef<'local>, LocalRef<'local>), JniError> {
    let str_cls = env.find_class(c"java/lang/String")?;
    let empty = env.new_string("")?;
    let count = i32::try_from(headers.len()).unwrap_or(0);
    let names = env.new_object_array(count, str_cls.as_raw(), empty.as_raw())?;
    let vals = env.new_object_array(count, str_cls.as_raw(), empty.as_raw())?;
    for (idx, (k, v)) in headers.iter().enumerate() {
        let idx_i32 = i32::try_from(idx).map_err(|_| JniError::LengthOverflow)?;
        let jk = env.new_string(k)?;
        let jv = env.new_string(v)?;
        env.set_object_array_element(names.as_raw(), idx_i32, jk.as_raw())?;
        env.set_object_array_element(vals.as_raw(), idx_i32, jv.as_raw())?;
    }
    Ok((names, vals))
}

fn read_java_headers(env: &JniEnv<'_>, handle: jobject) -> Result<HeaderMap, JniError> {
    let sig = c"()[Ljava/lang/String;";
    let names_arr = env.call_object_method(handle, c"getHeaderNames", sig, &[])?;
    let vals_arr = env.call_object_method(handle, c"getHeaderValues", sig, &[])?;
    let count = env.get_array_length(names_arr.as_raw())?;
    let mut map = HeaderMap::new();
    for idx in 0..count {
        let jk = env.get_object_array_element(names_arr.as_raw(), idx)?;
        let jv = env.get_object_array_element(vals_arr.as_raw(), idx)?;
        let name_str = env.jstring_to_string(jk.as_raw())?;
        let val_str = env.jstring_to_string(jv.as_raw())?;
        if let Ok(name) = HeaderName::from_bytes(name_str.as_bytes())
            && let Ok(val) = HeaderValue::from_str(&val_str)
        {
            map.append(name, val);
        }
    }
    Ok(map)
}

fn stream_android_body(
    env: &JniEnv<'_>,
    handle: jobject,
    body_tx: &mpsc::Sender<Result<Bytes, HttpError>>,
) {
    loop {
        match read_next_chunk(env, handle) {
            Ok(Some(bytes)) => {
                if body_tx.blocking_send(Ok(bytes)).is_err() {
                    return;
                }
            }
            Ok(None) => return,
            Err(err) => {
                let mapped = map_jni_error(env, err);
                if body_tx.blocking_send(Err(mapped)).is_err() {
                    tracing::trace!("android body error dropped");
                }
                return;
            }
        }
    }
}

fn read_next_chunk(env: &JniEnv<'_>, handle: jobject) -> Result<Option<Bytes>, JniError> {
    let arr =
        env.call_object_method(handle, c"readChunk", c"(I)[B", &[jval_int(READ_CHUNK_SIZE)])?;
    if arr.is_null() {
        return Ok(None);
    }
    Ok(Some(Bytes::from(env.byte_array_to_vec(arr.as_raw())?)))
}

pub(super) fn close_java_handle(env: &JniEnv<'_>, handle: jobject) {
    if let Err(err) = env.call_void_method(handle, c"close", c"()V", &[]) {
        clear_pending_exception(env);
        tracing::debug!(%err, "failed to close AndroidHttpResponseHandle");
    }
}

pub(super) fn clear_pending_exception(env: &JniEnv<'_>) {
    if env.exception_check() {
        env.exception_clear();
    }
}

fn map_jni_error(env: &JniEnv<'_>, err: JniError) -> HttpError {
    if let Some(throwable) = env.exception_occurred() {
        env.exception_clear();
        let (class_name, message, is_timeout) = inspect_throwable(env, throwable);
        clear_pending_exception(env);
        return build_exception_http_error(&class_name, &message, is_timeout);
    }
    HttpError::msg(format!("android_jni:{err}"))
}

fn build_exception_http_error(class_name: &str, message: &str, is_timeout: bool) -> HttpError {
    let summary = if message.is_empty() {
        class_name.to_owned()
    } else {
        format!("{class_name}: {message}")
    };
    if is_timeout {
        HttpError::timeout(format!("android_timeout:{summary}"))
    } else {
        HttpError::msg(format!("android_jni:{summary}"))
    }
}

fn inspect_throwable<'local>(
    env: &JniEnv<'local>,
    throwable: LocalRef<'local>,
) -> (String, String, bool) {
    let top_class = throwable_class_name(env, throwable.as_raw());
    let top_msg = throwable_message(env, throwable.as_raw());
    let mut is_timeout = is_timeout_throwable(env, throwable.as_raw(), &top_class, &top_msg);
    let mut current = throwable;
    for _ in 0..MAX_EXCEPTION_CAUSE_DEPTH {
        if is_timeout {
            break;
        }
        let Ok(next) = env.call_object_method(
            current.as_raw(),
            c"getCause",
            c"()Ljava/lang/Throwable;",
            &[],
        ) else {
            clear_pending_exception(env);
            break;
        };
        if next.is_null() {
            break;
        }
        let cls = throwable_class_name(env, next.as_raw());
        let msg = throwable_message(env, next.as_raw());
        if is_timeout_throwable(env, next.as_raw(), &cls, &msg) {
            is_timeout = true;
            break;
        }
        current = next;
    }
    (top_class, top_msg, is_timeout)
}

fn is_timeout_throwable(
    env: &JniEnv<'_>,
    throwable: jobject,
    class_name: &str,
    message: &str,
) -> bool {
    match env.is_instance_of(throwable, c"java/net/SocketTimeoutException") {
        Ok(true) => return true,
        Ok(false) => {}
        Err(_) => clear_pending_exception(env),
    }
    is_timeout_signature(class_name, message)
}

fn is_timeout_signature(class_name: &str, message: &str) -> bool {
    if class_name == "java.net.SocketTimeoutException" || class_name.ends_with("TimeoutException") {
        return true;
    }
    if class_name == "java.io.InterruptedIOException" {
        let lower = message.to_ascii_lowercase();
        return lower.contains("timeout") || lower.contains("timed out");
    }
    false
}

fn throwable_class_name(env: &JniEnv<'_>, throwable: jobject) -> String {
    let res = env
        .get_object_class(throwable)
        .and_then(|cls| {
            env.call_object_method(cls.as_raw(), c"getName", c"()Ljava/lang/String;", &[])
        })
        .and_then(|name| env.jstring_to_string(name.as_raw()));
    if let Ok(name) = res {
        name
    } else {
        clear_pending_exception(env);
        "java.lang.Throwable".to_owned()
    }
}

fn throwable_message(env: &JniEnv<'_>, throwable: jobject) -> String {
    match env.call_object_method(throwable, c"getMessage", c"()Ljava/lang/String;", &[]) {
        Ok(msg) if !msg.is_null() => env.jstring_to_string(msg.as_raw()).unwrap_or_else(|_| {
            clear_pending_exception(env);
            String::new()
        }),
        Ok(_) => String::new(),
        Err(_) => {
            clear_pending_exception(env);
            String::new()
        }
    }
}
