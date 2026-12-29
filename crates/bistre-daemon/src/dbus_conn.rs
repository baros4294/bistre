//! Minimal async Unix-socket D-Bus v1 client connection (`SASL EXTERNAL`, `Hello`, `SCM_RIGHTS`).

#![cfg(target_os = "linux")]

use std::collections::VecDeque;
use std::os::fd::{AsFd, OwnedFd};
use std::os::linux::net::SocketAddrExt;
use std::os::unix::net::{SocketAddr as UnixSocketAddr, UnixStream as StdUnixStream};
use std::path::PathBuf;

use bistre_crypto::pipe_identity::{current_euid, recv_unix_with_fds};
use tokio::io::{AsyncWriteExt, Interest};
use tokio::net::UnixStream;

use crate::dbus_wire::{
    DbusMsg, DbusUnixAddr, HeaderSpec, MAX_DBUS_FDS, MSG_ERROR, MSG_METHOD_CALL, MSG_METHOD_RETURN,
    MsgWriter, decode_message, encode_message, parse_dbus_unix_addresses, peek_message_lengths,
};

const MAX_AUTH_LINE_BYTES: usize = 1024;
const READ_CHUNK_BYTES: usize = 1024;

/// Async raw Unix-socket D-Bus v1 client.
#[derive(Debug)]
pub(crate) struct DbusConn {
    stream: UnixStream,
    read_buf: Vec<u8>,
    pending_fds: VecDeque<OwnedFd>,
    queued_msgs: VecDeque<DbusMsg>,
    next_serial: u32,
}

impl DbusConn {
    /// Connects to the Linux system D-Bus (`DBUS_SYSTEM_BUS_ADDRESS` or `/run/dbus/system_bus_socket`).
    pub(crate) async fn connect_system(negotiate_unix_fd: bool) -> Result<Self, String> {
        let mut candidates = match std::env::var("DBUS_SYSTEM_BUS_ADDRESS") {
            Ok(raw) if !raw.trim().is_empty() => parse_dbus_unix_addresses(&raw),
            _ => Vec::new(),
        };
        if candidates.is_empty() {
            candidates.push(DbusUnixAddr::Path(PathBuf::from(
                "/run/dbus/system_bus_socket",
            )));
            candidates.push(DbusUnixAddr::Path(PathBuf::from(
                "/var/run/dbus/system_bus_socket",
            )));
        }
        Self::connect_candidates(&candidates, negotiate_unix_fd).await
    }

    /// Connects to the Linux session D-Bus (`DBUS_SESSION_BUS_ADDRESS` or `$XDG_RUNTIME_DIR/bus`).
    pub(crate) async fn connect_session() -> Result<Self, String> {
        let mut candidates = match std::env::var("DBUS_SESSION_BUS_ADDRESS") {
            Ok(raw) if !raw.trim().is_empty() => parse_dbus_unix_addresses(&raw),
            _ => Vec::new(),
        };
        if candidates.is_empty()
            && let Ok(runtime_dir) = std::env::var("XDG_RUNTIME_DIR")
            && !runtime_dir.trim().is_empty()
        {
            candidates.push(DbusUnixAddr::Path(PathBuf::from(runtime_dir).join("bus")));
        }
        Self::connect_candidates(&candidates, false).await
    }

    async fn connect_candidates(
        candidates: &[DbusUnixAddr],
        negotiate_unix_fd: bool,
    ) -> Result<Self, String> {
        let mut last_err = "no D-Bus Unix socket address available".to_owned();
        for addr in candidates {
            let owned_addr = addr.clone();
            let connected = bistre_core::task_spawn::spawn_blocking_erased(move || {
                connect_unix_addr_std(&owned_addr)
            })
            .await
            .map_err(|err| format!("D-Bus connect blocking task failed: {err}"))?;
            match connected {
                Ok(std_stream) => {
                    let stream = UnixStream::from_std(std_stream)
                        .map_err(|err| io_err("wrap D-Bus socket in Tokio UnixStream", &err))?;
                    return Self::connect_stream(stream, negotiate_unix_fd).await;
                }
                Err(err) => last_err = err,
            }
        }
        Err(last_err)
    }

    /// Runs SASL `EXTERNAL` auth and `org.freedesktop.DBus.Hello` over an established Unix stream.
    pub(crate) async fn connect_stream(
        stream: UnixStream,
        negotiate_unix_fd: bool,
    ) -> Result<Self, String> {
        let mut conn = Self {
            stream,
            read_buf: Vec::new(),
            pending_fds: VecDeque::new(),
            queued_msgs: VecDeque::new(),
            next_serial: 1,
        };
        conn.authenticate(negotiate_unix_fd).await?;
        let reply = conn
            .call_method(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "Hello",
                "",
                &[],
            )
            .await?;
        let _unique_name = reply.reader().read_str()?;
        conn.trim_idle_buffers();
        Ok(conn)
    }

    pub(crate) fn next_serial(&mut self) -> u32 {
        let serial = self.next_serial;
        self.next_serial = self.next_serial.wrapping_add(1).max(1);
        serial
    }

    async fn authenticate(&mut self, negotiate_unix_fd: bool) -> Result<(), String> {
        let uid_dec = current_euid().to_string();
        let mut hello = Vec::with_capacity(1 + 16 + uid_dec.len() * 2);
        hello.push(0);
        hello.extend_from_slice(b"AUTH EXTERNAL ");
        for &b in uid_dec.as_bytes() {
            hello.push(hex_nibble(b >> 4));
            hello.push(hex_nibble(b & 0x0f));
        }
        hello.extend_from_slice(b"\r\n");
        self.write_raw(&hello).await?;
        let auth_resp = self.read_crlf_line().await?;
        if !auth_resp.starts_with("OK ") {
            return Err(format!("D-Bus SASL EXTERNAL auth rejected: {auth_resp}"));
        }
        if negotiate_unix_fd {
            self.write_raw(b"NEGOTIATE_UNIX_FD\r\n").await?;
            let fd_resp = self.read_crlf_line().await?;
            if fd_resp != "AGREE_UNIX_FD" {
                return Err(format!("D-Bus UNIX_FD negotiation rejected: {fd_resp}"));
            }
        }
        self.write_raw(b"BEGIN\r\n").await
    }

    async fn write_raw(&mut self, bytes: &[u8]) -> Result<(), String> {
        self.stream
            .write_all(bytes)
            .await
            .map_err(|err| io_err("D-Bus socket write", &err))
    }

    async fn read_more(&mut self) -> Result<(), String> {
        let mut chunk = [0_u8; READ_CHUNK_BYTES];
        let (n, fds) = self
            .stream
            .async_io(Interest::READABLE, || {
                recv_unix_with_fds(self.stream.as_fd(), &mut chunk)
            })
            .await
            .map_err(|err| io_err("D-Bus socket read", &err))?;
        if n == 0 {
            return Err("D-Bus peer closed connection".to_owned());
        }
        if let Some(slice) = chunk.get(..n) {
            self.read_buf.extend_from_slice(slice);
        }
        for fd in fds {
            if self.pending_fds.len() < MAX_DBUS_FDS * 2 {
                self.pending_fds.push_back(fd);
            }
        }
        Ok(())
    }

    async fn read_crlf_line(&mut self) -> Result<String, String> {
        loop {
            if let Some(pos) = self.read_buf.windows(2).position(|w| w == b"\r\n") {
                let line = self
                    .read_buf
                    .get(..pos)
                    .map_or_default(|b| String::from_utf8_lossy(b).into_owned());
                self.read_buf.drain(..pos + 2);
                self.trim_idle_buffers();
                return Ok(line);
            }
            if self.read_buf.len() > MAX_AUTH_LINE_BYTES {
                return Err("D-Bus auth line exceeded limit".to_owned());
            }
            self.read_more().await?;
        }
    }

    /// Writes a pre-encoded D-Bus v1 frame to the socket.
    pub(crate) async fn send_raw_msg(&mut self, frame: &[u8]) -> Result<(), String> {
        self.write_raw(frame).await
    }

    /// Releases empty heap buffers so long-lived D-Bus watchers retain zero idle scratch memory.
    fn trim_idle_buffers(&mut self) {
        if self.read_buf.is_empty() && self.read_buf.capacity() > 0 {
            self.read_buf = Vec::new();
        }
        if self.pending_fds.is_empty() && self.pending_fds.capacity() > 0 {
            self.pending_fds = VecDeque::new();
        }
        if self.queued_msgs.is_empty() && self.queued_msgs.capacity() > 0 {
            self.queued_msgs = VecDeque::new();
        }
    }

    /// Reads the next framed D-Bus message, draining any queued messages first.
    pub(crate) async fn recv_msg(&mut self) -> Result<DbusMsg, String> {
        if let Some(queued) = self.queued_msgs.pop_front() {
            self.trim_idle_buffers();
            return Ok(queued);
        }
        self.recv_wire_msg().await
    }

    async fn recv_wire_msg(&mut self) -> Result<DbusMsg, String> {
        let (header_len, body_len) = loop {
            if let Some(lens) = peek_message_lengths(&self.read_buf)? {
                break lens;
            }
            self.read_more().await?;
        };
        let total = header_len
            .checked_add(body_len)
            .ok_or_else(|| "D-Bus frame size overflow".to_owned())?;
        while self.read_buf.len() < total {
            self.read_more().await?;
        }
        let decoded = self
            .read_buf
            .get(..total)
            .ok_or_else(|| "D-Bus frame truncated".to_owned())
            .and_then(|frame| decode_message(frame, header_len, Vec::new()));
        self.read_buf.drain(..total);
        let mut msg = decoded?;
        let needed_fds = usize::try_from(msg.unix_fds).unwrap_or(usize::MAX);
        if needed_fds > MAX_DBUS_FDS {
            return Err(format!("D-Bus message advertised {needed_fds} fds"));
        }
        if self.pending_fds.len() < needed_fds {
            return Err("D-Bus message missing advertised SCM_RIGHTS fds".to_owned());
        }
        msg.fds = self.pending_fds.drain(..needed_fds).collect();
        self.trim_idle_buffers();
        Ok(msg)
    }

    /// Sends a `METHOD_CALL` and returns its serial without blocking for the reply.
    pub(crate) async fn send_method_call(
        &mut self,
        destination: &str,
        path: &str,
        interface: &str,
        member: &str,
        signature: &str,
        body: &[u8],
    ) -> Result<u32, String> {
        let serial = self.next_serial();
        let frame = encode_message(
            &HeaderSpec {
                msg_type: MSG_METHOD_CALL,
                flags: 0,
                serial,
                destination: Some(destination),
                path: Some(path),
                interface: Some(interface),
                member: Some(member),
                error_name: None,
                reply_serial: None,
                signature: (!signature.is_empty()).then_some(signature),
            },
            body,
        );
        self.send_raw_msg(&frame).await?;
        Ok(serial)
    }

    /// Sends a `METHOD_CALL` and waits for its matching `METHOD_RETURN` or `ERROR` reply.
    pub(crate) async fn call_method(
        &mut self,
        destination: &str,
        path: &str,
        interface: &str,
        member: &str,
        signature: &str,
        body: &[u8],
    ) -> Result<DbusMsg, String> {
        let serial = self
            .send_method_call(destination, path, interface, member, signature, body)
            .await?;
        loop {
            let msg = self.recv_wire_msg().await?;
            if (msg.msg_type == MSG_METHOD_RETURN || msg.msg_type == MSG_ERROR)
                && msg.reply_serial == serial
            {
                if msg.msg_type == MSG_ERROR {
                    let detail = msg
                        .reader()
                        .read_str()
                        .unwrap_or_else(|_| msg.error_name.clone());
                    return Err(format!("{}: {detail}", msg.error_name));
                }
                return Ok(msg);
            }
            self.queued_msgs.push_back(msg);
        }
    }

    /// Registers a signal match rule on the bus daemon.
    pub(crate) async fn add_match(&mut self, rule: &str) -> Result<(), String> {
        let mut w = MsgWriter::new();
        w.write_str(rule);
        let _reply = self
            .call_method(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "AddMatch",
                "s",
                &w.into_bytes(),
            )
            .await?;
        Ok(())
    }
}

const fn hex_nibble(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'a' + (n - 10) }
}

#[inline(never)]
fn io_err(ctx: &str, err: &std::io::Error) -> String {
    format!("{ctx} failed: {err}")
}

fn connect_unix_addr_std(addr: &DbusUnixAddr) -> Result<StdUnixStream, String> {
    let std_stream = match addr {
        DbusUnixAddr::Path(path) => StdUnixStream::connect(path)
            .map_err(|err| format!("connect D-Bus path `{}` failed: {err}", path.display()))?,
        DbusUnixAddr::Abstract(name) => {
            let sock_addr = UnixSocketAddr::from_abstract_name(name)
                .map_err(|err| io_err("invalid D-Bus abstract socket name", &err))?;
            StdUnixStream::connect_addr(&sock_addr)
                .map_err(|err| io_err("connect D-Bus abstract socket", &err))?
        }
    };
    std_stream
        .set_nonblocking(true)
        .map_err(|err| io_err("set_nonblocking on D-Bus socket", &err))?;
    Ok(std_stream)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dbus_wire::MSG_SIGNAL;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn dbus_conn_releases_idle_read_buf_after_drain() -> Result<(), Box<dyn std::error::Error>>
    {
        let (client_stream, mut peer) = UnixStream::pair()?;
        let (send_sig_tx, send_sig_rx) = tokio::sync::oneshot::channel::<()>();
        let server = bistre_core::task_spawn::spawn_erased_value(async move {
            let mut auth_buf = [0_u8; 256];
            let auth_n = peer.read(&mut auth_buf).await?;
            assert!(auth_n > 0);
            peer.write_all(b"OK 0000\r\n").await?;
            let begin_n = peer.read(&mut auth_buf).await?;
            assert!(begin_n > 0);
            let mut hello_body = MsgWriter::new();
            hello_body.write_str(":1.42");
            let reply = encode_message(
                &HeaderSpec {
                    msg_type: MSG_METHOD_RETURN,
                    flags: 0,
                    serial: 1,
                    destination: None,
                    path: None,
                    interface: None,
                    member: None,
                    error_name: None,
                    reply_serial: Some(1),
                    signature: Some("s"),
                },
                &hello_body.into_bytes(),
            );
            peer.write_all(&reply).await?;
            assert!(send_sig_rx.await.is_ok());
            let payload = "x".repeat(4096);
            let mut sig_body = MsgWriter::new();
            sig_body.write_str(&payload);
            let signal = encode_message(
                &HeaderSpec {
                    msg_type: MSG_SIGNAL,
                    flags: 0,
                    serial: 2,
                    destination: None,
                    path: Some("/test"),
                    interface: Some("org.example.Test"),
                    member: Some("Ping"),
                    error_name: None,
                    reply_serial: None,
                    signature: Some("s"),
                },
                &sig_body.into_bytes(),
            );
            peer.write_all(&signal).await
        });

        let mut conn = DbusConn::connect_stream(client_stream, false).await?;
        assert_eq!(conn.read_buf.capacity(), 0);
        assert!(send_sig_tx.send(()).is_ok());
        let msg = conn.recv_msg().await?;
        assert_eq!(msg.member, "Ping");
        assert_eq!(conn.read_buf.capacity(), 0);
        assert_eq!(conn.pending_fds.capacity(), 0);
        assert_eq!(conn.queued_msgs.capacity(), 0);
        server.await??;
        Ok(())
    }
}
