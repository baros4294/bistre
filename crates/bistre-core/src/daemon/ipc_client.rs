//! Local IPC framing and client transport connecting desktop UI to persistent `bistre-daemon`.
//!
//! Uses length-prefixed JSON RPC frames over:
//! - Windows Named Pipe (`\\.\pipe\bistre-daemon-<16hex>`)
//! - Linux/Unix Domain Socket (`$XDG_RUNTIME_DIR/bistre-daemon-<16hex>.sock`)
//!
//! Deriving the endpoint hash strictly from the canonical `data_dir` guarantees dev (`.bistre-dev/`)
//! and production (`%LOCALAPPDATA%\Bistre`) daemons never collide.

use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use bistre_crypto::sha256_hex;
use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Hard upper bound for one local IPC frame (`64 MiB`, the same as one provider stream), so an
/// export, import, or read-aloud clip fits while memory stays bounded.
pub const MAX_IPC_FRAME_BYTES: usize = 64 * 1024 * 1024;
/// Authenticated local IPC method requesting clean graceful daemon shutdown (`D5-5`).
pub const DAEMON_SHUTDOWN: &str = "daemon_shutdown";
/// Opt-in handshake method switching an IPC stream into persistent multiplexed unary mode.
pub const IPC_MUX_OPEN: &str = "ipc_mux_open";
/// Periodic heartbeat frame interval emitted by the daemon event stream (`A-080`).
pub const IPC_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);
/// Maximum silence tolerated on an open daemon event stream before detecting a half-open socket (`A-080`).
pub const IPC_EVENT_IDLE_TIMEOUT: Duration = Duration::from_secs(45);

#[cfg(windows)]
fn strip_windows_verbatim_prefix(path: PathBuf) -> PathBuf {
    let raw = path.to_string_lossy();
    if let Some(stripped) = raw.strip_prefix(r"\\?\UNC\") {
        return PathBuf::from(format!(r"\\{stripped}"));
    }
    if let Some(stripped) = raw.strip_prefix(r"\\?\") {
        return PathBuf::from(stripped);
    }
    path
}

fn normalize_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(comp.as_os_str()),
            Component::Normal(seg) => out.push(seg),
        }
    }
    out
}

/// Canonicalizes `data_dir` identically across existing and not-yet-created paths so client,
/// daemon, and keyring always derive the exact same identity (`D5-2`, `A-069`).
#[must_use]
pub fn canonical_data_dir(data_dir: &Path) -> PathBuf {
    let abs = if data_dir.is_absolute() {
        data_dir.to_path_buf()
    } else {
        std::env::current_dir().map_or_else(|_| data_dir.to_path_buf(), |cwd| cwd.join(data_dir))
    };
    let lexical = normalize_lexical(&abs);
    if let Ok(canon) = std::fs::canonicalize(&lexical) {
        #[cfg(windows)]
        return strip_windows_verbatim_prefix(canon);
        #[cfg(not(windows))]
        return canon;
    }
    // Walk up to the deepest existing ancestor so symlinks in parent directories still resolve.
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    let mut cur = lexical.as_path();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        }
        if let Ok(canon_parent) = std::fs::canonicalize(parent) {
            #[cfg(windows)]
            let mut base = strip_windows_verbatim_prefix(canon_parent);
            #[cfg(not(windows))]
            let mut base = canon_parent;
            for seg in tail.into_iter().rev() {
                base.push(seg);
            }
            return base;
        }
        cur = parent;
    }
    lexical
}

fn canonical_hash_key(data_dir: &Path) -> String {
    let canon = canonical_data_dir(data_dir);
    let mut s = canon.to_string_lossy().replace('\\', "/");
    while s.len() > 1 && s.ends_with('/') {
        s.pop();
    }
    #[cfg(windows)]
    {
        s = s.to_lowercase();
    }
    s
}

/// Computes the deterministic per-`data_dir` local IPC endpoint path (Windows Named Pipe or Unix socket).
/// Canonicalizes `data_dir` and normalizes `XDG_RUNTIME_DIR` consistently across client and daemon (`D5-2`, `A-033`).
#[must_use]
pub fn daemon_ipc_endpoint(data_dir: &Path) -> String {
    let key = canonical_hash_key(data_dir);
    let digest = sha256_hex(key.as_bytes());
    let short_hash = digest.get(..16).unwrap_or(digest.as_str());

    #[cfg(windows)]
    {
        format!(r"\\.\pipe\bistre-daemon-{short_hash}")
    }

    #[cfg(not(windows))]
    {
        unix_socket_path(data_dir, short_hash)
    }
}

#[cfg(not(windows))]
fn unix_socket_path(data_dir: &Path, short_hash: &str) -> String {
    // Keep `sun_path` well below Linux's 108-byte limit and never fall back to predictable `/tmp` (`A-033`).
    const MAX_SUN_PATH_BYTES: usize = 96;
    if let Ok(runtime_dir) = std::env::var("XDG_RUNTIME_DIR") {
        let trimmed = runtime_dir.trim();
        if !trimmed.is_empty() {
            let base = canonical_data_dir(Path::new(trimmed));
            let base_str = base.to_string_lossy();
            let clean = base_str.trim_end_matches('/');
            if base.is_absolute() && clean != "/tmp" && !clean.starts_with("/tmp/") {
                let candidate = format!("{clean}/bistre-{short_hash}/d.sock");
                if candidate.len() <= MAX_SUN_PATH_BYTES {
                    return candidate;
                }
            }
        }
    }
    let canon_dir = canonical_data_dir(data_dir);
    let dir_str = canon_dir.to_string_lossy();
    let candidate = format!("{}/d.sock", dir_str.trim_end_matches('/'));
    if candidate.len() <= MAX_SUN_PATH_BYTES {
        return candidate;
    }
    if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
        let home_base = canonical_data_dir(Path::new(&home));
        let fallback = format!(
            "{}/.local/state/bistre-{short_hash}/d.sock",
            home_base.to_string_lossy().trim_end_matches('/')
        );
        if fallback.len() <= MAX_SUN_PATH_BYTES {
            return fallback;
        }
    }
    candidate
}

/// Prepares the Unix IPC socket directory (`0o700`, owner-verified, non-symlink) and safely
/// removes any stale socket ONLY after confirming `S_ISSOCK` (`A-033`).
#[cfg(unix)]
pub fn prepare_unix_socket_dir(endpoint: &str) -> BistreResult<()> {
    use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _, PermissionsExt as _};

    let sock_path = Path::new(endpoint);
    let parent = sock_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_sock_dir")
        })?;
    bistre_protocol::ensure_private_dir(parent)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_sock_dir"))?;
    let meta = std::fs::symlink_metadata(parent)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_sock_dir"))?;
    let expected_uid = bistre_crypto::pipe_identity::current_uid();
    if meta.file_type().is_symlink()
        || !meta.is_dir()
        || meta.uid() != expected_uid
        || (meta.permissions().mode() & 0o077) != 0
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_sock_dir_unsafe",
        ));
    }
    remove_unix_socket_if_socket(sock_path)
}

/// Unlinks `path` ONLY if it is an actual Unix domain socket (`S_ISSOCK`), refusing to unlink
/// regular files, directories, or symlinks (`A-033`).
#[cfg(unix)]
pub fn remove_unix_socket_if_socket(path: &Path) -> BistreResult<()> {
    use std::os::unix::fs::FileTypeExt as _;
    match std::fs::symlink_metadata(path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_sock_stat",
        )),
        Ok(meta) if meta.file_type().is_socket() => std::fs::remove_file(path).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_sock_unlink")
        }),
        Ok(_) => Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_path_not_socket",
        )),
    }
}

/// Writes a single big-endian `u32` length-prefixed JSON frame to an async stream.
pub async fn write_ipc_frame<W, T>(writer: &mut W, value: &T) -> BistreResult<()>
where
    W: AsyncWrite + Unpin,
    T: Serialize,
{
    let payload = serde_json::to_vec(value)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
    if payload.len() > MAX_IPC_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_frame_too_large",
        ));
    }
    let len = u32::try_from(payload.len())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
    writer
        .write_all(&len.to_be_bytes())
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    writer
        .write_all(&payload)
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    writer
        .flush()
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    Ok(())
}

/// Reads a single big-endian `u32` length-prefixed JSON frame from an async stream.
pub async fn read_ipc_frame<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    read_ipc_frame_within(reader, IPC_FRAME_TIMEOUT).await
}

/// How long one frame may take to arrive (an idle client never holds a daemon slot).
pub const IPC_FRAME_TIMEOUT: Duration = Duration::from_secs(10);

/// How long the app waits for the daemon's reply, which includes the daemon's own work.
pub const IPC_REPLY_TIMEOUT: Duration = Duration::from_secs(120);

/// How long the app waits for a reply that is long work in the daemon (a run, a download, a
/// tool call). The work keeps its own tighter limits; this only bounds the wait.
pub const IPC_WORK_REPLY_TIMEOUT: Duration = Duration::from_hours(24);

/// [`read_ipc_frame`] with an explicit time limit for the whole frame. The body buffer grows
/// with the bytes that arrive, never to the declared length up front.
pub async fn read_ipc_frame_within<R, T>(reader: &mut R, limit: Duration) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    tokio::time::timeout(limit, read_ipc_frame_untimed(reader))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

async fn read_ipc_frame_untimed<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    let len = read_frame_len(reader).await?;
    read_frame_body(reader, len).await
}

/// Reads one frame of the daemon event stream with a bounded liveness timeout
/// ([`IPC_EVENT_IDLE_TIMEOUT`]) paired with periodic server heartbeats so half-open connections
/// are detected deterministically (`A-080`).
pub async fn read_ipc_frame_when_ready<R, T>(reader: &mut R) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    let len = tokio::time::timeout(IPC_EVENT_IDLE_TIMEOUT, read_frame_len(reader))
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_heartbeat_timeout")
        })??;
    tokio::time::timeout(IPC_FRAME_TIMEOUT, read_frame_body(reader, len))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

async fn read_frame_len<R: AsyncRead + Unpin>(reader: &mut R) -> BistreResult<usize> {
    let mut len_buf = [0_u8; 4];
    reader
        .read_exact(&mut len_buf)
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    let len = usize::try_from(u32::from_be_bytes(len_buf))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_len_cast"))?;
    if len == 0 || len > MAX_IPC_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_invalid_frame_len",
        ));
    }
    Ok(len)
}

pub(crate) async fn read_frame_body<R, T>(reader: &mut R, len: usize) -> BistreResult<T>
where
    R: AsyncRead + Unpin,
    T: DeserializeOwned,
{
    let mut buf = Vec::with_capacity(len.min(64 * 1024));
    let read = (&mut *reader)
        .take(u64::try_from(len).unwrap_or(u64::MAX))
        .read_to_end(&mut buf)
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    if read != len {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_short_frame",
        ));
    }
    serde_json::from_slice::<T>(&buf)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode"))
}

/// A connection to the daemon: a named pipe on Windows, a Unix socket elsewhere.
#[cfg(windows)]
pub type DaemonStream = tokio::net::windows::named_pipe::NamedPipeClient;
/// A connection to the daemon: a named pipe on Windows, a Unix socket elsewhere.
#[cfg(unix)]
pub type DaemonStream = tokio::net::UnixStream;

/// Opens a connection to the daemon at `endpoint`, refusing one served by another account
/// before anything is written to it (the endpoint name is predictable).
pub async fn open_daemon_stream(endpoint: &str) -> BistreResult<DaemonStream> {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsHandle;
        use tokio::net::windows::named_pipe::ClientOptions;
        // Win32 `ERROR_PIPE_BUSY`: every instance is taken for a moment; `ERROR_FILE_NOT_FOUND`
        // can occur briefly while the daemon rotates or binds the pipe instance.
        const ERROR_FILE_NOT_FOUND: i32 = 2;
        const ERROR_PIPE_BUSY: i32 = 231;
        // `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`: prevent pipe-server impersonation (`A-032`).
        const SECURITY_SQOS_PRESENT: u32 = 0x0010_0000;
        const SECURITY_IDENTIFICATION: u32 = 0x0001_0000;
        let mut busy_waits = 0_u32;
        let mut missing_waits = 0_u32;
        let client = loop {
            let mut opts = ClientOptions::new();
            opts.security_qos_flags(SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION);
            match opts.open(endpoint) {
                Ok(client) => break client,
                Err(err) if err.raw_os_error() == Some(ERROR_PIPE_BUSY) && busy_waits < 40 => {
                    busy_waits += 1;
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
                Err(err)
                    if err.raw_os_error() == Some(ERROR_FILE_NOT_FOUND) && missing_waits < 4 =>
                {
                    missing_waits += 1;
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
                Err(_) => return Err(BistreError::new(DiagnosticKey::DaemonUnavailable)),
            }
        };
        if !bistre_crypto::pipe_identity::pipe_server_is_current_user(client.as_handle())? {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "ipc_server_foreign_user",
            ));
        }
        Ok(client)
    }

    #[cfg(unix)]
    {
        let stream = tokio::net::UnixStream::connect(endpoint)
            .await
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        let peer = stream.peer_cred().map_err(|_| {
            BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_peer_cred")
        })?;
        if peer.uid() != bistre_crypto::pipe_identity::current_uid() {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "ipc_server_foreign_user",
            ));
        }
        Ok(stream)
    }
}

/// Executes a single RPC call against a running local `bistre-daemon` instance, waiting at
/// most `limit` for the reply.
pub async fn send_daemon_rpc(
    endpoint: &str,
    request: DaemonRpcRequest,
    limit: Duration,
) -> BistreResult<DaemonRpcResponse> {
    let mut stream = open_daemon_stream(endpoint).await?;
    write_ipc_frame(&mut stream, &request).await?;
    read_ipc_frame_within(&mut stream, limit).await
}

/// Probes whether a live `bistre-daemon` is reachable on `endpoint`.
pub async fn probe_daemon_alive(endpoint: &str) -> bool {
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "health".to_owned(),
        params: serde_json::Value::Null,
    };
    send_daemon_rpc(endpoint, req, IPC_FRAME_TIMEOUT)
        .await
        .is_ok_and(|resp| resp.error.is_none())
}

/// Sends an authenticated local IPC `daemon_shutdown` RPC to trigger graceful daemon exit (`D5-5`).
pub async fn request_daemon_shutdown(endpoint: &str) -> BistreResult<()> {
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: DAEMON_SHUTDOWN.to_owned(),
        params: serde_json::Value::Null,
    };
    let resp = send_daemon_rpc(endpoint, req, IPC_FRAME_TIMEOUT).await?;
    if let Some(err) = resp.error {
        return Err(err);
    }
    Ok(())
}

#[cfg(all(test, windows))]
mod pipe_tests {
    use super::*;

    /// The client checks who serves the pipe; a daemon running as this user is accepted
    /// and answers. (A pipe served by another account is refused before anything is written;
    /// that path needs a second Windows account and is checked live, not here.)
    #[tokio::test]
    async fn a_same_user_daemon_pipe_passes_the_identity_check() -> BistreResult<()> {
        use tokio::net::windows::named_pipe::ServerOptions;
        let endpoint = format!(r"\\.\pipe\bistre-test-{}", uuid::Uuid::now_v7().simple());
        let server = ServerOptions::new()
            .first_pipe_instance(true)
            .create(&endpoint)
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        let serve = tokio::spawn(async move {
            let mut conn = server;
            if conn.connect().await.is_err() {
                return;
            }
            if let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut conn).await {
                let resp = DaemonRpcResponse {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    request_id: req.request_id,
                    payload: serde_json::Value::Null,
                    error: None,
                };
                drop(write_ipc_frame(&mut conn, &resp).await);
            }
        });
        let resp = send_daemon_rpc(
            &endpoint,
            DaemonRpcRequest {
                protocol_version: IPC_PROTOCOL_VERSION,
                request_id: 7,
                method: "ping".to_owned(),
                params: serde_json::Value::Null,
            },
            IPC_REPLY_TIMEOUT,
        )
        .await?;
        assert!(resp.error.is_none());
        assert_eq!(resp.request_id, 7);
        drop(serve.await);
        Ok(())
    }
}

#[cfg(test)]
mod frame_tests {
    use super::*;

    /// A client that announces a frame and then goes quiet is dropped within the limit,
    /// so it cannot hold one of the daemon's connection slots.
    #[tokio::test]
    async fn a_stalled_frame_times_out() -> Result<(), Box<dyn std::error::Error>> {
        let (mut client, mut server) = tokio::io::duplex(1024);
        let declared = u32::try_from(MAX_IPC_FRAME_BYTES)?;
        client.write_all(&declared.to_be_bytes()).await?;
        client.write_all(b"{\"partial").await?;
        let started = std::time::Instant::now();
        let res =
            read_ipc_frame_within::<_, serde_json::Value>(&mut server, Duration::from_millis(200))
                .await;
        assert_eq!(
            res.err().and_then(|e| e.detail_code).as_deref(),
            Some("ipc_timeout")
        );
        assert!(started.elapsed() < Duration::from_secs(5));
        drop(client);
        Ok(())
    }
}
