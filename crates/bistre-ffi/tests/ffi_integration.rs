//! Integration tests for `bistre-ffi` public API surface and error boundaries.

use bistre_ffi::api::{
    EventFrame, default_title_prompt, provider_dialect_descriptors_bin, provider_presets_bin,
    resolve_provider_endpoint_bin, rpc_call, shutdown_runtime,
};
use bistre_protocol::binary_ipc::BinReader;
#[cfg(feature = "in-process-engine")]
use serde_json::Value;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn static_provider_descriptors_presets_and_endpoints_are_valid_binary() -> TestResult {
    let dialects_raw = provider_dialect_descriptors_bin();
    let mut rd = BinReader::new(&dialects_raw);
    let dialect_count = rd.read_usize_u32()?;
    assert_eq!(dialect_count, 4);
    for _ in 0..dialect_count {
        let (id, base, path, req_key) = (
            rd.read_string()?,
            rd.read_string()?,
            rd.read_string()?,
            rd.read_bool()?,
        );
        assert!(!id.is_empty() && !path.is_empty());
        assert!(base.is_empty() || base.starts_with("http") || !req_key);
    }
    rd.finish()?;

    let presets_raw = provider_presets_bin();
    let mut rp = BinReader::new(&presets_raw);
    let preset_count = rp.read_usize_u32()?;
    assert!(preset_count >= 2);
    for _ in 0..preset_count {
        let (name, dialect, url, _req_key, _icon) = (
            rp.read_string()?,
            rp.read_string()?,
            rp.read_string()?,
            rp.read_bool()?,
            rp.read_string()?,
        );
        assert!(!name.is_empty() && !dialect.is_empty() && !url.is_empty());
    }
    rp.finish()?;

    let endpoint_raw = resolve_provider_endpoint_bin("openai", "https://api.openai.com/v1");
    let mut re = BinReader::new(&endpoint_raw);
    let chat_url = re.read_string()?;
    let models_url = re.read_string()?;
    re.finish()?;
    assert!(chat_url.starts_with("https://"));
    assert!(models_url.contains("/models"));
    assert_ne!(default_title_prompt().trim(), "");

    let frame = EventFrame {
        kind: 0,
        thread_id: "t1".to_owned(),
        node_id: "n1".to_owned(),
        text: "hello".to_owned(),
        payload: Vec::new(),
    };
    assert_eq!(frame.kind, 0);
    Ok(())
}

#[tokio::test]
async fn rpc_call_before_init_fails_closed() -> TestResult {
    shutdown_runtime()
        .await
        .map_err(|e| format!("shutdown failed: {e}"))?;
    let err = rpc_call("get_health".to_owned(), "[]".to_owned())
        .await
        .err()
        .ok_or("rpc_call before init must fail closed")?;
    assert_ne!(err, "");
    Ok(())
}

#[cfg(feature = "in-process-engine")]
#[tokio::test]
async fn in_process_runtime_init_rpc_and_shutdown_roundtrip() -> TestResult {
    let dir = tempfile::tempdir()?;
    let data_dir = dir
        .path()
        .to_str()
        .ok_or("tempdir path is not UTF-8")?
        .to_owned();
    let vault_key = bistre_crypto::VaultKey::generate()?.as_bytes().to_vec();

    let health_raw = bistre_ffi::api::init_runtime(data_dir, Some(vault_key))
        .await
        .map_err(|e| format!("init_runtime failed: {e}"))?;
    let health: Value = serde_json::from_str(&health_raw)?;
    assert_eq!(
        health.get("wal_mode_active").and_then(Value::as_bool),
        Some(true)
    );

    let bad_params = rpc_call("list_threads".to_owned(), "{not-json".to_owned())
        .await
        .err()
        .ok_or("malformed params JSON must fail closed")?;
    assert!(bad_params.contains("diag.validation.invalid_input"));

    let created_bytes = bistre_ffi::api::rpc_call_bin(
        "create_thread".to_owned(),
        serde_json::json!([null, "FFI Integration", "chat", null, null]).to_string(),
    )
    .await
    .map_err(|e| format!("create_thread failed: {e}"))?;
    let created = bistre_protocol::decode_thread_summary(&created_bytes)?;
    assert_eq!(created.title, "FFI Integration");

    shutdown_runtime()
        .await
        .map_err(|e| format!("shutdown_runtime failed: {e}"))?;
    Ok(())
}
