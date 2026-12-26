//! Integration tests for `bistre-ffi` public API surface and error boundaries.

use bistre_ffi::api::{
    EventFrame, default_title_prompt, provider_dialect_descriptors_json, provider_presets_json,
    resolve_provider_endpoint_json, rpc_call, shutdown_runtime,
};
use serde_json::Value;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn static_provider_descriptors_presets_and_endpoints_are_valid_json() -> TestResult {
    let dialects: Value = serde_json::from_str(&provider_dialect_descriptors_json())?;
    let dialect_arr = dialects.as_array().ok_or("dialects must be an array")?;
    assert_eq!(dialect_arr.len(), 4);

    let presets: Value = serde_json::from_str(&provider_presets_json())?;
    let preset_arr = presets.as_array().ok_or("presets must be an array")?;
    assert!(preset_arr.len() >= 2);

    let endpoint: Value = serde_json::from_str(&resolve_provider_endpoint_json(
        "openai",
        "https://api.openai.com/v1",
    ))?;
    assert!(
        endpoint
            .get("chat_url")
            .and_then(Value::as_str)
            .is_some_and(|u| u.starts_with("https://"))
    );
    assert!(
        endpoint
            .get("models_url")
            .and_then(Value::as_str)
            .is_some_and(|u| u.contains("/models"))
    );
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

    let created_raw = rpc_call(
        "create_thread".to_owned(),
        serde_json::json!([null, "FFI Integration", "chat", null, null]).to_string(),
    )
    .await
    .map_err(|e| format!("create_thread failed: {e}"))?;
    let created: Value = serde_json::from_str(&created_raw)?;
    assert_eq!(
        created.get("title").and_then(Value::as_str),
        Some("FFI Integration")
    );

    shutdown_runtime()
        .await
        .map_err(|e| format!("shutdown_runtime failed: {e}"))?;
    Ok(())
}
