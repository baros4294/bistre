//! Unit and integration tests for encrypted WebDAV/S3 snapshot sync, archive confinement,
//! vault-only credential storage, and conflict detection.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use bistre_crypto::VaultKey;
use bistre_protocol::{
    BistreError, DiagnosticKey, NodeRole, ProviderDialect, SyncBackendKind, SyncConfigInput,
    ThreadMode, atomic_write_bytes_private, ensure_private_dir, lock_or_recover,
    sanitize_attachment_rel_path,
};
use reqwest::StatusCode;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::Barrier;

use crate::InProcessEngine;
use crate::http_clients::sync_client;
use crate::sync::backend::{
    PutOutcome, PutPrecondition, RemoteObject, append_path_segments,
    check_sync_conditional_put_response, check_sync_put_response, map_sync_http_status,
    read_sync_get_response,
};
use crate::sync::s3_sigv4::{format_amz_timestamps, sign_s3_headers_at};
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[derive(Default)]
pub(super) struct MockRemoteStore {
    objects: Mutex<HashMap<String, (Vec<u8>, String)>>,
    auth_headers: Mutex<Vec<String>>,
    methods: Mutex<Vec<String>>,
    etag_seq: AtomicU64,
    omit_etag: AtomicBool,
    manifest_barrier: Mutex<Option<(Arc<Barrier>, AtomicUsize)>>,
    manifest_pause: Mutex<Option<(Arc<Barrier>, Arc<Barrier>)>>,
}

impl MockRemoteStore {
    pub(super) fn arm_manifest_barrier(&self, parties: usize) {
        *lock_or_recover(&self.manifest_barrier, "mock_barrier") =
            Some((Arc::new(Barrier::new(parties)), AtomicUsize::new(parties)));
    }

    pub(super) fn arm_manifest_pause(&self) -> (Arc<Barrier>, Arc<Barrier>) {
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        *lock_or_recover(&self.manifest_pause, "mock_pause") =
            Some((Arc::clone(&entered), Arc::clone(&release)));
        (entered, release)
    }

    fn take_barrier_ticket(&self) -> Option<Arc<Barrier>> {
        let guard = lock_or_recover(&self.manifest_barrier, "mock_barrier");
        let (barrier, rem) = guard.as_ref()?;
        rem.try_update(Ordering::SeqCst, Ordering::SeqCst, |v| v.checked_sub(1))
            .map_or(None, |_| Some(Arc::clone(barrier)))
    }

    fn take_manifest_pause(&self) -> Option<(Arc<Barrier>, Arc<Barrier>)> {
        lock_or_recover(&self.manifest_pause, "mock_pause").take()
    }
}

pub(super) async fn start_mock_http_storage(
    store: Arc<MockRemoteStore>,
) -> Result<(String, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                break;
            };
            tokio::spawn(handle_mock_http_connection(stream, Arc::clone(&store)));
        }
    });
    Ok((format!("http://127.0.0.1:{}", addr.port()), handle))
}

async fn read_mock_http_request(
    stream: &mut tokio::net::TcpStream,
) -> Option<(Vec<u8>, usize, usize)> {
    let mut raw = Vec::new();
    let mut buf = [0_u8; 4096];
    let mut header_end = None;
    let mut content_len = 0_usize;
    loop {
        let Ok(n) = stream.read(&mut buf).await else {
            return None;
        };
        if n == 0 {
            break;
        }
        if let Some(slice) = buf.get(..n) {
            raw.extend_from_slice(slice);
        }
        if header_end.is_none()
            && let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n")
        {
            header_end = Some(pos + 4);
            let head_str = String::from_utf8_lossy(raw.get(..pos).unwrap_or(&[]));
            for line in head_str.lines() {
                if let Some((k, v)) = line.split_once(':')
                    && k.eq_ignore_ascii_case("content-length")
                {
                    content_len = v.trim().parse::<usize>().unwrap_or(0);
                }
            }
        }
        if let Some(end) = header_end
            && raw.len() >= end + content_len
        {
            break;
        }
    }
    Some((raw, header_end?, content_len))
}

fn handle_mock_put(
    store: &MockRemoteStore,
    path: String,
    body: Vec<u8>,
    if_match: Option<&str>,
    if_none_match: Option<&str>,
) -> (&'static str, Option<String>) {
    let mut objs = lock_or_recover(&store.objects, "mock_obj");
    if if_none_match == Some("*") && objs.contains_key(&path) {
        return ("412 Precondition Failed", None);
    }
    if let Some(exp) = if_match
        && objs.get(&path).is_none_or(|(_, tag)| tag != exp)
    {
        return ("412 Precondition Failed", None);
    }
    let etag = format!(
        "\"etag-{}\"",
        store.etag_seq.fetch_add(1, Ordering::SeqCst) + 1
    );
    objs.insert(path, (body, etag.clone()));
    (
        "201 Created",
        (!store.omit_etag.load(Ordering::SeqCst)).then_some(etag),
    )
}

async fn handle_mock_http_connection(
    mut stream: tokio::net::TcpStream,
    store: Arc<MockRemoteStore>,
) {
    let Some((raw, end, content_len)) = read_mock_http_request(&mut stream).await else {
        return;
    };
    let head_str = String::from_utf8_lossy(raw.get(..end).unwrap_or(&[]));
    let mut lines = head_str.lines();
    let req_line = lines.next().unwrap_or_default();
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_owned();
    let path = parts.next().unwrap_or("/").to_owned();
    let mut if_match = None;
    let mut if_none_match = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.eq_ignore_ascii_case("authorization") {
                lock_or_recover(&store.auth_headers, "mock_auth").push(v.trim().to_owned());
            } else if k.eq_ignore_ascii_case("if-match") {
                if_match = Some(v.trim().to_owned());
            } else if k.eq_ignore_ascii_case("if-none-match") {
                if_none_match = Some(v.trim().to_owned());
            }
        }
    }
    lock_or_recover(&store.methods, "mock_methods").push(method.clone());
    let body = raw
        .get(end..end.saturating_add(content_len))
        .unwrap_or(&[])
        .to_vec();

    let (status, resp_body, resp_etag) = match method.as_str() {
        "PROPFIND" | "OPTIONS" | "HEAD" => ("200 OK", Vec::new(), None),
        "MKCOL" => ("201 Created", Vec::new(), None),
        "PUT" => {
            let (st, etag) = handle_mock_put(
                &store,
                path,
                body,
                if_match.as_deref(),
                if_none_match.as_deref(),
            );
            (st, Vec::new(), etag)
        }
        "GET" => {
            let fetched = lock_or_recover(&store.objects, "mock_obj")
                .get(&path)
                .cloned();
            if path.ends_with("/manifest.json") {
                if let Some((entered, release)) = store.take_manifest_pause() {
                    entered.wait().await;
                    release.wait().await;
                }
                if let Some(barrier) = store.take_barrier_ticket() {
                    barrier.wait().await;
                }
            }
            match fetched {
                Some((bytes, tag)) => (
                    "200 OK",
                    bytes,
                    (!store.omit_etag.load(Ordering::SeqCst)).then_some(tag),
                ),
                None => ("404 Not Found", Vec::new(), None),
            }
        }
        _ => ("405 Method Not Allowed", Vec::new(), None),
    };
    let etag_line = resp_etag
        .as_deref()
        .map_or_else(String::new, |e| format!("ETag: {e}\r\n"));
    let resp_head = format!(
        "HTTP/1.1 {status}\r\n{etag_line}Content-Length: {}\r\nConnection: close\r\n\r\n",
        resp_body.len()
    );
    let Ok(()) = stream.write_all(resp_head.as_bytes()).await else {
        return;
    };
    let Ok(()) = stream.write_all(&resp_body).await else {
        return;
    };
}

pub(super) async fn setup_webdav_device(
    engine: &InProcessEngine,
    base_url: &str,
) -> Result<bistre_protocol::SyncConfigView, Box<dyn std::error::Error>> {
    Ok(engine
        .save_sync_config(SyncConfigInput {
            backend: SyncBackendKind::WebDav,
            endpoint: base_url.to_owned(),
            remote_prefix: "bistre-sync".to_owned(),
            username: "alice".to_owned(),
            secret: Some("dav-pass-123".to_owned()),
            include_providers: false,
            remember_passphrase: false,
            ..Default::default()
        })
        .await?)
}

pub(super) fn seed_device_with_attachment_and_provider(
    dir: &std::path::Path,
    engine: &InProcessEngine,
) -> Result<String, Box<dyn std::error::Error>> {
    let thread =
        engine
            .storage
            .create_thread(None, "Secret Project Plan", ThreadMode::Act, None, None)?;
    let att_dir = dir.join("attachments");
    ensure_private_dir(&att_dir)?;
    atomic_write_bytes_private(&att_dir.join("note.txt"), b"Confidential attachment bytes")?;
    let meta = r#"{"attachments":[{"id":"a1","name":"note.txt","mime_type":"text/plain","blob_rel_path":"attachments/note.txt","size_bytes":29,"blake3_hex":"0000"}]}"#;
    engine.storage.append_node(
        thread.id,
        None,
        NodeRole::User,
        "Super secret user message".to_owned(),
        Some(meta.to_owned()),
    )?;
    let prov = engine.storage.create_provider(
        "My Custom Provider",
        ProviderDialect::CustomOpenAi,
        "https://example.invalid/v1",
        "test-chat-model",
        "",
        "",
    )?;
    engine.vault.put(
        &InProcessEngine::vault_key(&prov.id),
        b"sk-top-secret-key-999",
    )?;
    Ok(prov.id)
}

#[tokio::test]
async fn webdav_push_pull_round_trip_encrypts_data_and_excludes_providers() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (base_url, server_handle) = start_mock_http_storage(Arc::clone(&store)).await?;
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    let engine_b = InProcessEngine::open(dir_b.path(), Some(VaultKey::generate()?))?;
    let prov_id = seed_device_with_attachment_and_provider(dir_a.path(), &engine_a)?;

    let saved_a = setup_webdav_device(&engine_a, &base_url).await?;
    assert!(saved_a.has_credentials && !saved_a.has_cached_passphrase);
    let raw_kv = engine_a
        .storage
        .get_kv_meta("sync.snapshot_config_v1")?
        .unwrap_or_default();
    assert!(!raw_kv.contains("dav-pass-123"));

    let test_res = engine_a.test_sync_connection().await?;
    assert!(test_res.reachable && !test_res.has_remote_snapshot);

    let push_a = engine_a
        .push_sync_snapshot(Some("my-sync-passphrase".to_owned()), false)
        .await?;
    assert_eq!(push_a.status, "pushed");
    let manifest_a = push_a.manifest.ok_or("expected manifest")?;
    assert_eq!(manifest_a.revision, 1);

    {
        let objects = lock_or_recover(&store.objects, "mock_obj");
        let snap_key = format!("/bistre-sync/{}", manifest_a.snapshot_object);
        let snap_bytes = &objects.get(&snap_key).ok_or("snapshot object missing")?.0;
        assert!(snap_bytes.starts_with(b"BISTRE-SYNC\0"));
        assert!(!snap_bytes.windows(12).any(|w| w == b"Super secret"));
        assert!(!snap_bytes.windows(12).any(|w| w == b"sk-top-secre"));
    }

    setup_webdav_device(&engine_b, &base_url).await?;
    let tray_notify = engine_b.tray_config_changed();
    let mut events_rx = engine_b.subscribe_events();
    let tray_pull = tray_notify.notified();
    tokio::pin!(tray_pull);
    tray_pull.as_mut().enable();
    let pull_b = engine_b
        .pull_sync_snapshot(Some("my-sync-passphrase".to_owned()))
        .await?;
    tokio::time::timeout(std::time::Duration::from_secs(1), tray_pull).await?;
    assert_eq!(engine_b.latest_event_cursor().await?.epoch, 1);
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(1), events_rx.recv()).await??,
        bistre_protocol::EngineEvent::EventStreamRestored
    );
    assert_eq!(pull_b.manifest.revision, 1);
    assert_eq!(pull_b.restore.thread_count, 1);
    assert_eq!(pull_b.restore.restored_attachments, 1);
    assert_eq!(pull_b.restore.restored_providers, 0);
    assert_eq!(
        std::fs::read(dir_b.path().join("attachments/note.txt"))?,
        b"Confidential attachment bytes"
    );
    assert!(
        engine_b
            .vault
            .get(&InProcessEngine::vault_key(&prov_id))?
            .is_none()
    );
    server_handle.abort();
    Ok(())
}

#[tokio::test]
async fn webdav_push_detects_stale_conflict_and_allows_force_overwrite() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (base_url, server_handle) = start_mock_http_storage(Arc::clone(&store)).await?;
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    let engine_b = InProcessEngine::open(dir_b.path(), Some(VaultKey::generate()?))?;
    setup_webdav_device(&engine_a, &base_url).await?;
    setup_webdav_device(&engine_b, &base_url).await?;

    let push_a = engine_a
        .push_sync_snapshot(Some("my-sync-passphrase".to_owned()), false)
        .await?;
    assert_eq!(push_a.status, "pushed");

    let stale_push = engine_b
        .push_sync_snapshot(Some("my-sync-passphrase".to_owned()), false)
        .await?;
    assert_eq!(stale_push.status, "conflict");
    assert_eq!(
        stale_push.remote_manifest.as_ref().map(|m| m.revision),
        Some(1)
    );

    let forced = engine_b
        .push_sync_snapshot(Some("my-sync-passphrase".to_owned()), true)
        .await?;
    assert_eq!(forced.status, "pushed");
    assert_eq!(forced.manifest.as_ref().map(|m| m.revision), Some(2));

    server_handle.abort();
    Ok(())
}

fn s3_test_config(endpoint: String, include_providers: bool) -> SyncConfigInput {
    SyncConfigInput {
        backend: SyncBackendKind::S3,
        endpoint,
        bucket: "bistre-bucket".to_owned(),
        region: "us-east-1".to_owned(),
        remote_prefix: "vault".to_owned(),
        username: "AKIAEXAMPLEKEY".to_owned(),
        secret: Some("wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".to_owned()),
        include_providers,
        remember_passphrase: include_providers,
        cached_passphrase: include_providers.then(|| "cached-pass-42".to_owned()),
        ..Default::default()
    }
}

#[tokio::test]
async fn s3_backend_signs_sigv4_and_syncs_opt_in_providers() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (base_url, server_handle) = start_mock_http_storage(Arc::clone(&store)).await?;

    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    let engine_b = InProcessEngine::open(dir_b.path(), Some(VaultKey::generate()?))?;

    let prov = engine_a.storage.create_provider(
        "Synced Provider",
        ProviderDialect::CustomOpenAi,
        "https://example.invalid/v1",
        "test-chat-model",
        "",
        "",
    )?;
    engine_a.vault.put(
        &InProcessEngine::vault_key(&prov.id),
        b"sk-opt-in-secret-777",
    )?;

    let cfg = s3_test_config(base_url, true);
    engine_a.save_sync_config(cfg.clone()).await?;
    engine_b.save_sync_config(cfg).await?;

    // Uses cached passphrase from vault when None is passed.
    let pushed = engine_a.push_sync_snapshot(None, false).await?;
    assert_eq!(pushed.status, "pushed");

    // Verify AWS SigV4 Authorization headers were sent.
    {
        let auths = lock_or_recover(&store.auth_headers, "mock_auth");
        assert!(
            auths
                .iter()
                .any(|h| h.starts_with("AWS4-HMAC-SHA256 Credential=AKIAEXAMPLEKEY/"))
        );
    }

    let pulled = engine_b.pull_sync_snapshot(None).await?;
    assert_eq!(pulled.restore.restored_providers, 1);
    let restored_key = engine_b
        .vault
        .get(&InProcessEngine::vault_key(&prov.id))?
        .ok_or("expected restored provider key")?;
    assert_eq!(restored_key.as_slice(), b"sk-opt-in-secret-777");

    server_handle.abort();
    Ok(())
}

#[test]
fn archive_path_confinement_and_sigv4_timestamps_are_valid() -> TestResult {
    assert_eq!(
        sanitize_attachment_rel_path("attachments/abc.png").as_deref(),
        Some("attachments/abc.png")
    );
    assert!(sanitize_attachment_rel_path("attachments/../bistre.sqlite").is_none());
    assert!(sanitize_attachment_rel_path("/etc/passwd").is_none());
    assert!(sanitize_attachment_rel_path("media/other.png").is_none());

    let (amz_date, date_stamp) = format_amz_timestamps(1_700_000_000);
    assert_eq!(date_stamp, "20231114");
    assert_eq!(amz_date, "20231114T221320Z");

    let url = reqwest::Url::parse("https://s3.example.com/my-bucket/manifest.json")?;
    let headers = sign_s3_headers_at(
        "GET",
        &url,
        "us-east-1",
        "AKIDEXAMPLE",
        "SECRETEXAMPLE",
        b"",
        &amz_date,
        &date_stamp,
        &[],
    )?;
    assert!(headers.contains_key("authorization"));
    assert!(headers.contains_key("x-amz-content-sha256"));
    Ok(())
}

#[test]
fn map_sync_http_status_maps_auth_and_http_errors() {
    assert_eq!(
        map_sync_http_status(StatusCode::UNAUTHORIZED, "s3_get"),
        BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, "s3_get_auth")
    );
    assert_eq!(
        map_sync_http_status(StatusCode::FORBIDDEN, "webdav_put"),
        BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, "webdav_put_auth")
    );
    assert_eq!(
        map_sync_http_status(StatusCode::INTERNAL_SERVER_ERROR, "s3_put"),
        BistreError::with_detail(DiagnosticKey::SyncFailed, "s3_put_http_500")
    );
    assert_eq!(
        map_sync_http_status(StatusCode::SERVICE_UNAVAILABLE, "webdav_test"),
        BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_test_http_503")
    );
}

#[test]
fn append_path_segments_handles_trailing_slashes_and_empty_segments() -> TestResult {
    let without_slash = reqwest::Url::parse("https://storage.example.com/dav")?;
    assert_eq!(
        append_path_segments(&without_slash, "bistre/manifest.json")?.as_str(),
        "https://storage.example.com/dav/bistre/manifest.json"
    );

    let with_slash = reqwest::Url::parse("https://storage.example.com/dav/")?;
    assert_eq!(
        append_path_segments(&with_slash, "/bistre//snapshots/snap-1.bin/")?.as_str(),
        "https://storage.example.com/dav/bistre/snapshots/snap-1.bin"
    );

    let root = reqwest::Url::parse("https://s3.example.com/")?;
    assert_eq!(
        append_path_segments(&root, "my-bucket")?.as_str(),
        "https://s3.example.com/my-bucket"
    );

    assert_eq!(
        append_path_segments(&with_slash, "///")?.as_str(),
        "https://storage.example.com/dav"
    );

    let cannot_be_base = reqwest::Url::parse("data:text/plain,hello")?;
    assert_eq!(
        append_path_segments(&cannot_be_base, "a/b"),
        Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_endpoint_invalid"
        ))
    );
    Ok(())
}

#[test]
fn check_sync_put_response_accepts_success_and_maps_failures() {
    assert_eq!(check_sync_put_response(StatusCode::OK, "s3_put"), Ok(()));
    assert_eq!(
        check_sync_put_response(StatusCode::CREATED, "webdav_put"),
        Ok(())
    );
    assert_eq!(
        check_sync_put_response(StatusCode::NO_CONTENT, "webdav_put"),
        Ok(())
    );
    assert_eq!(
        check_sync_put_response(StatusCode::UNAUTHORIZED, "s3_put"),
        Err(BistreError::with_detail(
            DiagnosticKey::ProviderAuthFailed,
            "s3_put_auth"
        ))
    );
    assert_eq!(
        check_sync_put_response(StatusCode::FORBIDDEN, "webdav_put"),
        Err(BistreError::with_detail(
            DiagnosticKey::ProviderAuthFailed,
            "webdav_put_auth"
        ))
    );
    assert_eq!(
        check_sync_put_response(StatusCode::BAD_GATEWAY, "s3_put"),
        Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "s3_put_http_502"
        ))
    );
}

#[tokio::test]
async fn read_sync_get_response_handles_not_found_errors_and_size_cap() -> TestResult {
    let server = MockServer::start(vec![
        Scripted::status(404),
        Scripted::status(401),
        Scripted::status(500),
        Scripted::bytes(b"payload-ok").with_header("ETag", "\"etag-ok\""),
        Scripted::bytes(b"payload-exceeding-limit"),
    ])
    .await?;
    let client = sync_client()?;

    let resp_404 = client.get(server.base()).send().await?;
    assert_eq!(
        read_sync_get_response(resp_404, 64, "s3_get", "s3_get_read").await?,
        None
    );

    let resp_401 = client.get(server.base()).send().await?;
    assert_eq!(
        read_sync_get_response(resp_401, 64, "s3_get", "s3_get_read").await,
        Err(BistreError::with_detail(
            DiagnosticKey::ProviderAuthFailed,
            "s3_get_auth"
        ))
    );

    let resp_500 = client.get(server.base()).send().await?;
    assert_eq!(
        read_sync_get_response(resp_500, 64, "webdav_get", "webdav_get_read").await,
        Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "webdav_get_http_500"
        ))
    );

    let resp_ok = client.get(server.base()).send().await?;
    assert_eq!(
        read_sync_get_response(resp_ok, 64, "s3_get", "s3_get_read").await?,
        Some(RemoteObject {
            bytes: b"payload-ok".to_vec(),
            etag: Some("\"etag-ok\"".to_owned()),
        })
    );

    let resp_too_large = client.get(server.base()).send().await?;
    assert_eq!(
        read_sync_get_response(resp_too_large, 8, "webdav_get", "webdav_get_read").await,
        Err(BistreError::with_detail(
            DiagnosticKey::SyncFailed,
            "sync_snapshot_too_large"
        ))
    );
    Ok(())
}

#[test]
fn sign_s3_headers_at_conditional_headers() -> TestResult {
    let url = reqwest::Url::parse("https://s3.example.com/my-bucket/manifest.json")?;
    let (amz_date, date_stamp) = format_amz_timestamps(1_700_000_000);
    let sign = |extra: &[(&str, &str)]| {
        sign_s3_headers_at(
            "PUT",
            &url,
            "us-east-1",
            "AKIDEXAMPLE",
            "SECRETEXAMPLE",
            b"{}",
            &amz_date,
            &date_stamp,
            extra,
        )
    };
    let hval =
        |m: &reqwest::header::HeaderMap, k: &str| -> Result<String, Box<dyn std::error::Error>> {
            Ok(m.get(k).ok_or(k)?.to_str()?.to_owned())
        };
    let base = sign(&[])?;
    assert_eq!(
        hval(&base, "authorization")?,
        "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20231114/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=2489ce32ecbeaa3879e3d0599ad6f02f9a7ce9532ffb80868f41e8e474e15e60"
    );
    assert!(!base.contains_key("if-match") && !base.contains_key("if-none-match"));

    let im = sign(&[("if-match", "\"etag-7\"")])?;
    assert_eq!(
        hval(&im, "authorization")?,
        "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20231114/us-east-1/s3/aws4_request, SignedHeaders=host;if-match;x-amz-content-sha256;x-amz-date, Signature=777911baea5dd892bbe5f03a57b83aa7ea6f53b1ca80688153056a7a7221c8d2"
    );
    assert_eq!(hval(&im, "if-match")?, "\"etag-7\"");

    let inm = sign(&[("if-none-match", "*")])?;
    assert!(
        hval(&inm, "authorization")?
            .contains("SignedHeaders=host;if-none-match;x-amz-content-sha256;x-amz-date,")
    );
    assert_eq!(hval(&inm, "if-none-match")?, "*");
    Ok(())
}

#[test]
fn check_sync_conditional_put_preconditions() {
    let im = PutPrecondition::IfMatch("\"etag-1\"".to_owned());
    let cases = [
        (
            StatusCode::PRECONDITION_FAILED,
            "webdav_put",
            &im,
            false,
            Ok(PutOutcome::PreconditionFailed),
        ),
        (
            StatusCode::PRECONDITION_FAILED,
            "s3_put",
            &PutPrecondition::IfNoneMatch,
            true,
            Ok(PutOutcome::PreconditionFailed),
        ),
        (
            StatusCode::CONFLICT,
            "s3_put",
            &im,
            true,
            Ok(PutOutcome::PreconditionFailed),
        ),
        (
            StatusCode::CONFLICT,
            "webdav_put",
            &im,
            false,
            Err(BistreError::with_detail(
                DiagnosticKey::SyncFailed,
                "webdav_put_http_409",
            )),
        ),
        (
            StatusCode::PRECONDITION_FAILED,
            "s3_put",
            &PutPrecondition::Unconditional,
            true,
            Err(BistreError::with_detail(
                DiagnosticKey::SyncFailed,
                "s3_put_http_412",
            )),
        ),
    ];
    for (st, op, pre, s3, expected) in cases {
        assert_eq!(
            check_sync_conditional_put_response(st, op, pre, s3),
            expected
        );
    }
}

async fn run_concurrent_push_race(s3_mode: bool) -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (base_url, server_handle) = start_mock_http_storage(Arc::clone(&store)).await?;
    let (dir_a, dir_b) = (tempfile::tempdir()?, tempfile::tempdir()?);
    let engine_a = InProcessEngine::open(dir_a.path(), Some(VaultKey::generate()?))?;
    let engine_b = InProcessEngine::open(dir_b.path(), Some(VaultKey::generate()?))?;
    let manifest_key = if s3_mode {
        let cfg = s3_test_config(base_url, false);
        engine_a.save_sync_config(cfg.clone()).await?;
        engine_b.save_sync_config(cfg).await?;
        "/bistre-bucket/vault/manifest.json"
    } else {
        setup_webdav_device(&engine_a, &base_url).await?;
        setup_webdav_device(&engine_b, &base_url).await?;
        "/bistre-sync/manifest.json"
    };
    let pass = || Some("race-pass".to_owned());
    assert_eq!(
        engine_a.push_sync_snapshot(pass(), false).await?.status,
        "pushed"
    );
    assert_eq!(
        engine_b.pull_sync_snapshot(pass()).await?.manifest.revision,
        1
    );
    engine_a
        .storage
        .create_thread(None, "Edit A", ThreadMode::Act, None, None)?;
    engine_b
        .storage
        .create_thread(None, "Edit B", ThreadMode::Act, None, None)?;

    store.arm_manifest_barrier(2);
    let (res_a, res_b) = tokio::join!(
        engine_a.push_sync_snapshot(pass(), false),
        engine_b.push_sync_snapshot(pass(), false)
    );
    let (res_a, res_b) = (res_a?, res_b?);
    let (winner, loser) = match (res_a.status.as_str(), res_b.status.as_str()) {
        ("pushed", "conflict") => (res_a, res_b),
        ("conflict", "pushed") => (res_b, res_a),
        other => return Err(format!("expected pushed/conflict, got {other:?}").into()),
    };
    let winning = winner.manifest.ok_or("winner missing manifest")?;
    assert_eq!(winning.revision, 2);
    assert!(loser.manifest.is_none());
    assert_eq!(loser.remote_manifest.as_ref(), Some(&winning));
    let raw = lock_or_recover(&store.objects, "mock_obj")
        .get(manifest_key)
        .ok_or("manifest")?
        .0
        .clone();
    assert_eq!(
        serde_json::from_slice::<bistre_protocol::RemoteSyncManifest>(&raw)?,
        winning
    );
    server_handle.abort();
    Ok(())
}

#[tokio::test]
async fn webdav_concurrent_push_detects_conflict() -> TestResult {
    run_concurrent_push_race(false).await
}

#[tokio::test]
async fn s3_concurrent_push_detects_conflict() -> TestResult {
    run_concurrent_push_race(true).await
}

#[tokio::test]
async fn push_requires_remote_etag_unless_forced() -> TestResult {
    let store = Arc::new(MockRemoteStore::default());
    let (base_url, server_handle) = start_mock_http_storage(Arc::clone(&store)).await?;
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    setup_webdav_device(&engine, &base_url).await?;
    let pass = || Some("etag-pass".to_owned());
    assert_eq!(
        engine.push_sync_snapshot(pass(), false).await?.status,
        "pushed"
    );

    store.omit_etag.store(true, Ordering::SeqCst);
    let err = engine
        .push_sync_snapshot(pass(), false)
        .await
        .err()
        .ok_or("expected missing ETag")?;
    assert_eq!(err.key, DiagnosticKey::SyncFailed);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("sync_manifest_etag_missing")
    );
    let forced = engine.push_sync_snapshot(pass(), true).await?;
    assert_eq!(forced.status, "pushed");
    assert_eq!(forced.manifest.as_ref().map(|m| m.revision), Some(2));
    server_handle.abort();
    Ok(())
}

#[test]
fn sync_config_unknown_backend_disables() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = bistre_storage::StorageHandle::open(dir.path().join("sync_unknown.sqlite"))?;
    storage.set_kv_meta(
        "sync.snapshot_config_v1".to_owned(),
        r#"{"backend":"future_cloud_v9","device_id":"dev-1"}"#.to_owned(),
    )?;

    let cfg = crate::sync::service::load_stored_config(&storage)?;
    assert_eq!(cfg.backend, SyncBackendKind::Disabled);
    assert_eq!(cfg.device_id, "dev-1");
    Ok(())
}
