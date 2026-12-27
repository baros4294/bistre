use std::fs;
use std::path::Path;

use bistre_protocol::{BistreError, DiagnosticKey, lock_or_recover};
use hyper_util::client::legacy::connect::dns::Name as DnsName;

use crate::test_support::{MockServer, Scripted};
use crate::tool_spill::err_provider;
use crate::url_parse::Url;

use super::ota::{MAX_OTA_REDIRECTS, validate_ota_redirect};
use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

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
    drop((origin.finish().await, target.finish().await));
    Ok(())
}

#[test]
fn ota_redirect_policy_blocks_downgrade_loopback_and_rfc1918() -> TestResult {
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
    drop(server.finish().await);
    Ok(())
}

#[test]
fn evict_idle_http_pools_rotates_swappable_pool_and_preserves_pinned() -> TestResult {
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
fn validate_public_url_host_rejects_empty_and_missing_hosts() -> TestResult {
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
async fn dns_resolver_emits_generic_and_ota_diagnostic_details() -> TestResult {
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
        let name: DnsName = host.parse()?;
        let err = resolver
            .resolve(name)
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
fn http_clients_and_gzip_stay_within_prod_sloc_and_fn_budgets() -> TestResult {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;
    const MAX_PROD_FN_LINES: usize = 80;

    let platform_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src")
        .join("platform");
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
        let source = fs::read_to_string(path)?;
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
