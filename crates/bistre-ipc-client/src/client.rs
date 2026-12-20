//! Local IPC framing and client transport connecting desktop UI to persistent `bistre-daemon`.
//!
//! Uses length-prefixed JSON RPC frames over:
//! - Windows Named Pipe (`\\.\pipe\bistre-daemon-<16hex>`)
//! - Linux/Unix Domain Socket (`$XDG_RUNTIME_DIR/bistre-<16hex>/d.sock`)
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

pub use crate::framing::{
    IPC_EVENT_IDLE_TIMEOUT, IPC_FRAME_TIMEOUT, IPC_HEARTBEAT_INTERVAL, IPC_REPLY_TIMEOUT,
    IPC_WORK_REPLY_TIMEOUT, MAX_INLINE_IPC_FRAME_BYTES, MAX_IPC_FRAME_BYTES,
    MAX_RETAINED_FRAME_BUF_BYTES, read_ipc_frame, read_ipc_frame_when_ready, read_ipc_frame_within,
    write_ipc_frame,
};
/// Authenticated local IPC method requesting clean graceful daemon shutdown (`D5-5`).
pub const DAEMON_SHUTDOWN: &str = "daemon_shutdown";
/// Opt-in handshake method switching an IPC stream into persistent multiplexed unary mode.
pub const IPC_MUX_OPEN: &str = "ipc_mux_open";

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

fn short_data_dir_hash(data_dir: &Path) -> String {
    let key = canonical_hash_key(data_dir);
    let digest = sha256_hex(key.as_bytes());
    digest.get(..16).unwrap_or(digest.as_str()).to_owned()
}

/// Deterministic per-`data_dir` instance identifier (`bistre-<16hex>`) shared by single-instance
/// locks, tray identifiers, and IPC endpoints (`A-159`).
#[must_use]
pub fn data_dir_instance_key(data_dir: &Path) -> String {
    format!("bistre-{}", short_data_dir_hash(data_dir))
}

/// Computes the deterministic per-`data_dir` local IPC endpoint path (Windows Named Pipe or Unix socket).
#[must_use]
pub fn daemon_ipc_endpoint(data_dir: &Path) -> String {
    let short_hash = short_data_dir_hash(data_dir);

    #[cfg(windows)]
    {
        format!(r"\\.\pipe\bistre-daemon-{short_hash}")
    }

    #[cfg(not(windows))]
    {
        unix_socket_path(data_dir, &short_hash)
    }
}

#[cfg(not(windows))]
fn unix_socket_path(data_dir: &Path, short_hash: &str) -> String {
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
    use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};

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

/// Unlinks `path` ONLY if it is an actual Unix domain socket (`S_ISSOCK`).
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

/// A connection to the daemon: a named pipe on Windows, a Unix socket elsewhere.
#[cfg(windows)]
pub type DaemonStream = tokio::net::windows::named_pipe::NamedPipeClient;
/// A connection to the daemon: a named pipe on Windows, a Unix socket elsewhere.
#[cfg(unix)]
pub type DaemonStream = tokio::net::UnixStream;

/// Opens a connection to the daemon at `endpoint`, refusing one served by another account.
pub async fn open_daemon_stream(endpoint: &str) -> BistreResult<DaemonStream> {
    #[cfg(windows)]
    {
        open_windows_pipe(endpoint, true).await
    }
    #[cfg(unix)]
    {
        open_unix_socket(endpoint).await
    }
}

/// Single-attempt probe open (no 100 ms missing-pipe sleep) for fast cold-start detection.
pub(crate) async fn open_daemon_stream_probe(endpoint: &str) -> BistreResult<DaemonStream> {
    #[cfg(windows)]
    {
        open_windows_pipe(endpoint, false).await
    }
    #[cfg(unix)]
    {
        open_unix_socket(endpoint).await
    }
}

#[cfg(windows)]
async fn open_windows_pipe(endpoint: &str, retry_missing: bool) -> BistreResult<DaemonStream> {
    use std::os::windows::io::AsHandle;
    use tokio::net::windows::named_pipe::ClientOptions;
    const ERROR_FILE_NOT_FOUND: i32 = 2;
    const ERROR_PIPE_BUSY: i32 = 231;
    const SECURITY_SQOS_PRESENT: u32 = 0x0010_0000;
    const SECURITY_IDENTIFICATION: u32 = 0x0001_0000;
    let max_busy = if retry_missing { 40_u32 } else { 8_u32 };
    let max_missing = if retry_missing { 4_u32 } else { 0_u32 };
    let busy_pause = if retry_missing {
        Duration::from_millis(25)
    } else {
        Duration::from_millis(5)
    };
    let mut busy_waits = 0_u32;
    let mut missing_waits = 0_u32;
    let client = loop {
        let mut opts = ClientOptions::new();
        opts.security_qos_flags(SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION);
        match opts.open(endpoint) {
            Ok(client) => break client,
            Err(err) if err.raw_os_error() == Some(ERROR_PIPE_BUSY) && busy_waits < max_busy => {
                busy_waits += 1;
                tokio::time::sleep(busy_pause).await;
            }
            Err(err)
                if err.raw_os_error() == Some(ERROR_FILE_NOT_FOUND)
                    && missing_waits < max_missing =>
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
async fn open_unix_socket(endpoint: &str) -> BistreResult<DaemonStream> {
    let stream = tokio::net::UnixStream::connect(endpoint)
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    let peer = stream
        .peer_cred()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_peer_cred"))?;
    if peer.uid() != bistre_crypto::pipe_identity::current_uid() {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_server_foreign_user",
        ));
    }
    Ok(stream)
}

/// Executes a single RPC call against a running local `bistre-daemon` instance.
pub async fn send_daemon_rpc(
    endpoint: &str,
    request: DaemonRpcRequest,
    limit: Duration,
) -> BistreResult<DaemonRpcResponse> {
    let mut stream = open_daemon_stream(endpoint).await?;
    write_ipc_frame(&mut stream, &request).await?;
    read_ipc_frame_within(&mut stream, limit).await
}

/// Executes a single probe RPC without cold-start missing-pipe sleeps.
pub(crate) async fn send_daemon_rpc_probe(
    endpoint: &str,
    request: DaemonRpcRequest,
    limit: Duration,
) -> BistreResult<DaemonRpcResponse> {
    let mut stream = open_daemon_stream_probe(endpoint).await?;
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
    send_daemon_rpc_probe(endpoint, req, IPC_FRAME_TIMEOUT)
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
