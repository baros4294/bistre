//! Unit and integration tests for encrypted WebDAV/S3 snapshot sync, archive confinement,
//! vault-only credential storage, and conflict detection.

use std::collections::HashMap;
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

use crate::InProcessEngine;
use crate::http_clients::sync_client;
use crate::sync::backend::{
    append_path_segments, check_sync_put_response, map_sync_http_status, read_sync_get_response,
};
use crate::sync::s3_sigv4::{format_amz_timestamps, sign_s3_headers_at};
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[derive(Default)]
struct MockRemoteStore {
    objects: Mutex<HashMap<String, Vec<u8>>>,
    auth_headers: Mutex<Vec<String>>,
    methods: Mutex<Vec<String>>,
}

async fn start_mock_http_storage(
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
    for line in lines {
        if let Some((k, v)) = line.split_once(':')
            && k.eq_ignore_ascii_case("authorization")
        {
            lock_or_recover(&store.auth_headers, "mock_auth").push(v.trim().to_owned());
        }
    }
    lock_or_recover(&store.methods, "mock_methods").push(method.clone());
    let body = raw
        .get(end..end.saturating_add(content_len))
        .unwrap_or(&[])
        .to_vec();

    let (status, resp_body) = match method.as_str() {
        "PROPFIND" | "OPTIONS" | "HEAD" => ("200 OK", Vec::new()),
        "MKCOL" => ("201 Created", Vec::new()),
        "PUT" => {
            lock_or_recover(&store.objects, "mock_obj").insert(path, body);
            ("201 Created", Vec::new())
        }
        "GET" => match lock_or_recover(&store.objects, "mock_obj")
            .get(&path)
            .cloned()
        {
            Some(data) => ("200 OK", data),
            None => ("404 Not Found", Vec::new()),
        },
        _ => ("405 Method Not Allowed", Vec::new()),
    };
    let resp_head = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        resp_body.len()
    );
    let Ok(()) = stream.write_all(resp_head.as_bytes()).await else {
        return;
    };
    let Ok(()) = stream.write_all(&resp_body).await else {
        return;
    };
}

async fn setup_webdav_device(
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

fn seed_device_with_attachment_and_provider(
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
        let snap_bytes = objects.get(&snap_key).ok_or("snapshot object missing")?;
        assert!(snap_bytes.starts_with(b"BISTRE-SYNC\0"));
        assert!(!snap_bytes.windows(12).any(|w| w == b"Super secret"));
        assert!(!snap_bytes.windows(12).any(|w| w == b"sk-top-secre"));
    }

    setup_webdav_device(&engine_b, &base_url).await?;
    let pull_b = engine_b
        .pull_sync_snapshot(Some("my-sync-passphrase".to_owned()))
        .await?;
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

    let cfg = SyncConfigInput {
        backend: SyncBackendKind::S3,
        endpoint: base_url,
        bucket: "bistre-bucket".to_owned(),
        region: "us-east-1".to_owned(),
        remote_prefix: "vault".to_owned(),
        username: "AKIAEXAMPLEKEY".to_owned(),
        secret: Some("wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".to_owned()),
        include_providers: true,
        remember_passphrase: true,
        cached_passphrase: Some("cached-pass-42".to_owned()),
        ..Default::default()
    };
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
        Scripted::bytes(b"payload-ok"),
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
        Some(b"payload-ok".to_vec())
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
fn load_stored_config_falls_back_to_disabled_on_unknown_backend() -> TestResult {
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
