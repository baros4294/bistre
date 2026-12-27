//! Android OS-native HTTP (`HttpURLConnection`) JNI transport.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};

use bytes::Bytes;
use http::StatusCode;
use http::header::{HeaderMap, HeaderName, HeaderValue};
use jni::objects::{
    Global, JByteArray, JClass, JObject, JObjectArray, JString, JThrowable, JValue,
};
use jni::{Env, JavaVM};
use tokio::sync::{mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};

const BODY_CHANNEL_CAP: usize = 32;
pub(super) const READ_CHUNK_SIZE: i32 = 16 * 1024;
const MAX_EXCEPTION_CAUSE_DEPTH: usize = 8;

pub(super) struct AndroidJniBridge {
    pub(super) vm: JavaVM,
    pub(super) bridge_class: Global<JClass<'static>>,
}

static ANDROID_BRIDGE: OnceLock<AndroidJniBridge> = OnceLock::new();

/// Registers the Android `JavaVM` and `AndroidHttpBridge` class reference during `JNI_OnLoad`.
pub fn register_android_jvm(vm: JavaVM, bridge_class: Global<JClass<'static>>) {
    if ANDROID_BRIDGE
        .set(AndroidJniBridge { vm, bridge_class })
        .is_err()
    {
        tracing::debug!("Android JNI HTTP bridge already registered");
    }
}

pub(super) fn android_bridge() -> Result<&'static AndroidJniBridge, HttpError> {
    ANDROID_BRIDGE
        .get()
        .ok_or_else(|| HttpError::msg("android_jni_bridge_not_initialized"))
}

struct AndroidCallHandle {
    bridge: &'static AndroidJniBridge,
    call: Global<JObject<'static>>,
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
        let res = self
            .bridge
            .vm
            .attach_current_thread(|env| -> jni::errors::Result<()> {
                if let Err(err) = env.call_method(
                    &self.call,
                    jni::jni_str!("cancel"),
                    jni::jni_sig!("()V"),
                    &[],
                ) {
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
    let mut call_res: Result<Global<JObject<'static>>, HttpError> =
        Err(HttpError::msg("android_jni_attach_failed"));
    let attach_res = bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
            call_res = env
                .call_static_method(
                    &bridge.bridge_class,
                    jni::jni_str!("createCall"),
                    jni::jni_sig!("()Ldev/bistre/bistre_app/AndroidHttpCall;"),
                    &[],
                )
                .and_then(jni::objects::JValueOwned::l)
                .and_then(|local| env.new_global_ref(local))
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
    let attach_res = bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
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
                        stream_android_body(env, &handle, &body_tx);
                    }
                    close_java_handle(env, &handle);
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
    env: &mut Env<'local>,
    bridge_cls: &Global<JClass<'static>>,
    call: &Global<JObject<'static>>,
    cfg: &TransportConfig,
    req: &TransportRequest,
) -> Result<(JObject<'local>, StatusCode, HeaderMap), HttpError> {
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
            .call_method(
                &handle,
                jni::jni_str!("getStatusCode"),
                jni::jni_sig!("()I"),
                &[],
            )
            .and_then(jni::objects::JValueOwned::i)
            .map_err(|err| map_jni_error(env, err))?;
        let code_u16 = u16::try_from(code).map_err(|_| HttpError::msg("android_invalid_status"))?;
        let status =
            StatusCode::from_u16(code_u16).map_err(|_| HttpError::msg("android_invalid_status"))?;
        let headers = read_java_headers(env, &handle).map_err(|err| map_jni_error(env, err))?;
        Ok((status, headers))
    })();
    match head_res {
        Ok((status, headers)) => Ok((handle, status, headers)),
        Err(err) => {
            close_java_handle(env, &handle);
            Err(err)
        }
    }
}

fn invoke_open_connection<'local>(
    env: &mut Env<'local>,
    bridge_cls: &Global<JClass<'static>>,
    call: &Global<JObject<'static>>,
    cfg: &TransportConfig,
    req: &TransportRequest,
    header_pairs: &[(&str, &str)],
) -> jni::errors::Result<JObject<'local>> {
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
    let call_obj: &JObject<'_> = call.as_ref();
    env.call_static_method(
        bridge_cls,
        jni::jni_str!("openConnection"),
        jni::jni_sig!("(Ldev/bistre/bistre_app/AndroidHttpCall;Ljava/lang/String;Ljava/lang/String;[Ljava/lang/String;[Ljava/lang/String;[BIILjava/lang/String;ILjava/lang/String;)Ldev/bistre/bistre_app/AndroidHttpResponseHandle;"),
        &[
            JValue::Object(call_obj),
            JValue::Object(&j_method),
            JValue::Object(&j_url),
            JValue::Object(&j_names),
            JValue::Object(&j_vals),
            JValue::Object(&j_body),
            JValue::Int(connect_ms),
            JValue::Int(read_ms),
            JValue::Object(&j_proxy_host),
            JValue::Int(proxy_port),
            JValue::Object(&j_pinned_ip),
        ],
    )?
    .l()
}

fn build_header_arrays<'local>(
    env: &mut Env<'local>,
    headers: &[(&str, &str)],
) -> jni::errors::Result<(JObjectArray<'local>, JObjectArray<'local>)> {
    let str_cls = env.find_class(jni::jni_str!("java/lang/String"))?;
    let empty = env.new_string("")?;
    let count = i32::try_from(headers.len()).unwrap_or(0);
    let names = env.new_object_array(count, &str_cls, &empty)?;
    let vals = env.new_object_array(count, &str_cls, &empty)?;
    for (idx, (k, v)) in headers.iter().enumerate() {
        let jk = env.new_string(*k)?;
        let jv = env.new_string(*v)?;
        names.set_element(env, idx, &jk)?;
        vals.set_element(env, idx, &jv)?;
    }
    Ok((names, vals))
}

fn read_java_headers(env: &mut Env<'_>, handle: &JObject<'_>) -> jni::errors::Result<HeaderMap> {
    let sig = jni::jni_sig!("()[Ljava/lang/String;");
    let names_obj = env
        .call_method(handle, jni::jni_str!("getHeaderNames"), &sig, &[])?
        .l()?;
    let vals_obj = env
        .call_method(handle, jni::jni_str!("getHeaderValues"), &sig, &[])?
        .l()?;
    let names_arr = env.cast_local::<JObjectArray<'_, JString<'_>>>(names_obj)?;
    let vals_arr = env.cast_local::<JObjectArray<'_, JString<'_>>>(vals_obj)?;
    let mut map = HeaderMap::new();
    for idx in 0..names_arr.len(env)? {
        let jk = names_arr.get_element(env, idx)?;
        let jv = vals_arr.get_element(env, idx)?;
        if let Ok(name) = HeaderName::from_bytes(jk.to_string().as_bytes())
            && let Ok(val) = HeaderValue::from_str(&jv.to_string())
        {
            map.append(name, val);
        }
    }
    Ok(map)
}

fn stream_android_body(
    env: &mut Env<'_>,
    handle: &JObject<'_>,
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

fn read_next_chunk(env: &mut Env<'_>, handle: &JObject<'_>) -> jni::errors::Result<Option<Bytes>> {
    let obj = env
        .call_method(
            handle,
            jni::jni_str!("readChunk"),
            jni::jni_sig!("(I)[B"),
            &[JValue::Int(READ_CHUNK_SIZE)],
        )?
        .l()?;
    if obj.is_null() {
        return Ok(None);
    }
    let arr = env.cast_local::<JByteArray<'_>>(obj)?;
    Ok(Some(Bytes::from(env.convert_byte_array(&arr)?)))
}

pub(super) fn close_java_handle(env: &mut Env<'_>, handle: &JObject<'_>) {
    if let Err(err) = env.call_method(handle, jni::jni_str!("close"), jni::jni_sig!("()V"), &[]) {
        clear_pending_exception(env);
        tracing::debug!(%err, "failed to close AndroidHttpResponseHandle");
    }
}

fn clear_pending_exception(env: &Env<'_>) {
    if env.exception_check() {
        env.exception_clear();
    }
}

fn map_jni_error(env: &mut Env<'_>, err: jni::errors::Error) -> HttpError {
    if let Some(throwable) = env.exception_occurred() {
        env.exception_clear();
        let (class_name, message, is_timeout) = inspect_throwable(env, throwable);
        clear_pending_exception(env);
        return build_exception_http_error(&class_name, &message, is_timeout);
    }
    if let jni::errors::Error::CaughtJavaException { name, msg, .. } = err {
        let is_timeout = is_timeout_signature(&name, &msg);
        return build_exception_http_error(&name, &msg, is_timeout);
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
    env: &mut Env<'local>,
    throwable: JThrowable<'local>,
) -> (String, String, bool) {
    let top_class = throwable_class_name(env, &throwable);
    let top_msg = throwable_message(env, &throwable);
    let mut is_timeout = is_timeout_throwable(env, &throwable, &top_class, &top_msg);
    let mut current = throwable;
    for _ in 0..MAX_EXCEPTION_CAUSE_DEPTH {
        if is_timeout {
            break;
        }
        let Ok(next) = current.get_cause(env) else {
            clear_pending_exception(env);
            break;
        };
        if next.is_null() {
            break;
        }
        let cls = throwable_class_name(env, &next);
        let msg = throwable_message(env, &next);
        if is_timeout_throwable(env, &next, &cls, &msg) {
            is_timeout = true;
            break;
        }
        current = next;
    }
    (top_class, top_msg, is_timeout)
}

fn is_timeout_throwable(
    env: &mut Env<'_>,
    throwable: &JThrowable<'_>,
    class_name: &str,
    message: &str,
) -> bool {
    match env.is_instance_of(throwable, jni::jni_str!("java/net/SocketTimeoutException")) {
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

fn throwable_class_name(env: &mut Env<'_>, throwable: &JThrowable<'_>) -> String {
    if let Ok(name) = env
        .get_object_class(throwable)
        .and_then(|cls| cls.get_name(env))
    {
        name.to_string()
    } else {
        clear_pending_exception(env);
        "java.lang.Throwable".to_owned()
    }
}

fn throwable_message(env: &mut Env<'_>, throwable: &JThrowable<'_>) -> String {
    match throwable.get_message(env) {
        Ok(msg) if !msg.is_null() => msg.to_string(),
        Ok(_) => String::new(),
        Err(_) => {
            clear_pending_exception(env);
            String::new()
        }
    }
}
