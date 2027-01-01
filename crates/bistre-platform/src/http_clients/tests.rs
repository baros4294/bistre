use std::fs;
use std::path::Path;

use bistre_protocol::{BistreError, DiagnosticKey, lock_or_recover};

use bistre_protocol::url_parse::Url;
use bistre_runtime::errors::err_provider;

use super::ota::{MAX_OTA_REDIRECTS, validate_ota_redirect};
use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct Scripted {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Scripted {
    fn status(status: u16) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    fn bytes(body: &[u8]) -> Self {
        Self {
            status: 200,
            headers: Vec::new(),
            body: body.to_vec(),
        }
    }

    fn with_header(mut self, name: &str, value: &str) -> Self {
        self.headers.push((name.to_owned(), value.to_owned()));
        self
    }
}

struct MockServer {
    addr: SocketAddr,
    task: tokio::task::JoinHandle<()>,
}

impl MockServer {
    async fn start(responses: Vec<Scripted>) -> std::io::Result<Self> {
        use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let task = bistre_runtime::task_spawn::spawn_erased(async move {
            for resp in responses {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let mut buf = [0_u8; 4096];
                if stream.read(&mut buf).await.is_err() {
                    continue;
                }
                let mut head = format!(
                    "HTTP/1.1 {} OK\r\nContent-Length: {}\r\nConnection: close\r\n",
                    resp.status,
                    resp.body.len()
                );
                for (k, v) in &resp.headers {
                    head.push_str(k);
                    head.push_str(": ");
                    head.push_str(v);
                    head.push_str("\r\n");
                }
                head.push_str("\r\n");
                let _sent = stream.write_all(head.as_bytes()).await.is_ok()
                    && stream.write_all(&resp.body).await.is_ok()
                    && stream.shutdown().await.is_ok();
            }
        });
        Ok(Self { addr, task })
    }

    fn base(&self) -> String {
        format!("http://{}", self.addr)
    }

    async fn finish(self) {
        self.task.abort();
        if self.task.await.is_err() {
            tracing::trace!("mock server aborted");
        }
    }
}

#[tokio::test]
async fn ota_redirects_only_to_https_or_loopback() -> TestResult {
    let target = MockServer::start(vec![Scripted::status(200)]).await?;
    let origin = MockServer::start(vec![
        Scripted::status(302).with_header("Location", &format!("{}/asset", target.base())),
        Scripted::status(302).with_header("Location", "http://example.com/asset"),
        Scripted::status(302).with_header("Location", "https://10.0.0.1/asset"),
        Scripted::status(302).with_header("Location", "https://192.168.1.5/asset"),
    ])
    .await?;
    let client = ota_client()?;
    let followed = client.get(format!("{}/feed", origin.base())).send().await?;
    assert_eq!(followed.status(), 200, "loopback redirect is followed");
    assert!(
        client
            .get(format!("{}/feed", origin.base()))
            .send()
            .await
            .is_err(),
        "plain http on a public host is refused"
    );
    assert!(
        client
            .get(format!("{}/feed", origin.base()))
            .send()
            .await
            .is_err(),
        "RFC1918 10/8 redirect is refused"
    );
    assert!(
        client
            .get(format!("{}/feed", origin.base()))
            .send()
            .await
            .is_err(),
        "RFC1918 192.168/16 redirect is refused"
    );
    origin.finish().await;
    target.finish().await;
    Ok(())
}

#[test]
fn ota_redirect_policy_blocks_downgrade_loopback_rfc1918() -> TestResult {
    let origin = Url::parse("https://github.com/baros4294/bistre/releases/latest")?;
    let public_ok = Url::parse("https://objects.githubusercontent.com/pkg.AppImage")?;
    assert!(validate_ota_redirect(&origin, &public_ok, 1).is_ok());
    assert!(validate_ota_redirect(&origin, &public_ok, MAX_OTA_REDIRECTS).is_err());
    for blocked in [
        "http://objects.githubusercontent.com/pkg.AppImage",
        "http://127.0.0.1:8080/pkg",
        "https://127.0.0.1/pkg",
        "https://[::1]/pkg",
        "https://localhost/pkg",
        "https://sub.localhost/pkg",
        "https://10.0.0.1/pkg",
        "https://172.16.4.2/pkg",
        "https://192.168.1.1/pkg",
        "https://169.254.169.254/latest/meta-data",
        "https://[::ffff:127.0.0.1]/pkg",
        "https://user:pass@example.com/pkg",
    ] {
        let url = Url::parse(blocked)?;
        assert!(
            validate_ota_redirect(&origin, &url, 1).is_err(),
            "{blocked} must be refused"
        );
    }
    let http_public_origin = Url::parse("http://example.com/releases/latest")?;
    assert!(
        validate_ota_redirect(&http_public_origin, &public_ok, 1).is_err(),
        "non-loopback http origin must be refused"
    );
    let http_loopback_origin = Url::parse("http://127.0.0.1:8080/feed")?;
    assert!(validate_ota_redirect(&http_loopback_origin, &public_ok, 1).is_ok());
    let https_loopback = Url::parse("https://127.0.0.1/pkg")?;
    assert!(validate_ota_redirect(&http_loopback_origin, &https_loopback, 1).is_err());
    Ok(())
}

#[tokio::test]
async fn read_body_capped_enforces_post_decompression_ceiling() -> TestResult {
    // 40-byte valid RFC 1952 gzip payload that expands to 4096 bytes of 'a'.
    const GZIP_4096_A: [u8; 40] = [
        31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 237, 193, 1, 13, 0, 0, 0, 194, 160, 172, 239, 95, 194,
        30, 14, 40, 0, 0, 0, 224, 221, 0, 115, 220, 153, 156, 0, 16, 0, 0,
    ];
    let server = MockServer::start(vec![
        Scripted::bytes(&GZIP_4096_A).with_header("Content-Encoding", "gzip"),
        Scripted::bytes(&GZIP_4096_A).with_header("Content-Encoding", "gzip"),
    ])
    .await?;
    let client = loopback_client(Duration::from_secs(5), Duration::from_secs(5))?;
    let broken = err_provider("broken");
    let too_large = err_provider("too_large");

    let resp1 = client.get(format!("{}/bomb", server.base())).send().await?;
    let err = read_body_capped(resp1, 512, broken.clone(), too_large.clone())
        .await
        .err()
        .ok_or("decompressed overflow must fail")?;
    assert_eq!(err.detail_code.as_deref(), Some("too_large"));

    let resp2 = client.get(format!("{}/ok", server.base())).send().await?;
    let body = read_body_capped(resp2, 4096, broken, too_large).await?;
    assert_eq!(body.len(), 4096);
    assert!(body.iter().all(|&b| b == b'a'));
    server.finish().await;
    Ok(())
}

#[test]
fn evict_idle_http_pools_rotates_swappable_pool_preserves_pinned() -> TestResult {
    let dynamic = SwappableHttpPool::with_optional_client(None, provider_client);
    let pinned_client = provider_client()?;
    let pinned = SwappableHttpPool::with_optional_client(Some(pinned_client), provider_client);

    let before_gen = http_pool_generation();
    let _c1 = dynamic.get()?;
    let _p1 = pinned.get()?;

    let after_gen = evict_idle_http_pools();
    assert!(after_gen > before_gen);
    assert!(http_pool_generation() >= after_gen);

    let _c2 = dynamic.get()?;
    let cached_gen = lock_or_recover(&dynamic.slot, "http_pool")
        .as_ref()
        .map(|(g, _)| *g);
    assert!(cached_gen.is_some_and(|g| g >= after_gen));

    pinned.evict();
    assert!(lock_or_recover(&pinned.slot, "http_pool").is_some());
    Ok(())
}

#[test]
fn validate_public_url_host_rejects_empty_missing_hosts() -> TestResult {
    for raw in [
        "custom:///path",
        "file:///etc/passwd",
        "mailto:user@example.com",
    ] {
        let parsed = Url::parse(raw)?;
        let err = crate::ssrf::validate_public_url_host(&parsed)
            .err()
            .ok_or("empty or missing host must be rejected")?;
        assert_eq!(err.key, DiagnosticKey::NetworkDestinationBlocked);
        assert_eq!(err.detail_code.as_deref(), Some("missing_host"));
    }
    Ok(())
}

#[tokio::test]
async fn dns_resolver_emits_generic_ota_diagnostic_details() -> TestResult {
    let cases = [
        (
            crate::ssrf::PublicOnlyDnsResolver::generic(),
            "localhost",
            "localhost",
        ),
        (
            crate::ssrf::PublicOnlyDnsResolver::generic(),
            "127.0.0.1",
            "no_public_address",
        ),
        (
            crate::ssrf::PublicOnlyDnsResolver::ota(),
            "sub.localhost",
            "ota_localhost",
        ),
        (
            crate::ssrf::PublicOnlyDnsResolver::ota(),
            "127.0.0.1",
            "ota_no_public_address",
        ),
    ];
    for (resolver, host, expected_detail) in cases {
        let err = resolver
            .resolve(host)
            .await
            .err()
            .ok_or("non-public lookup must fail")?;
        let bistre_err = err
            .downcast_ref::<BistreError>()
            .ok_or("error must be BistreError")?;
        assert_eq!(bistre_err.key, DiagnosticKey::NetworkDestinationBlocked);
        assert_eq!(bistre_err.detail_code.as_deref(), Some(expected_detail));
    }
    Ok(())
}

fn prod_section(source: &str) -> &str {
    let mut offset = 0usize;
    for line in source.split_inclusive('\n') {
        if line.trim() == "#[cfg(test)]" {
            let rest = source.get(offset + line.len()..).unwrap_or("");
            if rest.trim_start().starts_with("mod tests {") {
                return source.get(..offset).unwrap_or(source);
            }
        }
        offset += line.len();
    }
    source
}

fn count_prod_sloc(source: &str) -> usize {
    let mut sloc = 0usize;
    let mut in_block_comment = false;
    for raw_line in prod_section(source).lines() {
        let mut line = raw_line.trim();
        let mut has_code = false;
        while !line.is_empty() {
            if in_block_comment {
                if let Some((_, rest)) = line.split_once("*/") {
                    in_block_comment = false;
                    line = rest.trim();
                } else {
                    line = "";
                }
                continue;
            }
            if line.starts_with("//") {
                break;
            }
            if let Some((before, after)) = line.split_once("/*") {
                if !before.trim().is_empty() {
                    has_code = true;
                }
                in_block_comment = true;
                line = after.trim();
            } else {
                has_code = true;
                break;
            }
        }
        if has_code {
            sloc += 1;
        }
    }
    sloc
}

fn brace_delta(line: &str) -> (usize, usize) {
    let code = line.split_once("//").map_or(line, |(before, _)| before);
    let mut opens = 0usize;
    let mut closes = 0usize;
    let mut in_str = false;
    let mut escaped = false;
    for ch in code.chars() {
        if in_str {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_str = false;
            }
            continue;
        }
        match ch {
            '"' => in_str = true,
            '{' => opens += 1,
            '}' => closes += 1,
            _ => {}
        }
    }
    (opens, closes)
}

fn find_oversized_prod_fns(source: &str, max_lines: usize) -> Vec<(String, usize)> {
    let mut violations = Vec::new();
    let mut active_fn: Option<(String, usize, usize, bool)> = None;
    for (idx, raw_line) in prod_section(source).lines().enumerate() {
        let trimmed = raw_line.trim();
        if active_fn.is_none()
            && !trimmed.starts_with("//")
            && let Some((_, rest)) = trimmed.split_once("fn ")
            && let Some(name) = rest.split(['(', '<', ' ']).next()
            && !name.is_empty()
            && !trimmed.ends_with(';')
        {
            let (opens, closes) = brace_delta(trimmed);
            if opens > 0 && opens == closes {
                continue;
            }
            let depth = opens.saturating_sub(closes);
            active_fn = Some((name.to_owned(), idx, depth, opens > 0));
            continue;
        }
        if let Some((name, start_idx, mut depth, mut entered)) = active_fn.take() {
            let (opens, closes) = brace_delta(trimmed);
            if opens > 0 {
                entered = true;
            }
            depth = depth.saturating_add(opens).saturating_sub(closes);
            if entered && depth == 0 {
                let len = idx - start_idx + 1;
                if len > max_lines {
                    violations.push((name, len));
                }
            } else {
                active_fn = Some((name, start_idx, depth, entered));
            }
        }
    }
    violations
}

#[test]
fn http_clients_gzip_stay_within_prod_sloc_fn_budgets() -> TestResult {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;
    const MAX_PROD_FN_LINES: usize = 80;

    let platform_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let clients_dir = platform_dir.join("http_clients");
    let mut files = vec![("http_gzip.rs".to_owned(), platform_dir.join("http_gzip.rs"))];
    for entry in fs::read_dir(&clients_dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let is_rs = Path::new(name_str)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"));
        if is_rs && name_str != "tests.rs" {
            files.push((format!("http_clients/{name_str}"), entry.path()));
        }
    }

    let mut violations = Vec::new();
    for (label, path) in &files {
        let source = bistre_protocol::read_bounded_to_string(path, 16 * 1024 * 1024)?;
        let sloc = count_prod_sloc(&source);
        if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
            violations.push(format!(
                "{label}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
            ));
        }
        for (fn_name, fn_lines) in find_oversized_prod_fns(&source, MAX_PROD_FN_LINES) {
            violations.push(format!(
                "{label}::{fn_name}: {fn_lines} lines (budget <= {MAX_PROD_FN_LINES})"
            ));
        }
        if label.starts_with("http_clients/") && source.contains("pub async fn bytes(") {
            violations.push(format!(
                "{label}: unbounded HttpResponse::bytes() must remain deleted"
            ));
        }
    }

    assert!(
        files.len() >= 6,
        "expected http_gzip.rs plus modular http_clients/ prod files, found {}",
        files.len()
    );
    assert!(
        violations.is_empty(),
        "HTTP transport budget violations: {}",
        violations.join("; ")
    );
    Ok(())
}

#[test]
fn winhttp_async_wait_event_gates_grace_wait_on_test_support() -> TestResult {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src")
        .join("http_clients")
        .join("winhttp_async.rs");
    let source = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)?;
    assert!(
        source.contains("#[cfg(not(any(test, feature = \"test-support\")))]"),
        "winhttp_async.rs must gate production wait_event on not(any(test, feature = \"test-support\"))"
    );
    assert!(
        source.contains("#[cfg(any(test, feature = \"test-support\"))]"),
        "winhttp_async.rs must gate start_paused grace wait_event on any(test, feature = \"test-support\")"
    );
    assert!(
        !source.contains("#[cfg(not(test))]"),
        "winhttp_async.rs must not use bare cfg(not(test)), which breaks downstream crate tests"
    );
    Ok(())
}

#[cfg(target_os = "linux")]
async fn read_http_request_head(stream: &mut tokio::net::TcpStream) -> std::io::Result<()> {
    use tokio::io::AsyncReadExt;

    let mut buf = Vec::with_capacity(512);
    let mut chunk = [0_u8; 256];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 8192 {
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(chunk.get(..n).unwrap_or(&[]));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
async fn wait_socket_closed(stream: &mut tokio::net::TcpStream) -> bool {
    use tokio::io::AsyncReadExt;

    let mut drain = [0_u8; 64];
    loop {
        match stream.read(&mut drain).await {
            Ok(0) | Err(_) => return true,
            Ok(_) => {}
        }
    }
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_cancels_transfer_on_send_future_drop() -> TestResult {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (req_seen_tx, req_seen_rx) = tokio::sync::oneshot::channel::<()>();
    let (eof_tx, eof_rx) = tokio::sync::oneshot::channel::<bool>();

    bistre_runtime::task_spawn::spawn_erased(async move {
        if let Ok((mut stream, _)) = listener.accept().await
            && read_http_request_head(&mut stream).await.is_ok()
        {
            if req_seen_tx.send(()).is_err() {
                tracing::trace!("test req_seen receiver dropped");
            }
            let closed = wait_socket_closed(&mut stream).await;
            if eof_tx.send(closed).is_err() {
                tracing::trace!("test eof receiver dropped");
            }
        }
    });

    let client = loopback_client(Duration::from_secs(5), Duration::from_secs(30))?;
    let mut send_fut = Box::pin(client.get(format!("http://{addr}/stall-headers")).send());
    tokio::select! {
        res = &mut send_fut => {
            return Err(format!("stalled request finished unexpectedly: {res:?}").into());
        }
        seen = tokio::time::timeout(Duration::from_secs(5), req_seen_rx) => {
            seen??;
        }
    }
    drop(send_fut);

    let closed = tokio::time::timeout(Duration::from_millis(500), eof_rx).await??;
    assert!(
        closed,
        "server must observe immediate socket EOF after send() future drop"
    );
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_cancels_transfer_on_response_drop_mid_stream() -> TestResult {
    use tokio::io::AsyncWriteExt;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (eof_tx, eof_rx) = tokio::sync::oneshot::channel::<bool>();

    bistre_runtime::task_spawn::spawn_erased(async move {
        if let Ok((mut stream, _)) = listener.accept().await
            && read_http_request_head(&mut stream).await.is_ok()
        {
            let sse_chunk = "data: ping-one\n\n";
            let payload = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{sse_chunk}\r\n",
                sse_chunk.len()
            );
            if stream.write_all(payload.as_bytes()).await.is_ok() && stream.flush().await.is_ok() {
                let closed = wait_socket_closed(&mut stream).await;
                if eof_tx.send(closed).is_err() {
                    tracing::trace!("test eof receiver dropped");
                }
            }
        }
    });

    let client = loopback_client(Duration::from_secs(5), Duration::from_secs(30))?;
    let mut resp = client.get(format!("http://{addr}/sse")).send().await?;
    assert_eq!(resp.status(), 200);
    let first = resp.chunk().await?.ok_or("expected first SSE chunk")?;
    assert_eq!(first.as_ref(), b"data: ping-one\n\n");
    drop(resp);

    let closed = tokio::time::timeout(Duration::from_millis(500), eof_rx).await??;
    assert!(
        closed,
        "server must observe immediate socket EOF after HttpResponse drop"
    );
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_suppresses_proxy_connect_headers_returns_upstream() -> TestResult {
    use std::ffi::c_int;
    use tokio::io::AsyncWriteExt;

    const CURLOPT_HTTPPROXYTUNNEL: c_int = 61;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let proxy_addr = listener.local_addr()?;

    bistre_runtime::task_spawn::spawn_erased(async move {
        if let Ok((mut stream, _)) = listener.accept().await
            && read_http_request_head(&mut stream).await.is_ok()
        {
            let connect_ok =
                b"HTTP/1.1 200 Connection established\r\nProxy-Agent: test-proxy\r\n\r\n";
            if stream.write_all(connect_ok).await.is_ok()
                && stream.flush().await.is_ok()
                && read_http_request_head(&mut stream).await.is_ok()
            {
                let upstream = b"HTTP/1.1 201 Created\r\nX-Upstream: real-origin\r\nContent-Length: 2\r\n\r\nok";
                if stream.write_all(upstream).await.is_err() || stream.flush().await.is_err() {
                    tracing::trace!("test proxy failed writing upstream response");
                }
            }
        }
    });

    let lib = curl_ffi::curl_lib().map_err(HttpError::msg)?;
    let cfg = client::TransportConfig {
        connect_timeout: Duration::from_secs(5),
        tcp_keepalive: None,
        pool_idle_timeout: None,
    };
    let proxy = crate::http_proxy::parse_proxy_url(&format!("http://{proxy_addr}"))
        .ok_or("valid loopback proxy url")?;
    let req = client::TransportRequest {
        method: crate::http_types::Method::GET,
        url: Url::parse("http://127.0.0.1:80/proxied")?,
        headers: crate::http_types::HeaderMap::new(),
        body: bytes::Bytes::new(),
        proxy: Some(proxy),
        resolved_addrs: None,
    };
    let (resp_tx, resp_rx) = tokio::sync::oneshot::channel();
    let (cmd_tx, _cmd_rx) = tokio::sync::mpsc::channel(4);
    let unpause_notify = Arc::new(tokio::sync::Notify::new());
    let mut active =
        curl_easy::build_easy_handle(lib, &cfg, 1, req, cmd_tx.downgrade(), unpause_notify)?;
    active.ctx.resp_tx = Some(resp_tx);
    assert!(active.easy.setopt_long(CURLOPT_HTTPPROXYTUNNEL, 1).is_ok());

    let driver = bistre_runtime::task_spawn::spawn_blocking_erased(move || {
        let rc = active.easy.perform();
        drop(active);
        rc
    });

    let mut resp = tokio::time::timeout(Duration::from_secs(5), resp_rx).await???;
    assert_eq!(resp.status, crate::http_types::StatusCode::CREATED);
    assert_eq!(
        resp.headers.get("x-upstream"),
        Some(&crate::http_types::HeaderValue::from_static("real-origin"))
    );
    assert!(resp.headers.get("proxy-agent").is_none());
    let mut body = Vec::new();
    while let Some(chunk) = resp.body.recv().await {
        body.extend_from_slice(&chunk?);
    }
    assert_eq!(body, b"ok");
    let rc = driver.await?;
    assert_eq!(rc, curl_consts::CURLE_OK);
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_preserves_mid_stream_error_when_body_channel_is_full() -> TestResult {
    use tokio::io::AsyncWriteExt;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (step_tx, mut step_rx) = tokio::sync::mpsc::channel::<bool>(64);

    bistre_runtime::task_spawn::spawn_erased(async move {
        if let Ok((mut stream, _)) = listener.accept().await
            && read_http_request_head(&mut stream).await.is_ok()
        {
            let head = b"HTTP/1.1 200 OK\r\nContent-Length: 1048576\r\n\r\n";
            if stream.write_all(head).await.is_ok() && stream.flush().await.is_ok() {
                let payload = [b'x'; 1024];
                while let Some(send_more) = step_rx.recv().await {
                    if !send_more {
                        break;
                    }
                    if stream.write_all(&payload).await.is_err() || stream.flush().await.is_err() {
                        break;
                    }
                }
            }
            drop(stream);
        }
    });

    let transport = transport_linux::PlatformTransport::new(client::TransportConfig {
        connect_timeout: Duration::from_secs(5),
        tcp_keepalive: None,
        pool_idle_timeout: None,
    })?;
    let req = client::TransportRequest {
        method: crate::http_types::Method::GET,
        url: Url::parse(&format!("http://{addr}/truncated"))?,
        headers: crate::http_types::HeaderMap::new(),
        body: bytes::Bytes::new(),
        proxy: None,
        resolved_addrs: None,
    };
    let raw_resp = transport.send(req).await?;
    assert_eq!(raw_resp.status, crate::http_types::StatusCode::OK);

    // Fill all 32 body channel slots without triggering pause on a 33rd chunk.
    let fill_deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while raw_resp.body.len() < 32 {
        let prev = raw_resp.body.len();
        step_tx.send(true).await?;
        while raw_resp.body.len() == prev {
            assert!(
                tokio::time::Instant::now() < fill_deadline,
                "timed out filling body channel at {prev}/32"
            );
            tokio::task::yield_now().await;
        }
    }
    step_tx.send(false).await?;
    while !raw_resp.body.is_closed() {
        assert!(
            tokio::time::Instant::now() < fill_deadline,
            "timed out waiting for curl transfer completion"
        );
        tokio::task::yield_now().await;
    }
    assert_eq!(raw_resp.body.len(), 32);

    let mut resp = HttpResponse::new(
        raw_resp.status,
        raw_resp.headers,
        raw_resp.body,
        raw_resp.unpause,
        None,
        false,
    )
    .with_terminal_err(raw_resp.terminal_err)
    .with_cancel(raw_resp.cancel);

    for _ in 0..32 {
        let chunk = resp.chunk().await?.ok_or("expected buffered chunk")?;
        assert!(!chunk.is_empty());
    }
    let next = resp.chunk().await;
    assert!(
        next.is_err(),
        "mid-stream curl error must not be dropped as clean EOF under 32-chunk backpressure: {next:?}"
    );
    Ok(())
}

#[cfg(target_os = "linux")]
async fn spawn_backpressure_test_server(
    total_conns: usize,
    chunks_per_stream: usize,
    chunk_len: usize,
) -> std::io::Result<SocketAddr> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let expected_bytes = chunks_per_stream * chunk_len;
    bistre_runtime::task_spawn::spawn_erased(async move {
        let payload = vec![b'a'; chunk_len];
        for _ in 0..total_conns {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let chunk = payload.clone();
            bistre_runtime::task_spawn::spawn_erased(async move {
                let mut head = [0_u8; 256];
                let Ok(n) = stream.read(&mut head).await else {
                    return;
                };
                if head.get(..n).is_some_and(|b| b.starts_with(b"GET /stream")) {
                    let resp_head =
                        format!("HTTP/1.1 200 OK\r\nContent-Length: {expected_bytes}\r\n\r\n");
                    if stream.write_all(resp_head.as_bytes()).await.is_err() {
                        return;
                    }
                    for _ in 0..chunks_per_stream {
                        if stream.write_all(&chunk).await.is_err() {
                            return;
                        }
                    }
                } else if stream
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    .await
                    .is_err()
                {
                    tracing::trace!("test ping response write failed");
                }
            });
        }
    });
    Ok(addr)
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_unpauses_concurrent_streams_under_saturated_cmd() -> TestResult {
    const STREAMS: usize = 8;
    const CHUNKS_PER_STREAM: usize = 48;
    const CHUNK_LEN: usize = 16 * 1024;
    const EXPECTED_BYTES: usize = CHUNKS_PER_STREAM * CHUNK_LEN;
    const FLOOD_REQS: usize = 96;

    let addr =
        spawn_backpressure_test_server(STREAMS + FLOOD_REQS, CHUNKS_PER_STREAM, CHUNK_LEN).await?;
    let transport = transport_linux::PlatformTransport::new(client::TransportConfig {
        connect_timeout: Duration::from_secs(5),
        tcp_keepalive: None,
        pool_idle_timeout: None,
    })?;
    let stream_url = Url::parse(&format!("http://{addr}/stream"))?;
    let mut raw_resps = Vec::with_capacity(STREAMS);
    for _ in 0..STREAMS {
        raw_resps.push(
            transport
                .send(client::TransportRequest {
                    method: crate::http_types::Method::GET,
                    url: stream_url.clone(),
                    headers: crate::http_types::HeaderMap::new(),
                    body: bytes::Bytes::new(),
                    proxy: None,
                    resolved_addrs: None,
                })
                .await?,
        );
    }

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while raw_resps.iter().any(|r| r.body.len() < 32) {
        assert!(
            tokio::time::Instant::now() < deadline,
            "timed out waiting for concurrent streams to hit 32-chunk pause ceiling"
        );
        tokio::task::yield_now().await;
    }

    let ping_url = Url::parse(&format!("http://{addr}/ping"))?;
    let mut flood_rxs = Vec::with_capacity(FLOOD_REQS);
    for _ in 0..FLOOD_REQS {
        let (tx, rx) = tokio::sync::oneshot::channel::<Result<(), HttpError>>();
        let t = transport.clone();
        let u = ping_url.clone();
        bistre_runtime::task_spawn::spawn_erased(async move {
            let res = async {
                let mut raw = t
                    .send(client::TransportRequest {
                        method: crate::http_types::Method::GET,
                        url: u,
                        headers: crate::http_types::HeaderMap::new(),
                        body: bytes::Bytes::new(),
                        proxy: None,
                        resolved_addrs: None,
                    })
                    .await?;
                while let Some(chunk) = raw.body.recv().await {
                    let _bytes = chunk?;
                }
                Ok(())
            }
            .await;
            if tx.send(res).is_err() {
                tracing::trace!("test flood result receiver dropped");
            }
        });
        flood_rxs.push(rx);
    }

    let mut drain_rxs = Vec::with_capacity(STREAMS);
    for raw in raw_resps {
        let (tx, rx) = tokio::sync::oneshot::channel::<Result<usize, HttpError>>();
        let mut resp =
            HttpResponse::new(raw.status, raw.headers, raw.body, raw.unpause, None, false)
                .with_terminal_err(raw.terminal_err)
                .with_cancel(raw.cancel);
        bistre_runtime::task_spawn::spawn_erased(async move {
            let res = async {
                let mut total = 0usize;
                while let Some(chunk) = resp.chunk().await? {
                    total += chunk.len();
                }
                Ok(total)
            }
            .await;
            if tx.send(res).is_err() {
                tracing::trace!("test drain result receiver dropped");
            }
        });
        drain_rxs.push(rx);
    }

    for rx in drain_rxs {
        let total = tokio::time::timeout(Duration::from_secs(10), rx).await???;
        assert_eq!(total, EXPECTED_BYTES);
    }
    for rx in flood_rxs {
        tokio::time::timeout(Duration::from_secs(10), rx).await???;
    }
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_curl_returns_exact_setup_errors_instead_of_dropped() -> TestResult {
    let transport = transport_linux::PlatformTransport::new(client::TransportConfig {
        connect_timeout: Duration::from_secs(5),
        tcp_keepalive: None,
        pool_idle_timeout: None,
    })?;
    let base_url = Url::parse("http://127.0.0.1:1/setup-error")?;

    let mut bad_headers = crate::http_types::HeaderMap::new();
    bad_headers.insert(
        crate::http_types::HeaderName::from_static("x-bad"),
        crate::http_types::HeaderValue::from_bytes(&[0xFF])?,
    );
    let hdr_err = transport
        .send(client::TransportRequest {
            method: crate::http_types::Method::GET,
            url: base_url.clone(),
            headers: bad_headers,
            body: bytes::Bytes::new(),
            proxy: None,
            resolved_addrs: None,
        })
        .await
        .err()
        .ok_or("non-ASCII header value must fail configure_easy")?;
    assert_eq!(hdr_err.to_string(), "invalid_header_val");

    let proxy_nul_err = transport
        .send(client::TransportRequest {
            method: crate::http_types::Method::GET,
            url: base_url.clone(),
            headers: crate::http_types::HeaderMap::new(),
            body: bytes::Bytes::new(),
            proxy: Some(crate::http_proxy::ProxyTarget {
                scheme: "http".to_owned(),
                host: "bad\0proxy".to_owned(),
                port: 8080,
                basic_auth: None,
                userpwd: None,
            }),
            resolved_addrs: None,
        })
        .await
        .err()
        .ok_or("NUL byte in proxy host must fail configure_easy")?;
    assert_eq!(proxy_nul_err.to_string(), "invalid_proxy_nul");

    let proxy_auth_nul_err = transport
        .send(client::TransportRequest {
            method: crate::http_types::Method::GET,
            url: base_url,
            headers: crate::http_types::HeaderMap::new(),
            body: bytes::Bytes::new(),
            proxy: Some(crate::http_proxy::ProxyTarget {
                scheme: "http".to_owned(),
                host: "127.0.0.1".to_owned(),
                port: 8080,
                basic_auth: None,
                userpwd: Some("user:pa\0ss".to_owned()),
            }),
            resolved_addrs: None,
        })
        .await
        .err()
        .ok_or("NUL byte in proxy auth must fail configure_easy")?;
    assert_eq!(proxy_auth_nul_err.to_string(), "invalid_proxy_auth_nul");
    Ok(())
}

#[tokio::test]
async fn http_response_decodes_multi_member_gzip_drops_without_cancel() -> TestResult {
    use std::io::Write;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use flate2::Compression;
    use flate2::write::GzEncoder;

    let mut enc1 = GzEncoder::new(Vec::new(), Compression::default());
    enc1.write_all(b"alpha-")?;
    let member1 = enc1.finish()?;
    let mut enc2 = GzEncoder::new(Vec::new(), Compression::default());
    enc2.write_all(b"beta")?;
    let member2 = enc2.finish()?;
    let mut combined = Vec::with_capacity(member1.len() + member2.len());
    combined.extend_from_slice(&member1);
    combined.extend_from_slice(&member2);

    let server = MockServer::start(vec![
        Scripted::bytes(&combined).with_header("Content-Encoding", "gzip"),
    ])
    .await?;
    let client = loopback_client(Duration::from_secs(5), Duration::from_secs(5))?;
    let resp = client
        .get(format!("{}/multi-gz", server.base()))
        .send()
        .await?;
    let body = read_body_capped(
        resp,
        1024,
        err_provider("broken"),
        err_provider("too_large"),
    )
    .await?;
    assert_eq!(body, b"alpha-beta");
    server.finish().await;

    let cancel_calls = Arc::new(AtomicUsize::new(0));
    let counter = Arc::clone(&cancel_calls);
    let (body_tx, body_rx) = tokio::sync::mpsc::channel(4);
    body_tx.send(Ok(bytes::Bytes::from(combined))).await?;
    drop(body_tx);

    let mut direct_resp = HttpResponse::new(
        crate::http_types::StatusCode::OK,
        crate::http_types::HeaderMap::new(),
        body_rx,
        None,
        None,
        true,
    )
    .with_cancel(Some(Box::new(move || {
        counter.fetch_add(1, Ordering::SeqCst);
    })));
    let mut out = Vec::new();
    while let Some(chunk) = direct_resp.chunk().await? {
        out.extend_from_slice(&chunk);
    }
    drop(direct_resp);
    assert_eq!(out, b"alpha-beta");
    assert_eq!(
        cancel_calls.load(Ordering::SeqCst),
        0,
        "dropping a completed gzip HttpResponse must invoke zero CancelHook calls"
    );
    Ok(())
}
