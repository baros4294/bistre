//! Android OS-native TLS byte stream backed by `javax.net.ssl.SSLSocketFactory` via JNI.

use std::io;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;
use bytes::Bytes;
use jni::objects::{Global, JByteArray, JObject, JValue};
use tokio::sync::mpsc;

use super::transport_android::{
    AndroidJniBridge, READ_CHUNK_SIZE, android_bridge, close_java_handle,
};
use crate::media::live_voice_ws::LiveByteStream;

/// Establishes a TLS-verified connection to `host:port` via Android `SSLSocketFactory`.
pub(crate) async fn connect_tls_stream(
    host: &str,
    port: u16,
    timeout: Duration,
) -> BistreResult<LiveByteStream> {
    let bridge =
        android_bridge().map_err(|_| crate::tool_spill::err_internal("live_tls_config"))?;
    let host_owned = host.to_owned();
    let connect_ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    tokio::time::timeout(
        timeout,
        crate::task_spawn::spawn_blocking_erased(move || {
            open_android_tls_stream(bridge, &host_owned, port, connect_ms)
        }),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("live_tls_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))?
}

fn open_android_tls_stream(
    bridge: &'static AndroidJniBridge,
    host: &str,
    port: u16,
    connect_ms: i32,
) -> BistreResult<LiveByteStream> {
    let sock_global = open_android_tls(bridge, host, port, connect_ms)?;
    let (in_tx, in_rx) = mpsc::channel::<io::Result<Bytes>>(32);
    let (out_tx, mut out_rx) = mpsc::channel::<Bytes>(32);
    let sock_read = Arc::clone(&sock_global);
    crate::task_spawn::spawn_blocking_erased(move || run_tls_reader(bridge, &sock_read, &in_tx));
    crate::task_spawn::spawn_blocking_erased(move || {
        while let Some(data) = out_rx.blocking_recv() {
            if write_tls_chunk(bridge, &sock_global, &data).is_err() {
                break;
            }
        }
        if bridge
            .vm
            .attach_current_thread(|env| -> jni::errors::Result<()> {
                close_java_handle(env, &sock_global);
                Ok(())
            })
            .is_err()
        {
            tracing::trace!("android tls close attach failed");
        }
    });
    Ok(LiveByteStream::from_channels(in_rx, out_tx))
}

fn open_android_tls(
    bridge: &AndroidJniBridge,
    host: &str,
    port: u16,
    connect_ms: i32,
) -> BistreResult<Arc<Global<JObject<'static>>>> {
    bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<Global<JObject<'static>>> {
            let j_host = env.new_string(host)?;
            let sock = env
                .call_static_method(
                    &bridge.bridge_class,
                    jni::jni_str!("openTlsSocket"),
                    jni::jni_sig!(
                        "(Ljava/lang/String;II)Ldev/bistre/bistre_app/AndroidTlsSocketHandle;"
                    ),
                    &[
                        JValue::Object(&j_host),
                        JValue::Int(i32::from(port)),
                        JValue::Int(connect_ms),
                    ],
                )?
                .l()?;
            env.new_global_ref(sock)
        })
        .map(Arc::new)
        .map_err(|_| crate::tool_spill::err_provider("live_tls"))
}

fn run_tls_reader(
    bridge: &AndroidJniBridge,
    sock: &Global<JObject<'static>>,
    tx: &mpsc::Sender<io::Result<Bytes>>,
) {
    if bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
            loop {
                let Ok(obj) = env
                    .call_method(
                        sock,
                        jni::jni_str!("read"),
                        jni::jni_sig!("(I)[B"),
                        &[JValue::Int(READ_CHUNK_SIZE)],
                    )
                    .and_then(jni::objects::JValueOwned::l)
                else {
                    if tx
                        .blocking_send(Err(io::Error::other("android_tls_read")))
                        .is_err()
                    {
                        tracing::trace!("android tls read error send dropped");
                    }
                    return Ok(());
                };
                if obj.is_null() {
                    return Ok(());
                }
                let Ok(arr) = env.cast_local::<JByteArray<'_>>(obj) else {
                    if tx
                        .blocking_send(Err(io::Error::other("android_tls_cast")))
                        .is_err()
                    {
                        tracing::trace!("android tls cast error send dropped");
                    }
                    return Ok(());
                };
                if let Ok(bytes) = env.convert_byte_array(&arr) {
                    if tx.blocking_send(Ok(Bytes::from(bytes))).is_err() {
                        return Ok(());
                    }
                } else {
                    if tx
                        .blocking_send(Err(io::Error::other("android_tls_bytes")))
                        .is_err()
                    {
                        tracing::trace!("android tls bytes error send dropped");
                    }
                    return Ok(());
                }
            }
        })
        .is_err()
    {
        tracing::trace!("android tls reader attach failed");
    }
}

fn write_tls_chunk(
    bridge: &AndroidJniBridge,
    sock: &Global<JObject<'static>>,
    data: &[u8],
) -> Result<(), ()> {
    bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
            let arr = env.byte_array_from_slice(data)?;
            env.call_method(
                sock,
                jni::jni_str!("write"),
                jni::jni_sig!("([B)V"),
                &[JValue::Object(&arr)],
            )?;
            Ok(())
        })
        .map_err(|_| ())
}
