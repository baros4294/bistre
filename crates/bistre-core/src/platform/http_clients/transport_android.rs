//! Android OS-native HTTP (`HttpURLConnection`) JNI transport.

use std::sync::OnceLock;

use bytes::Bytes;
use http::StatusCode;
use http::header::{HeaderMap, HeaderName, HeaderValue};
use jni::objects::{Global, JByteArray, JClass, JObject, JObjectArray, JString, JValue};
use jni::{Env, JavaVM};
use tokio::sync::{mpsc, oneshot};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};

const BODY_CHANNEL_CAP: usize = 32;
pub(super) const READ_CHUNK_SIZE: i32 = 16 * 1024;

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
        let cfg = self.cfg.clone();
        let (resp_tx, resp_rx) = oneshot::channel();
        crate::task_spawn::spawn_blocking_erased(move || {
            execute_android_http(&cfg, &req, resp_tx);
        });
        resp_rx
            .await
            .map_err(|_| HttpError::msg("android_http_response_dropped"))?
    }
}

fn execute_android_http(
    cfg: &TransportConfig,
    req: &TransportRequest,
    resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
) {
    let bridge = match android_bridge() {
        Ok(b) => b,
        Err(err) => {
            if resp_tx.send(Err(err)).is_err() {
                tracing::trace!("android bridge error dropped");
            }
            return;
        }
    };
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    let attach_res = bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
            match open_android_connection(env, &bridge.bridge_class, cfg, req) {
                Ok((handle, status, headers)) => {
                    let resp = TransportResponse {
                        status,
                        headers,
                        body: body_rx,
                        unpause: None,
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
            Ok(())
        });
    if let Err(err) = attach_res {
        tracing::debug!(%err, "failed to attach thread to Android JVM");
    }
}

fn open_android_connection<'local>(
    env: &mut Env<'local>,
    bridge_cls: &Global<JClass<'static>>,
    cfg: &TransportConfig,
    req: &TransportRequest,
) -> Result<(JObject<'local>, StatusCode, HeaderMap), HttpError> {
    let j_method = env.new_string(req.method.as_str()).map_err(jni_err)?;
    let j_url = env.new_string(req.url.as_str()).map_err(jni_err)?;
    let (j_names, j_vals) = build_header_arrays(env, &req.headers)?;
    let j_body = env.byte_array_from_slice(&req.body).map_err(jni_err)?;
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
    let j_proxy_host = env.new_string(proxy_host).map_err(jni_err)?;
    let j_pinned_ip = env.new_string(&pinned_ip).map_err(jni_err)?;
    let handle = env
        .call_static_method(
            bridge_cls,
            jni::jni_str!("openConnection"),
            jni::jni_sig!("(Ljava/lang/String;Ljava/lang/String;[Ljava/lang/String;[Ljava/lang/String;[BIILjava/lang/String;ILjava/lang/String;)Ldev/bistre/bistre_app/AndroidHttpResponseHandle;"),
            &[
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
        )
        .map_err(jni_err)?
        .l()
        .map_err(jni_err)?;
    let code = env
        .call_method(
            &handle,
            jni::jni_str!("getStatusCode"),
            jni::jni_sig!("()I"),
            &[],
        )
        .map_err(jni_err)?
        .i()
        .map_err(jni_err)?;
    let code_u16 = u16::try_from(code).map_err(|_| HttpError::msg("android_invalid_status"))?;
    let status =
        StatusCode::from_u16(code_u16).map_err(|_| HttpError::msg("android_invalid_status"))?;
    let headers = read_java_headers(env, &handle)?;
    Ok((handle, status, headers))
}

fn build_header_arrays<'local>(
    env: &mut Env<'local>,
    headers: &HeaderMap,
) -> Result<(JObjectArray<'local>, JObjectArray<'local>), HttpError> {
    let str_cls = env
        .find_class(jni::jni_str!("java/lang/String"))
        .map_err(jni_err)?;
    let empty = env.new_string("").map_err(jni_err)?;
    let count = i32::try_from(headers.len()).unwrap_or(0);
    let names = env
        .new_object_array(count, &str_cls, &empty)
        .map_err(jni_err)?;
    let vals = env
        .new_object_array(count, &str_cls, &empty)
        .map_err(jni_err)?;
    for (idx, (k, v)) in headers.iter().enumerate() {
        let jk = env.new_string(k.as_str()).map_err(jni_err)?;
        let jv = env
            .new_string(
                v.to_str()
                    .map_err(|_| HttpError::msg("invalid_header_val"))?,
            )
            .map_err(jni_err)?;
        names.set_element(env, idx, &jk).map_err(jni_err)?;
        vals.set_element(env, idx, &jv).map_err(jni_err)?;
    }
    Ok((names, vals))
}

fn read_java_headers(env: &mut Env<'_>, handle: &JObject<'_>) -> Result<HeaderMap, HttpError> {
    let names_obj = env
        .call_method(
            handle,
            jni::jni_str!("getHeaderNames"),
            jni::jni_sig!("()[Ljava/lang/String;"),
            &[],
        )
        .map_err(jni_err)?
        .l()
        .map_err(jni_err)?;
    let vals_obj = env
        .call_method(
            handle,
            jni::jni_str!("getHeaderValues"),
            jni::jni_sig!("()[Ljava/lang/String;"),
            &[],
        )
        .map_err(jni_err)?
        .l()
        .map_err(jni_err)?;
    let names_arr = env
        .cast_local::<JObjectArray<'_, JString<'_>>>(names_obj)
        .map_err(jni_err)?;
    let vals_arr = env
        .cast_local::<JObjectArray<'_, JString<'_>>>(vals_obj)
        .map_err(jni_err)?;
    let len = names_arr.len(env).map_err(jni_err)?;
    let mut map = HeaderMap::new();
    for idx in 0..len {
        let jk = names_arr.get_element(env, idx).map_err(jni_err)?;
        let jv = vals_arr.get_element(env, idx).map_err(jni_err)?;
        let k_str = jk.to_string();
        let v_str = jv.to_string();
        if let Ok(name) = HeaderName::from_bytes(k_str.as_bytes())
            && let Ok(val) = HeaderValue::from_str(&v_str)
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
        let res = env.call_method(
            handle,
            jni::jni_str!("readChunk"),
            jni::jni_sig!("(I)[B"),
            &[JValue::Int(READ_CHUNK_SIZE)],
        );
        let obj = match res.and_then(jni::objects::JValueOwned::l) {
            Ok(o) => o,
            Err(err) => {
                if body_tx.blocking_send(Err(jni_err(err))).is_err() {
                    tracing::trace!("android body error dropped");
                }
                return;
            }
        };
        if obj.is_null() {
            return;
        }
        let arr = match env.cast_local::<JByteArray<'_>>(obj) {
            Ok(a) => a,
            Err(err) => {
                if body_tx.blocking_send(Err(jni_err(err))).is_err() {
                    tracing::trace!("android byte array cast error dropped");
                }
                return;
            }
        };
        match env.convert_byte_array(&arr) {
            Ok(bytes) => {
                if body_tx.blocking_send(Ok(Bytes::from(bytes))).is_err() {
                    return;
                }
            }
            Err(err) => {
                if body_tx.blocking_send(Err(jni_err(err))).is_err() {
                    tracing::trace!("android byte array error dropped");
                }
                return;
            }
        }
    }
}

pub(super) fn close_java_handle(env: &mut Env<'_>, handle: &JObject<'_>) {
    if let Err(err) = env.call_method(handle, jni::jni_str!("close"), jni::jni_sig!("()V"), &[]) {
        tracing::debug!(%err, "failed to close AndroidHttpResponseHandle");
    }
}

#[expect(
    clippy::needless_pass_by_value,
    reason = "Used as a function pointer callback in Result::map_err."
)]
fn jni_err(err: jni::errors::Error) -> HttpError {
    HttpError::msg(format!("android_jni:{err}"))
}
