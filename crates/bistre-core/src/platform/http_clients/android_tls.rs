//! Android OS-native TLS byte stream backed by `javax.net.ssl.SSLSocketFactory` via JNI.

use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use bistre_protocol::BistreResult;
use bytes::Bytes;
use jni::objects::{Global, JByteArray, JObject, JValue};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::mpsc;

use super::transport_android::{
    AndroidJniBridge, READ_CHUNK_SIZE, android_bridge, close_java_handle,
};

/// Async TLS byte stream backed by Android `javax.net.ssl.SSLSocketFactory` via JNI.
pub(crate) struct PlatformTlsStream {
    rx: mpsc::Receiver<io::Result<Bytes>>,
    tx: mpsc::Sender<Bytes>,
    pending: Bytes,
}

/// Establishes a TLS-verified connection to `host:port` via Android `SSLSocketFactory`.
pub(crate) async fn connect_tls_stream(
    host: &str,
    port: u16,
    timeout: Duration,
) -> BistreResult<PlatformTlsStream> {
    let bridge =
        android_bridge().map_err(|_| crate::tool_spill::err_internal("live_tls_config"))?;
    let host_owned = host.to_owned();
    let connect_ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    tokio::time::timeout(
        timeout,
        tokio::task::spawn_blocking(move || {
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
) -> BistreResult<PlatformTlsStream> {
    let sock_global = open_android_tls(bridge, host, port, connect_ms)?;
    let (in_tx, in_rx) = mpsc::channel::<io::Result<Bytes>>(32);
    let (out_tx, mut out_rx) = mpsc::channel::<Bytes>(32);
    let sock_read = Arc::clone(&sock_global);
    tokio::task::spawn_blocking(move || run_tls_reader(bridge, sock_read, in_tx));
    tokio::task::spawn_blocking(move || {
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
    Ok(PlatformTlsStream {
        rx: in_rx,
        tx: out_tx,
        pending: Bytes::new(),
    })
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
    sock: Arc<Global<JObject<'static>>>,
    tx: mpsc::Sender<io::Result<Bytes>>,
) {
    if bridge
        .vm
        .attach_current_thread(|env| -> jni::errors::Result<()> {
            loop {
                let obj = match env
                    .call_method(
                        &*sock,
                        jni::jni_str!("read"),
                        jni::jni_sig!("(I)[B"),
                        &[JValue::Int(READ_CHUNK_SIZE)],
                    )
                    .and_then(|v| v.l())
                {
                    Ok(o) => o,
                    Err(_) => {
                        if tx
                            .blocking_send(Err(io::Error::other("android_tls_read")))
                            .is_err()
                        {
                            tracing::trace!("android tls read error send dropped");
                        }
                        return Ok(());
                    }
                };
                if obj.is_null() {
                    return Ok(());
                }
                let arr = match env.cast_local::<JByteArray<'_>>(obj) {
                    Ok(a) => a,
                    Err(_) => {
                        if tx
                            .blocking_send(Err(io::Error::other("android_tls_cast")))
                            .is_err()
                        {
                            tracing::trace!("android tls cast error send dropped");
                        }
                        return Ok(());
                    }
                };
                match env.convert_byte_array(&arr) {
                    Ok(bytes) => {
                        if tx.blocking_send(Ok(Bytes::from(bytes))).is_err() {
                            return Ok(());
                        }
                    }
                    Err(_) => {
                        if tx
                            .blocking_send(Err(io::Error::other("android_tls_bytes")))
                            .is_err()
                        {
                            tracing::trace!("android tls bytes error send dropped");
                        }
                        return Ok(());
                    }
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

impl AsyncRead for PlatformTlsStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if self.pending.is_empty() {
            match self.rx.poll_recv(cx) {
                Poll::Ready(Some(Ok(bytes))) => self.pending = bytes,
                Poll::Ready(Some(Err(err))) => return Poll::Ready(Err(err)),
                Poll::Ready(None) => return Poll::Ready(Ok(())),
                Poll::Pending => return Poll::Pending,
            }
        }
        let take = self.pending.len().min(buf.remaining());
        let head = self.pending.split_to(take);
        buf.put_slice(&head);
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for PlatformTlsStream {
    fn poll_write(
        self: Pin<&mut Self>,
        _cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.tx.try_send(Bytes::copy_from_slice(buf)) {
            Ok(()) => Poll::Ready(Ok(buf.len())),
            Err(mpsc::error::TrySendError::Full(_)) => Poll::Pending,
            Err(mpsc::error::TrySendError::Closed(_)) => {
                Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, "tls_closed")))
            }
        }
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}
