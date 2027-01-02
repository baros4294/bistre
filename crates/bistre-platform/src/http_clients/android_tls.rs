//! Android OS-native TLS byte stream backed by `javax.net.ssl.SSLSocketFactory` via JNI.

use std::io;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;
use bytes::Bytes;
use tokio::sync::mpsc;

use super::android_jni_bridge::{
    AndroidJniBridge, android_bridge, clear_pending_exception, close_java_handle,
};
use super::jni_raw::{GlobalRef, jval_int, jval_obj};
use super::transport_android::READ_CHUNK_SIZE;

/// Raw channel pair backing a TLS byte stream on Android.
pub type AndroidTlsChannels = (mpsc::Receiver<io::Result<Bytes>>, mpsc::Sender<Bytes>);

/// Establishes a TLS-verified connection to `host:port` via Android `SSLSocketFactory`.
pub async fn connect_tls_channels(
    host: &str,
    port: u16,
    timeout: Duration,
) -> BistreResult<AndroidTlsChannels> {
    let bridge =
        android_bridge().map_err(|_| bistre_runtime::errors::err_internal("live_tls_config"))?;
    let host_owned = host.to_owned();
    let connect_ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    tokio::time::timeout(
        timeout,
        bistre_runtime::task_spawn::spawn_blocking_erased(move || {
            open_android_tls_stream(bridge, &host_owned, port, connect_ms)
        }),
    )
    .await
    .map_err(|_| bistre_runtime::errors::err_provider("live_tls_timeout"))?
    .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?
}

fn open_android_tls_stream(
    bridge: &'static AndroidJniBridge,
    host: &str,
    port: u16,
    connect_ms: i32,
) -> BistreResult<AndroidTlsChannels> {
    let sock_global = open_android_tls(bridge, host, port, connect_ms)?;
    let (in_tx, in_rx) = mpsc::channel::<io::Result<Bytes>>(32);
    let (out_tx, mut out_rx) = mpsc::channel::<Bytes>(32);
    let sock_read = Arc::clone(&sock_global);
    // Dedicated lightweight OS threads keep long-lived live-voice TLS sockets off
    // Tokio's bounded `spawn_blocking` pool so SQLite/HTTP tasks never starve.
    std::thread::Builder::new()
        .name("bistre-tls-rx".to_owned())
        .stack_size(256 * 1024)
        .spawn(move || {
            run_tls_reader(bridge, &sock_read, &in_tx);
        })
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls_thread"))?;
    let sock_write = Arc::clone(&sock_global);
    if std::thread::Builder::new()
        .name("bistre-tls-tx".to_owned())
        .stack_size(256 * 1024)
        .spawn(move || {
            run_tls_writer(bridge, &sock_write, &mut out_rx);
        })
        .is_err()
    {
        if bridge
            .vm
            .attach_current_thread(|env| {
                close_java_handle(env, sock_global.as_raw());
                Ok(())
            })
            .is_err()
        {
            tracing::trace!("android tls close attach failed after tx spawn failure");
        }
        return Err(bistre_runtime::errors::err_provider("live_tls_thread"));
    }
    Ok((in_rx, out_tx))
}

fn open_android_tls(
    bridge: &AndroidJniBridge,
    host: &str,
    port: u16,
    connect_ms: i32,
) -> BistreResult<Arc<GlobalRef>> {
    bridge
        .vm
        .attach_current_thread(|env| {
            let j_host = env.new_string(host)?;
            let sock = env
                .call_static_object_method(
                    bridge.bridge_class.as_raw(),
                    c"openTlsSocket",
                    c"(Ljava/lang/String;II)Ldev/bistre/bistre_app/AndroidTlsSocketHandle;",
                    &[
                        jval_obj(j_host.as_raw()),
                        jval_int(i32::from(port)),
                        jval_int(connect_ms),
                    ],
                )
                .inspect_err(|_| clear_pending_exception(env))?;
            env.new_global_ref(bridge.vm, sock.as_raw())
                .inspect_err(|_| clear_pending_exception(env))
        })
        .map(Arc::new)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))
}

fn run_tls_reader(
    bridge: &AndroidJniBridge,
    sock: &GlobalRef,
    tx: &mpsc::Sender<io::Result<Bytes>>,
) {
    if bridge
        .vm
        .attach_current_thread(|env| {
            let Ok(read_mid) = env.get_method_id(sock.as_raw(), c"read", c"(I)[B") else {
                clear_pending_exception(env);
                if tx
                    .blocking_send(Err(io::Error::other("android_tls_read_mid")))
                    .is_err()
                {
                    tracing::trace!("android tls read_mid error send dropped");
                }
                return Ok(());
            };
            loop {
                let Ok(arr) = env.call_object_method_id(
                    sock.as_raw(),
                    read_mid,
                    &[jval_int(READ_CHUNK_SIZE)],
                ) else {
                    clear_pending_exception(env);
                    if tx
                        .blocking_send(Err(io::Error::other("android_tls_read")))
                        .is_err()
                    {
                        tracing::trace!("android tls read error send dropped");
                    }
                    return Ok(());
                };
                if arr.is_null() {
                    return Ok(());
                }
                if let Ok(bytes) = env.byte_array_to_vec(arr.as_raw()) {
                    if tx.blocking_send(Ok(Bytes::from(bytes))).is_err() {
                        return Ok(());
                    }
                } else {
                    clear_pending_exception(env);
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

fn run_tls_writer(bridge: &AndroidJniBridge, sock: &GlobalRef, out_rx: &mut mpsc::Receiver<Bytes>) {
    // Keep the thread attached once for the full session so every PCM chunk avoids
    // AttachCurrentThread/DetachCurrentThread overhead and resolves `write` jmethodID once.
    if bridge
        .vm
        .attach_current_thread(|env| {
            match env.get_method_id(sock.as_raw(), c"write", c"([B)V") {
                Ok(mid) => {
                    while let Some(data) = out_rx.blocking_recv() {
                        let write_res = env
                            .byte_array_from_slice(&data)
                            .and_then(|arr| {
                                env.call_void_method_id(
                                    sock.as_raw(),
                                    mid,
                                    &[jval_obj(arr.as_raw())],
                                )
                            })
                            .inspect_err(|_| clear_pending_exception(env));
                        if write_res.is_err() {
                            break;
                        }
                    }
                }
                Err(err) => {
                    clear_pending_exception(env);
                    tracing::warn!(?err, "android tls write method lookup failed");
                }
            }
            close_java_handle(env, sock.as_raw());
            Ok(())
        })
        .is_err()
    {
        tracing::trace!("android tls writer attach failed");
    }
}
