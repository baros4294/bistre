//! Android OS-native HTTP (`HttpURLConnection`) JNI transport.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bytes::Bytes;
use jni_sys::jobject;
use tokio::sync::{mpsc, oneshot};

use crate::http_types::{HeaderMap, HeaderName, HeaderValue, StatusCode};

use super::android_jni_bridge::{
    AndroidJniBridge, android_bridge, clear_pending_exception, close_java_handle, map_jni_error,
};
use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::jni_raw::{GlobalRef, JniEnv, JniError, LocalRef, jval_int, jval_obj};

const BODY_CHANNEL_CAP: usize = 32;
pub(super) const READ_CHUNK_SIZE: i32 = 16 * 1024;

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
        bistre_runtime::task_spawn::spawn_blocking_erased(move || {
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
    let read_mid = match env.get_method_id(handle, c"readChunk", c"(I)[B") {
        Ok(mid) => mid,
        Err(err) => {
            let mapped = map_jni_error(env, err);
            if body_tx.blocking_send(Err(mapped)).is_err() {
                tracing::trace!("android body method lookup error dropped");
            }
            return;
        }
    };
    loop {
        match read_next_chunk(env, handle, read_mid) {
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

fn read_next_chunk(
    env: &JniEnv<'_>,
    handle: jobject,
    read_mid: jni_sys::jmethodID,
) -> Result<Option<Bytes>, JniError> {
    let arr = env.call_object_method_id(handle, read_mid, &[jval_int(READ_CHUNK_SIZE)])?;
    if arr.is_null() {
        return Ok(None);
    }
    Ok(Some(Bytes::from(env.byte_array_to_vec(arr.as_raw())?)))
}
