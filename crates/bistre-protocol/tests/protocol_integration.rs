//! Integration tests for `bistre-protocol` wire DTOs, money math, dialect resolution, and utilities.

use std::path::Path;

use bistre_protocol::{
    BistreError, DiagnosticKey, MoneyMicros, ProviderDialect, RpcMutabilityKind,
    atomic_write_bytes, build_search_snippet, classify_rpc_method, is_loopback_url,
    normalize_path_lexical, project_node_meta_single_pass, relativize_under_data_dir,
    resolve_base_url, resolve_endpoint, resolve_under_data_dir,
};
use serde_json::json;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn money_micros_and_diagnostic_keys_serialize_deterministically() -> TestResult {
    let a = MoneyMicros::from_micros(1_250_000);
    let b = MoneyMicros::from_micros(750_000);
    assert_eq!(a.saturating_add(b).as_micros(), 2_000_000);
    assert_eq!(
        MoneyMicros::from_micros(i64::MAX).saturating_add(MoneyMicros::from_micros(10)),
        MoneyMicros::from_micros(i64::MAX)
    );

    let serialized_money = serde_json::to_string(&a)?;
    assert_eq!(serialized_money, "1250000");
    assert_eq!(serde_json::from_str::<MoneyMicros>(&serialized_money)?, a);

    let diag_json = serde_json::to_string(&DiagnosticKey::WalletCeilingExceeded)?;
    assert_eq!(diag_json, "\"diag.wallet.ceiling_exceeded\"");
    let err = BistreError::with_detail(DiagnosticKey::InvalidInput, "bad_field");
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("bad_field"));
    Ok(())
}

#[test]
fn dialect_endpoint_and_loopback_resolution_handle_all_dialects() {
    for dialect in ProviderDialect::ALL {
        let base = resolve_base_url(dialect, "");
        assert_ne!(base, "");
        let resolved = resolve_endpoint(dialect, &base);
        if dialect == ProviderDialect::CustomOpenAi {
            assert!(resolved.chat_url.starts_with("http://"));
            assert!(resolved.models_url.starts_with("http://"));
        } else {
            assert!(resolved.chat_url.starts_with("https://"));
            assert!(resolved.models_url.starts_with("https://"));
        }
    }
    assert!(is_loopback_url("http://127.0.0.1:11434/v1"));
    assert!(is_loopback_url("http://localhost:8080/v1"));
    assert!(is_loopback_url("http://[::1]:11434/v1"));
    assert!(!is_loopback_url("https://api.openai.com/v1"));
}

#[test]
fn atomic_io_path_normalization_and_data_dir_relativization_work() -> TestResult {
    let dir = tempdir()?;
    let target = dir.path().join("state.json");
    atomic_write_bytes(&target, br#"{"ok":true}"#)?;
    assert_eq!(std::fs::read(&target)?, br#"{"ok":true}"#);

    let norm = normalize_path_lexical(Path::new("/a/b/../c/./d.txt"));
    assert_eq!(norm, Path::new("/a/c/d.txt"));

    let target_str = target.to_str().ok_or("target path is not UTF-8")?;
    let rel = relativize_under_data_dir(dir.path(), target_str);
    assert!(rel.starts_with(bistre_protocol::DATA_DIR_PATH_PREFIX));
    let resolved = resolve_under_data_dir(dir.path(), &rel);
    assert_eq!(Path::new(&resolved), target.as_path());
    Ok(())
}

#[test]
fn rpc_classification_meta_projection_and_search_snippets_enforce_contracts() {
    let (_wait, mutability) = classify_rpc_method("list_threads");
    assert_eq!(mutability, RpcMutabilityKind::Idempotent);

    let raw_meta = json!({
        "model": "test-chat-model",
        "provider_id": "openai",
        "tool_calls": [{"id": "c1", "name": "read_file"}],
        "input_tokens": 120,
        "output_tokens": 45
    })
    .to_string();
    let projected = project_node_meta_single_pass(Some(&raw_meta));
    assert!(!projected.interrupted);
    assert!(!projected.truncated);
    assert!(projected.slim_meta_json.is_some());

    let snippet = build_search_snippet("prefix İstanbul target suffix", "target", true);
    assert!(snippet.contains("[target]"));
}
