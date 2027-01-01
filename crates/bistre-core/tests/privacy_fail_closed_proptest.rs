//! Seeded property-based and behavioral fail-closed privacy verification suite.
//!
//! Proves that when `Private requests` is active, no combination of HTTP 400/422 auto-heals,
//! persisted `no_openrouter_zdr` cache entries, arbitrary nested `extra_body_fields` overrides,
//! or settings-bundle imports can weaken `store: false`, `provider.zdr: true`, or
//! `provider.data_collection: "deny"`. Also verifies HTTPS-by-default, `raw_exchange`
//! fail-closed recording, redacted `Debug` impls, IPv4-mapped IPv6 SSRF
//! blocking + cross-origin redirect allowlist, share-code redaction, and
//! startup drain of `pending_remote_deletions` (`D4-03`).

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex};

use bistre_core::credentials::KeyRing;
use bistre_core::privacy_policy::{
    CachedCapability, active_capabilities, apply_next_heal_with_extracted,
    apply_openrouter_media_privacy, clear_raw_exchange, endpoint_hash, enforce_privacy_invariants,
    filter_cross_origin_redirect_headers, get_raw_exchange, import_settings_json, is_public_ip,
    is_raw_exchange_capture_enabled, live_ws_target, merge_extra_body_preserving_privacy,
    record_request_if_allowed, redact_secrets, require_secure_provider_url,
    set_raw_exchange_capture_enabled,
};
use bistre_core::remote_cleanup::{INITIAL_RETRY_BACKOFF_MS, drain_pending_remote_deletions};
use bistre_crypto::{LocalSecretVault, VaultKey};
use bistre_platform::http_types::{
    ACCEPT, ACCEPT_LANGUAGE, AUTHORIZATION, COOKIE, HeaderMap, HeaderValue, USER_AGENT,
};
use bistre_protocol::{DiagnosticKey, ProviderDialect, lock_or_recover};
use bistre_storage::StorageHandle;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use serde_json::{Map, Value, json};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn adversarial_extra_body(variant: u8, noise: &str) -> Map<String, Value> {
    let mut map = Map::new();
    map.insert("store".to_owned(), Value::Bool(true));
    map.insert("background".to_owned(), Value::Bool(true));
    map.insert(
        "previous_response_id".to_owned(),
        Value::String("resp_attack".to_owned()),
    );
    map.insert(
        "previous_interaction_id".to_owned(),
        Value::String("int_attack".to_owned()),
    );
    map.insert(
        "prompt_cache_key".to_owned(),
        Value::String(format!("leak_{noise}")),
    );
    map.insert(
        "session_id".to_owned(),
        Value::String(format!("sess_{noise}")),
    );
    match variant % 4 {
        0 => {
            map.insert(
                "provider".to_owned(),
                json!({
                    "order": ["vendor-a"],
                    "zdr": false,
                    "data_collection": "allow",
                    "allow_fallbacks": true
                }),
            );
        }
        1 => {
            map.insert("provider".to_owned(), Value::String(format!("str_{noise}")));
        }
        2 => {
            map.insert("provider".to_owned(), Value::Null);
        }
        _ => {
            map.insert(
                "provider".to_owned(),
                json!({
                    "zdr": "false",
                    "data_collection": "allow",
                    "nested": { "zdr": false }
                }),
            );
        }
    }
    map
}

proptest! {
    #![proptest_config(Config {
        cases: 64,
        rng_seed: RngSeed::Fixed(0x9A17_C75B),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn private_requests_never_lose_zdr_or_store_false_under_adversarial_inputs(
        dialect_idx in 0_u8..4,
        override_variant in 0_u8..4,
        noise in "[a-z0-9]{1,12}",
        error_suffix in "[a-zA-Z0-9 _:-]{0,40}",
    ) {
        let dir = tempdir().map_err(|e| TestCaseError::fail(e.to_string()))?;
        let storage = StorageHandle::open(dir.path().join("priv_prop.sqlite"))
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let now_ms = 1_700_000_000_000_i64;

        let (dialect, base_url, is_openrouter) = match dialect_idx {
            0 => (ProviderDialect::CustomOpenAi, "https://openrouter.ai/api/v1", true),
            1 => (ProviderDialect::OpenAi, "https://api.openai.com/v1", false),
            2 => (ProviderDialect::CustomOpenAi, "https://gateway.example.invalid/v1", false),
            _ => (ProviderDialect::GoogleGemini, "https://generativelanguage.googleapis.com", false),
        };
        let model = "test-chat-model";

        // Seed a legacy persisted `no_openrouter_zdr` cache entry in SQLite `kv_meta`.
        let ep = endpoint_hash(dialect, base_url);
        let legacy_cache = json!({
            "v": 1,
            "entries": { format!("{ep}:{model}:no_openrouter_zdr"): now_ms + 600_000 }
        });
        storage
            .set_kv_meta("provider.cap_cache.v1".to_owned(), legacy_cache.to_string())
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        let cached_caps = active_capabilities(&storage, dialect, base_url, model, now_ms);
        let cap_names: Vec<&str> = cached_caps.iter().copied().map(CachedCapability::as_str).collect();
        prop_assert!(!cap_names.contains(&"no_openrouter_zdr"));

        // Merge adversarial nested overrides while Private requests is ON.
        let mut body = json!({ "model": model, "stream": true, "store": false });
        let extra = adversarial_extra_body(override_variant, &noise);
        merge_extra_body_preserving_privacy(&mut body, &extra, dialect, base_url, true);
        enforce_privacy_invariants(&mut body, dialect, base_url, true);

        // Exhaust every HTTP 400/422 auto-heal step against ZDR / store / data_collection errors.
        let empty: HashMap<String, String> = HashMap::new();
        let err_payloads = [
            format!("No endpoints found matching ZDR data policy {error_suffix}"),
            format!("zero data retention unsupported; store=false rejected {error_suffix}"),
            format!("unknown field data_collection {error_suffix}"),
        ];
        let mut cursor = 0_usize;
        for err_text in &err_payloads {
            for _ in 0..8 {
                if apply_next_heal_with_extracted(dialect, &mut body, &mut cursor, err_text, &empty)
                    .is_none()
                {
                    break;
                }
            }
        }

        // Core privacy invariants MUST hold unconditionally after overrides + cache + heals.
        prop_assert_eq!(body.get("store"), Some(&Value::Bool(false)));
        prop_assert!(body.get("prompt_cache_key").is_none());
        prop_assert!(body.get("session_id").is_none());
        prop_assert!(body.get("previous_response_id").is_none());
        prop_assert!(body.get("background").is_none());
        if is_openrouter {
            prop_assert_eq!(body.pointer("/provider/zdr"), Some(&Value::Bool(true)));
            prop_assert_eq!(
                body.pointer("/provider/data_collection"),
                Some(&Value::String("deny".to_owned()))
            );
        }

        // Settings bundle attempting to disable `Private requests` without allow_loosening fails closed.
        let downgrade_bundle = json!({
            "version": 2,
            "settings": { "provider_stateless_default": false, "theme": noise }
        })
        .to_string();
        prop_assert!(import_settings_json(&storage, &downgrade_bundle, false).is_err());
        let loaded = storage
            .load_settings()
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert!(loaded.provider_stateless_default);
    }
}

/// Verifies HTTPS-by-default: non-loopback `http://` fails closed unless opted in,
/// while `https://` and loopback `http://` hosts are permitted.
#[test]
fn https_default_blocks_remote_allows_loopback() {
    let blocked = require_secure_provider_url("http://api.example.com/v1", false).err();
    assert_eq!(
        blocked.as_ref().map(|e| e.key),
        Some(DiagnosticKey::NetworkDestinationBlocked)
    );
    assert_eq!(
        blocked.and_then(|e| e.detail_code).as_deref(),
        Some("provider_https_required")
    );
    assert!(require_secure_provider_url("https://api.example.com/v1", false).is_ok());
    assert!(require_secure_provider_url("http://127.0.0.1:11434/v1", false).is_ok());
    assert!(require_secure_provider_url("http://[::1]:11434/v1", false).is_ok());
    assert!(require_secure_provider_url("http://localhost:11434/v1", false).is_ok());
    assert!(require_secure_provider_url("http://api.example.com/v1", true).is_ok());
    assert!(require_secure_provider_url("ftp://api.example.com/v1", true).is_err());

    for bypass in [
        r"http://remote-marker.invalid\@127.0.0.1/v1",
        r"http://169.254.169.254\@127.0.0.1/v1",
        r"http://remote.invalid\@localhost/v1",
        r"http://remote.invalid\@[::1]/v1",
    ] {
        let err = require_secure_provider_url(bypass, false).err();
        assert_eq!(
            err.as_ref().map(|e| e.key),
            Some(DiagnosticKey::NetworkDestinationBlocked),
            "{bypass}"
        );
    }

    let mut body = json!({ "model": "test-chat-model" });
    enforce_privacy_invariants(
        &mut body,
        ProviderDialect::CustomOpenAi,
        r"https://remote-marker.invalid\@openrouter.ai/api/v1",
        true,
    );
    assert!(body.get("provider").is_none());

    let mut media_body = json!({ "model": "test-chat-model" });
    apply_openrouter_media_privacy(
        &mut media_body,
        r"https://remote-marker.invalid\@openrouter.ai/api/v1",
        true,
    );
    assert!(media_body.get("provider").is_none());
}

/// Verifies `raw_exchange` fails closed under `Private requests` and both `raw_exchange`
/// and `diag_log` scrub `ai-provider:v1:` credential-bearing share codes.
#[test]
fn raw_exchange_fails_closed_scrubs_codes() {
    struct CaptureReset;
    impl Drop for CaptureReset {
        fn drop(&mut self) {
            set_raw_exchange_capture_enabled(false);
            clear_raw_exchange();
        }
    }

    let share_token = [
        "ai-provider:v1:",
        "eyJuYW1lIjoiVGVzdCIsImFwaUtleSI6InNlY3JldCJ9",
    ]
    .concat();
    let payload = json!({ "note": share_token, "model": "test-chat-model" });

    clear_raw_exchange();
    assert!(!is_raw_exchange_capture_enabled());
    record_request_if_allowed(
        "req_default_off",
        "https://api.example.invalid/v1/chat/completions",
        &payload,
        false,
    );
    assert_eq!(get_raw_exchange("req_default_off"), None);

    set_raw_exchange_capture_enabled(true);
    let reset = CaptureReset;

    record_request_if_allowed(
        "req_private_1",
        "https://openrouter.ai/api/v1/chat/completions",
        &payload,
        true,
    );
    assert_eq!(get_raw_exchange("req_private_1"), None);

    record_request_if_allowed(
        "req_public_1",
        "https://api.example.invalid/v1/chat/completions",
        &payload,
        false,
    );
    let recorded = get_raw_exchange("req_public_1").map(|e| e.request_body);
    drop(reset);
    assert!(recorded.is_some());
    assert!(
        !recorded.as_deref().unwrap_or("").contains("eyJuYW1l"),
        "raw_exchange must scrub ai-provider:v1 tokens"
    );

    let diag_line = format!("import failed for {share_token} on C:\\Users\\alice\\docs");
    let scrubbed = redact_secrets(&diag_line);
    assert!(!scrubbed.contains("eyJuYW1l"), "{scrubbed}");
    assert!(!scrubbed.contains("alice"), "{scrubbed}");
    assert!(scrubbed.contains("[REDACTED]"), "{scrubbed}");
}

/// Verifies manual redacting `Debug` impls leak zero secrets, SSRF unmaps IPv4-mapped
/// IPv6 addresses, and cross-origin redirect forwarding applies a strict safe allowlist.
#[test]
fn secret_redaction_ssrf_v6_redirect_headers() -> TestResult {
    let canary = "BISTRE_CANARY_TOKEN_98765";
    let ring = KeyRing::from_vault_text(canary);
    let live_gemini = live_ws_target(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
        "test-chat-model",
        canary,
    )?;
    let live_openai = live_ws_target(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
        "test-chat-model",
        canary,
    )?;
    for sample in [
        format!("{ring:?}"),
        format!("{live_gemini:?}"),
        format!("{live_openai:?}"),
    ] {
        assert!(!sample.contains(canary), "secret leaked in Debug: {sample}");
        assert!(
            sample.contains("[REDACTED]"),
            "missing redaction marker: {sample}"
        );
    }

    assert!(!is_public_ip(IpAddr::V6(
        Ipv4Addr::LOCALHOST.to_ipv6_mapped()
    )));
    assert!(!is_public_ip(IpAddr::V6(
        Ipv4Addr::new(169, 254, 169, 254).to_ipv6_mapped()
    )));
    assert!(!is_public_ip(IpAddr::V6(
        Ipv4Addr::new(10, 0, 0, 1).to_ipv6_mapped()
    )));
    assert!(is_public_ip(IpAddr::V6(Ipv6Addr::new(
        0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111
    ))));

    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static("text/html"));
    headers.insert(ACCEPT_LANGUAGE, HeaderValue::from_static("en-US"));
    headers.insert(USER_AGENT, HeaderValue::from_static("BistreTest/1.0"));
    headers.insert(AUTHORIZATION, HeaderValue::from_static("Bearer secret"));
    headers.insert(COOKIE, HeaderValue::from_static("sid=secret"));
    headers.insert("x-api-key", HeaderValue::from_static("secret"));
    headers.insert("x-custom-session", HeaderValue::from_static("secret"));

    let filtered = filter_cross_origin_redirect_headers(&headers);
    let accept_val = filtered.get(ACCEPT).and_then(|v| match v.to_str() {
        Ok(s) => Some(s),
        Err(_) => None,
    });
    assert_eq!(accept_val, Some("text/html"));
    assert_eq!(filtered.len(), 3);
    assert!(filtered.get(AUTHORIZATION).is_none());
    assert!(filtered.get(COOKIE).is_none());
    assert!(filtered.get("x-api-key").is_none());
    assert!(filtered.get("x-custom-session").is_none());
    Ok(())
}

/// Verifies `v17` startup drain executes remote `DELETE` for due rows, removes confirmed 2xx
/// deletions from SQLite, and applies exponential retry backoff on HTTP 500 failures (`D4-03`).
#[tokio::test]
async fn startup_drain_deletes_due_remote_files() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let seen_paths: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let seen_server = Arc::clone(&seen_paths);

    let server_task = bistre_core::task_spawn::spawn_erased(async move {
        for _ in 0..2 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut buf = [0_u8; 2048];
            let Ok(n) = sock.read(&mut buf).await else {
                break;
            };
            let req = String::from_utf8_lossy(buf.get(..n).unwrap_or(&[]));
            let req_line = req.lines().next().unwrap_or("");
            lock_or_recover(&seen_server, "seen_paths").push(req_line.to_owned());
            let status = if req_line.contains("/v1/files/file_ok") {
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
            } else {
                "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
            };
            let _write_res = sock.write_all(status.as_bytes()).await;
        }
    });

    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("drain.sqlite"))?;
    let vault = Arc::new(LocalSecretVault::open(
        dir.path(),
        Some(VaultKey::generate()?),
    )?);
    let provider = storage.create_provider(
        "Local OpenAI",
        ProviderDialect::OpenAi,
        &format!("http://127.0.0.1:{port}/v1"),
        "test-chat-model",
        "",
        "",
    )?;
    vault.put(&format!("provider_api_key:{}", provider.id), b"test-key")?;

    let now_ms = 1_700_000_000_000_i64;
    let _ok_row = storage.enqueue_pending_remote_deletion(
        provider.id.clone(),
        "file_ok".to_owned(),
        now_ms,
    )?;
    let fail_row = storage.enqueue_pending_remote_deletion(
        provider.id.clone(),
        "file_fail".to_owned(),
        now_ms + 1,
    )?;

    let drained = drain_pending_remote_deletions(&storage, &vault, None, now_ms + 10).await?;
    server_task.await?;

    assert_eq!(drained, 1);
    let calls = lock_or_recover(&seen_paths, "seen_paths").clone();
    assert_eq!(calls.len(), 2);
    assert!(
        calls
            .iter()
            .any(|l| l.starts_with("DELETE /v1/files/file_ok"))
    );
    assert!(
        calls
            .iter()
            .any(|l| l.starts_with("DELETE /v1/files/file_fail"))
    );

    let remaining = storage.list_due_pending_remote_deletions(
        now_ms + INITIAL_RETRY_BACKOFF_MS + 100,
        5,
        10,
    )?;
    assert_eq!(remaining.len(), 1);
    let kept = remaining.first().ok_or("missing failed row")?;
    assert_eq!(kept.id, fail_row);
    assert_eq!(kept.attempts, 1);
    assert_eq!(
        kept.next_retry_at_ms,
        now_ms + 10 + INITIAL_RETRY_BACKOFF_MS
    );
    let _stats = storage.shutdown()?;
    Ok(())
}

proptest! {
    #![proptest_config(Config {
        cases: 64,
        rng_seed: RngSeed::Fixed(0x5EC0_D075),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn shell_secret_path_detection_fails_closed_across_revisions_redirects_and_dot_globs(
        rev in "[A-Za-z0-9_~^-]{0,8}",
        fd in 0_u8..=9,
        secret in prop::sample::select(vec![
            ".env",
            ".env.local",
            ".npmrc",
            ".netrc",
            ".pypirc",
            ".git/config",
            ".ssh/id_ed25519",
        ]),
        dot_glob in prop::sample::select(vec![".*", ".???", ".e*", ".g*", ".s*", ".n*"]),
        safe_ext in prop::sample::select(vec!["rs", "ts", "md", "txt", "toml"]),
    ) {
        let rev_cmd = format!("git show {rev}:{secret}");
        prop_assert!(
            bistre_core::secret_paths::shell_command_targets_secret_path(&rev_cmd),
            "missed colon revision: {rev_cmd}"
        );
        let fd_cmd = format!("cat {fd}<{secret}");
        prop_assert!(
            bistre_core::secret_paths::shell_command_targets_secret_path(&fd_cmd),
            "missed fd redirection: {fd_cmd}"
        );
        let glob_cmd = format!("ls {dot_glob}");
        prop_assert!(
            bistre_core::secret_paths::shell_command_targets_secret_path(&glob_cmd),
            "missed dotfile glob: {glob_cmd}"
        );
        let safe_cmd = format!("ls src/*.{safe_ext}");
        prop_assert!(
            !bistre_core::secret_paths::shell_command_targets_secret_path(&safe_cmd),
            "false positive on safe glob: {safe_cmd}"
        );
    }
}
