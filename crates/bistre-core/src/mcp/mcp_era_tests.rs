//! Unit tests for `mcp_era` protocol probing, MRTR parsing, wire params, and HTTP era CAS.

use super::*;
use crate::mcp::mcp_wire::{ToolCallParams, WithModernMeta};
use crate::tool_spill::err_mcp;
use serde_json::json;

fn rpc_err(code: i64) -> BistreResult<JsonRpcResponse> {
    Err(err_mcp(format!("mcp_rpc_error_{code};reason=x")))
}

fn detail(d: &str) -> BistreResult<JsonRpcResponse> {
    Err(err_mcp(d))
}

fn resp(raw: &str) -> BistreResult<JsonRpcResponse> {
    JsonRpcResponse::from_json_str(raw)
}

#[test]
fn the_probe_tells_modern_from_legacy_and_never_falls_back_on_a_modern_error() -> BistreResult<()> {
    let modern = resp(
        r#"{"result": {"resultType": "complete", "supportedVersions": ["2025-11-25", "2026-07-28"]}}"#,
    )?;
    assert_eq!(probe_verdict(Ok(modern))?, ProbeVerdict::Modern);
    let other = resp(r#"{"result": {"supportedVersions": ["2027-01-01"]}}"#)?;
    let err = probe_verdict(Ok(other)).err().and_then(|e| e.detail_code);
    assert_eq!(
        err.as_deref(),
        Some("mcp_protocol_unsupported;reason=2027-01-01")
    );
    assert!(probe_verdict(rpc_err(-32022)).is_err());
    assert_eq!(probe_verdict(rpc_err(-32601))?, ProbeVerdict::Legacy);
    assert_eq!(probe_verdict(rpc_err(-32602))?, ProbeVerdict::Legacy);
    assert_eq!(
        probe_verdict(detail("mcp_stdio_timeout"))?,
        ProbeVerdict::Legacy
    );
    assert_eq!(probe_verdict(detail("mcp_http_404"))?, ProbeVerdict::Legacy);
    assert!(probe_verdict(detail("mcp_http_503")).is_err());
    assert!(probe_verdict(detail("mcp_stdio_eof")).is_err());
    Ok(())
}

#[test]
fn only_a_complete_result_is_accepted_and_mrtr_payloads_parse_cleanly() -> BistreResult<()> {
    assert!(complete_result(&resp(r#"{"result": {"content": []}}"#)?).is_ok());
    assert!(complete_result(&resp(r#"{"result": {"resultType": "complete"}}"#)?).is_ok());
    let interim = resp(r#"{"result": {"resultType": "input_required", "inputRequests": {}}}"#)?;
    assert_eq!(
        complete_result(&interim)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_input_required")
    );
    assert!(parse_input_required(&interim).is_none());
    let mrtr = resp(
        r#"{"result": {"resultType": "input_required", "requestState": "tok-1", "inputRequests": {"p": {"method": "ping"}}}}"#,
    )?;
    let parsed = parse_input_required(&mrtr);
    assert_eq!(
        parsed.as_ref().map(|m| m.request_state.as_str()),
        Some("tok-1")
    );
    assert!(complete_result(&resp(r#"{"result": {"resultType": "partial"}}"#)?).is_err());
    Ok(())
}

#[test]
fn parse_input_required_rejects_excessive_request_entries() -> BistreResult<()> {
    let mut requests = Map::new();
    for idx in 0..=MAX_MRTR_INPUT_REQUESTS {
        requests.insert(format!("req_{idx}"), json!({"method": "ping"}));
    }
    let payload = json!({
        "result": {
            "resultType": "input_required",
            "requestState": "state-1",
            "inputRequests": requests
        }
    })
    .to_string();
    let parsed = parse_input_required(&resp(&payload)?);
    assert!(parsed.is_none());
    Ok(())
}

#[test]
fn modern_meta_is_added_to_every_params_shape() -> Result<(), Box<dyn std::error::Error>> {
    let args = json!({});
    let p = serde_json::to_value(WithModernMeta::new(ToolCallParams {
        name: "t",
        arguments: &args,
    }))?;
    assert_eq!(p.get("name").and_then(Value::as_str), Some("t"));
    assert_eq!(
        p.pointer("/_meta/io.modelcontextprotocol~1protocolVersion")
            .and_then(Value::as_str),
        Some(MCP_PROTOCOL_2026)
    );
    assert!(
        p.pointer("/_meta/io.modelcontextprotocol~1clientCapabilities")
            .is_some_and(Value::is_object)
    );
    assert_eq!(
        p.pointer("/_meta/io.modelcontextprotocol~1clientInfo/name")
            .and_then(Value::as_str),
        Some("Bistre")
    );
    let empty = serde_json::to_value(WithModernMeta::empty())?;
    assert!(empty.get("_meta").is_some_and(Value::is_object));
    Ok(())
}

#[test]
fn mcp_wire_params_serialize_exact_json_without_flatten() -> Result<(), Box<dyn std::error::Error>>
{
    use crate::mcp::mcp_wire::{
        EmptyObject, ListenParams, ModernMeta, MrtrToolCallParams, SessionParams, TaskIdParams,
    };

    let meta_json = serde_json::to_string(&ModernMeta::current())?;
    let meta_inner = meta_json
        .strip_prefix('{')
        .and_then(|s| s.strip_suffix('}'))
        .ok_or("ModernMeta did not serialize as object")?;
    let args = json!({"q": 1});

    assert_eq!(
        serde_json::to_string(&WithModernMeta::empty())?,
        format!(r#"{{"_meta":{meta_json}}}"#)
    );
    assert_eq!(
        serde_json::to_string(&WithModernMeta::new(ListenParams::tools_list_changed()))?,
        format!(r#"{{"_meta":{meta_json},"notifications":{{"toolsListChanged":true}}}}"#)
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(false, &EmptyObject))?,
        "{}"
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(false, ToolsListParams { cursor: None }))?,
        "{}"
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(
            true,
            ToolsListParams {
                cursor: Some("next")
            }
        ))?,
        format!(r#"{{"_meta":{meta_json},"cursor":"next"}}"#)
    );
    let call = ToolCallParams {
        name: "search",
        arguments: &args,
    };
    assert_eq!(
        serde_json::to_string(&SessionParams::new(false, &call))?,
        r#"{"name":"search","arguments":{"q":1}}"#
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(true, &call))?,
        format!(r#"{{"_meta":{meta_json},"name":"search","arguments":{{"q":1}}}}"#)
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(false, TaskIdParams { task_id: "t-9" }))?,
        r#"{"taskId":"t-9"}"#
    );
    assert_eq!(
        serde_json::to_string(&SessionParams::new(true, TaskIdParams { task_id: "t-9" }))?,
        format!(r#"{{"_meta":{meta_json},"taskId":"t-9"}}"#)
    );

    let mut responses = Map::new();
    responses.insert("p".to_owned(), json!({"ok": true}));
    let mrtr_legacy = MrtrToolCallParams::new(false, "search", &args, "st-1", &responses);
    assert_eq!(
        serde_json::to_string(&mrtr_legacy)?,
        r#"{"_meta":{"io.modelcontextprotocol/requestState":"st-1","io.modelcontextprotocol/inputResponses":{"p":{"ok":true}}},"name":"search","arguments":{"q":1}}"#
    );
    let mrtr_modern = MrtrToolCallParams::new(true, "search", &args, "st-1", &responses);
    assert_eq!(
        serde_json::to_string(&mrtr_modern)?,
        format!(
            r#"{{"_meta":{{{meta_inner},"io.modelcontextprotocol/requestState":"st-1","io.modelcontextprotocol/inputResponses":{{"p":{{"ok":true}}}}}},"name":"search","arguments":{{"q":1}}}}"#
        )
    );
    Ok(())
}

fn legacy_era(sid: &str) -> HttpEra {
    HttpEra::Legacy {
        session_id: Some(sid.to_owned()),
        protocol_version: crate::mcp::MCP_PROTOCOL_2025.to_owned(),
    }
}

#[test]
fn http_era_cas_preserves_same_gen_bumps_on_rotation_and_rejects_aba() {
    let _shared = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.blocking_read();
    let key = "test-http-era-cas-key";
    let srv = "test-http-era-cas-srv";

    let s1 = legacy_era("s1");
    let s1_rot = legacy_era("s1-rotated");
    let s2 = legacy_era("s2");

    let inst1 = install_http_era(key, srv, s1.clone());
    assert_eq!(inst1.replaced, None);
    assert_eq!(
        cached_http_era_with_generation(key),
        Some((s1.clone(), inst1.generation))
    );

    assert_eq!(
        update_http_era_if_generation(key, inst1.generation, s1.clone()),
        Some(inst1.generation)
    );

    let rotated_gen = update_http_era_if_generation(key, inst1.generation, s1_rot.clone());
    assert!(rotated_gen.is_some_and(|g| g > inst1.generation));
    let rotated_gen = rotated_gen.unwrap_or(0);
    assert_eq!(
        update_http_era_if_generation(key, inst1.generation, s1.clone()),
        None
    );
    assert!(!forget_http_era_if_generation(key, inst1.generation));

    let inst2 = install_http_era(key, srv, s2.clone());
    assert_eq!(inst2.replaced, Some(s1_rot));
    assert!(inst2.generation > rotated_gen);
    assert_eq!(
        update_http_era_if_generation(key, rotated_gen, s1.clone()),
        None
    );
    assert!(!forget_http_era_if_generation(key, rotated_gen));
    assert_eq!(cached_http_era(key), Some(s2));

    assert!(forget_http_era_if_generation(key, inst2.generation));
    assert_eq!(cached_http_era(key), None);
    let inst3 = install_http_era(key, srv, s1.clone());
    assert!(inst3.generation > inst2.generation);
    assert!(!forget_http_era_if_generation(key, inst1.generation));
    assert!(forget_http_era_if_generation(key, inst3.generation));
}
