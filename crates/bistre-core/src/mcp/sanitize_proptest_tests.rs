//! Deterministic `proptest` suites for `mcp::sanitize`: depth, node, property, serialized-size,
//! forbidden-keyword, tool-name wire cap, and media-blob cap invariants on arbitrary nested JSON.

use base64::Engine as _;
use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use serde_json::{Map, Value, json};
use tempfile::tempdir;

use super::{
    MAX_MCP_MEDIA_ATTACHMENTS, MAX_MCP_SCHEMA_DEPTH, MAX_MCP_SCHEMA_NODES,
    MAX_MCP_SCHEMA_PROPERTIES, MAX_MCP_TOOL_NAME_WIRE_LEN, MAX_MCP_TOOL_SCHEMA_BYTES,
    exposed_mcp_tool_name, parse_mcp_call_result_raw, sanitize_mcp_input_schema,
};
use crate::mcp::MAX_MCP_TOOL_RESULT_BYTES;

fn raw_from_val(val: &Value) -> Result<Box<serde_json::value::RawValue>, serde_json::Error> {
    serde_json::value::RawValue::from_string(val.to_string())
}

const FORBIDDEN_KEYWORDS: &[&str] = &[
    "$schema",
    "$defs",
    "$ref",
    "additionalProperties",
    "anyOf",
    "oneOf",
    "allOf",
    "not",
    "const",
    "examples",
    "readOnly",
    "default",
    "if",
    "then",
    "else",
];

fn arb_json_value() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        Just(Value::Null),
        any::<bool>().prop_map(Value::Bool),
        (-1000_i64..1000).prop_map(|n| Value::Number(n.into())),
        prop_oneof![
            Just("object".to_owned()),
            Just("string".to_owned()),
            Just("integer".to_owned()),
            Just("boolean".to_owned()),
            Just("null".to_owned()),
            "[a-zA-Z0-9_$-]{0,24}",
        ]
        .prop_map(Value::String),
    ];
    let key_strat = prop_oneof![
        Just("type".to_owned()),
        Just("properties".to_owned()),
        Just("items".to_owned()),
        Just("required".to_owned()),
        Just("description".to_owned()),
        Just("enum".to_owned()),
        Just("const".to_owned()),
        Just("anyOf".to_owned()),
        Just("oneOf".to_owned()),
        Just("$schema".to_owned()),
        Just("$defs".to_owned()),
        Just("$ref".to_owned()),
        Just("additionalProperties".to_owned()),
        Just("examples".to_owned()),
        Just("readOnly".to_owned()),
        "[a-z]{1,8}",
    ];
    leaf.prop_recursive(16, 128, 8, move |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..6).prop_map(Value::Array),
            prop::collection::btree_map(key_strat.clone(), inner, 0..8)
                .prop_map(|m| Value::Object(m.into_iter().collect())),
        ]
    })
}

fn check_schema_invariants(val: &Value, depth: usize, nodes: &mut usize) -> Result<(), String> {
    let Some(obj) = val.as_object() else {
        return Err("schema node must be JSON object".to_owned());
    };
    *nodes += 1;
    if depth > MAX_MCP_SCHEMA_DEPTH + 1 {
        return Err(format!("depth {depth} exceeded cap"));
    }
    for &kw in FORBIDDEN_KEYWORDS {
        if obj.contains_key(kw) {
            return Err(format!("forbidden keyword leaked: {kw}"));
        }
    }
    if let Some(Value::Object(props)) = obj.get("properties") {
        if props.len() > MAX_MCP_SCHEMA_PROPERTIES {
            return Err(format!("properties len {} exceeded cap", props.len()));
        }
        for child in props.values() {
            check_schema_invariants(child, depth + 1, nodes)?;
        }
        if let Some(Value::Array(req)) = obj.get("required") {
            if req.len() > MAX_MCP_SCHEMA_PROPERTIES {
                return Err("required len exceeded cap".to_owned());
            }
            for item in req {
                let Some(name) = item.as_str() else {
                    return Err("required entry must be string".to_owned());
                };
                if !props.contains_key(name) {
                    return Err(format!("dangling required key: {name}"));
                }
            }
        }
    }
    if let Some(items) = obj.get("items") {
        check_schema_invariants(items, depth + 1, nodes)?;
    }
    Ok(())
}

#[test]
fn schema_sanitization_strips_unsupported_keywords_and_normalizes_nullable_types() {
    let raw = json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$defs": { "x": { "type": "string" } },
        "type": "object",
        "additionalProperties": false,
        "properties": {
            "query": { "type": ["string", "null"], "examples": ["rust"], "readOnly": true },
            "mode": { "const": "fast" },
            "limit": { "anyOf": [{ "type": "integer", "minimum": 1 }, { "type": "null" }], "description": "Max rows" }
        },
        "required": ["query", "ghost_missing"]
    });
    let clean = sanitize_mcp_input_schema(Some(raw));
    assert!(clean.get("$schema").is_none());
    assert!(clean.get("$defs").is_none());
    assert!(clean.get("additionalProperties").is_none());
    assert_eq!(
        clean.pointer("/properties/query/type"),
        Some(&json!("string"))
    );
    assert!(clean.pointer("/properties/query/examples").is_none());
    assert_eq!(
        clean.pointer("/properties/mode/enum"),
        Some(&json!(["fast"]))
    );
    assert_eq!(
        clean.pointer("/properties/limit/type"),
        Some(&json!("integer"))
    );
    assert_eq!(
        clean.pointer("/properties/limit/description"),
        Some(&json!("Max rows"))
    );
    assert_eq!(clean.get("required"), Some(&json!(["query"])));
}

#[test]
fn exposed_tool_names_avoid_uuidv7_and_long_prefix_collisions() {
    let srv_a = "mcp_0195a000000070008000000000000001";
    let srv_b = "mcp_0195a000000070008000000000000002";
    let name_a = exposed_mcp_tool_name(srv_a, "search_issues");
    let name_b = exposed_mcp_tool_name(srv_b, "search_issues");
    assert_ne!(name_a, name_b);
    assert!(name_a.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
    assert!(name_b.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
    assert!(name_a.starts_with("mcp__"));
    assert_eq!(
        exposed_mcp_tool_name("srv1", "tool_00"),
        "mcp__srv1__tool_00"
    );
    let long_a = exposed_mcp_tool_name("s", "organization_repository_pull_request_create");
    let long_b = exposed_mcp_tool_name("s", "organization_repository_pull_request_update");
    assert_ne!(long_a, long_b);
    assert!(long_a.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
}

#[test]
fn mcp_media_sniffs_magic_bytes_and_caps_attachment_count() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempdir()?;
    let svg_b64 = base64::engine::general_purpose::STANDARD.encode(b"<svg onload=alert(1)>");
    let wav_b64 = base64::engine::general_purpose::STANDARD.encode(b"RIFF\x24\x00\x00\x00WAVEfmt ");
    let png_b64 =
        base64::engine::general_purpose::STANDARD.encode([137_u8, 80, 78, 71, 13, 10, 26, 10]);
    let spoofed_raw = raw_from_val(&json!({
        "content": [
            { "type": "image", "mimeType": "image/png", "data": svg_b64 },
            { "type": "image", "mimeType": "image/png", "data": wav_b64 }
        ]
    }))?;
    let spoofed = parse_mcp_call_result_raw(&spoofed_raw, Some(dir.path()))?;
    assert_eq!(spoofed.media_attachments.len(), 0);

    let many: Vec<Value> = (0..12)
        .map(|_| json!({ "type": "image", "mimeType": "image/png", "data": png_b64 }))
        .collect();
    let capped_raw = raw_from_val(&json!({ "content": many }))?;
    let capped = parse_mcp_call_result_raw(&capped_raw, Some(dir.path()))?;
    assert_eq!(capped.media_attachments.len(), MAX_MCP_MEDIA_ATTACHMENTS);
    assert!(capped.text.contains("attachment cap reached"));
    Ok(())
}

#[test]
fn parse_mcp_call_result_raw_handles_resources_errors_fallbacks_and_truncation()
-> Result<(), Box<dyn std::error::Error>> {
    let rich = serde_json::value::RawValue::from_string(
        r#"{
            "is_error": true,
            "content": [
                { "type": "text", "text": "hello" },
                { "type": "resource", "resource": { "uri": "file:///a.txt", "text": "body" } },
                { "type": "resource", "resource": { "uri": "file:///b.bin", "blob": "AAAA" } },
                { "type": "resource_link", "uri": "https://example.invalid/doc", "name": "Doc" },
                { "type": "custom", "k": "spaced value" }
            ]
        }"#
        .to_owned(),
    )?;
    let out = parse_mcp_call_result_raw(&rich, None)?;
    assert!(out.is_error);
    assert_eq!(
        out.text,
        "hello\n[Resource: file:///a.txt]\nbody\n[Binary resource: file:///b.bin]\n[Resource link: Doc (https://example.invalid/doc)]\n{\"type\":\"custom\",\"k\":\"spaced value\"}"
    );

    let empty =
        serde_json::value::RawValue::from_string(r#"{"isError":true,"content":[]}"#.to_owned())?;
    let empty_out = parse_mcp_call_result_raw(&empty, None)?;
    assert!(empty_out.is_error);
    assert_eq!(empty_out.text, r#"{"isError":true,"content":[]}"#);

    let huge_text = "a".repeat(MAX_MCP_TOOL_RESULT_BYTES + 64);
    let huge_raw = raw_from_val(&json!({ "content": [{ "type": "text", "text": huge_text }] }))?;
    let huge_out = parse_mcp_call_result_raw(&huge_raw, None)?;
    assert!(huge_out.text.ends_with("...[truncated_256kib]"));
    assert_eq!(
        huge_out.text.len(),
        MAX_MCP_TOOL_RESULT_BYTES + "...[truncated_256kib]".len()
    );
    Ok(())
}

#[test]
fn extreme_depth_width_and_serialized_size_are_capped() {
    // 1. Deeply nested schema (> MAX_MCP_SCHEMA_DEPTH)
    let mut deep = json!({ "type": "string", "$ref": "#/defs/x" });
    for _ in 0..24 {
        deep = json!({ "type": "object", "properties": { "n": deep } });
    }
    let clean_deep = sanitize_mcp_input_schema(Some(deep));
    let mut nodes = 0;
    assert!(check_schema_invariants(&clean_deep, 0, &mut nodes).is_ok());

    // 2. Excess properties (> MAX_MCP_SCHEMA_PROPERTIES)
    let mut wide_props = Map::new();
    for i in 0..(MAX_MCP_SCHEMA_PROPERTIES + 40) {
        wide_props.insert(format!("p_{i}"), json!({ "type": "string" }));
    }
    let clean_wide = sanitize_mcp_input_schema(Some(json!({
        "type": "object",
        "properties": wide_props
    })));
    let kept_len = clean_wide
        .get("properties")
        .and_then(Value::as_object)
        .map_or(0, Map::len);
    assert!(kept_len <= MAX_MCP_SCHEMA_PROPERTIES);

    // 3. Oversized serialized schema (> MAX_MCP_TOOL_SCHEMA_BYTES) falls back to minimal object
    let mut huge_props = Map::new();
    let desc_chunk = "x".repeat(512);
    for i in 0..64 {
        huge_props.insert(
            format!("field_{i}"),
            json!({ "type": "string", "description": desc_chunk }),
        );
    }
    let clean_huge = sanitize_mcp_input_schema(Some(json!({
        "type": "object",
        "properties": huge_props
    })));
    assert_eq!(clean_huge, json!({ "type": "object" }));
}

#[test]
fn nested_nullable_union_depth_cap() {
    fn wrap_nullable_unions(layers: usize) -> Value {
        let mut node = json!({ "type": "string", "description": "leaf" });
        for _ in 0..layers {
            node = json!({ "anyOf": [node, { "type": "null" }] });
        }
        node
    }

    // Property value starts at depth = 1; (MAX_MCP_SCHEMA_DEPTH - 1) union layers land the leaf
    // at depth == MAX_MCP_SCHEMA_DEPTH (kept), while MAX_MCP_SCHEMA_DEPTH layers land at
    // MAX_MCP_SCHEMA_DEPTH + 1 (capped to minimal object).
    let raw = json!({
        "type": "object",
        "properties": {
            "within_cap": wrap_nullable_unions(MAX_MCP_SCHEMA_DEPTH - 1),
            "past_cap": wrap_nullable_unions(MAX_MCP_SCHEMA_DEPTH),
        }
    });
    let clean = sanitize_mcp_input_schema(Some(raw));
    assert_eq!(
        clean.pointer("/properties/within_cap/type"),
        Some(&json!("string"))
    );
    assert_eq!(
        clean.pointer("/properties/within_cap/description"),
        Some(&json!("leaf"))
    );
    assert_eq!(
        clean.pointer("/properties/past_cap/type"),
        Some(&json!("object"))
    );
    assert!(clean.pointer("/properties/past_cap/description").is_none());
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0x00CF_5A11),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn sanitize_mcp_input_schema_preserves_all_caps_and_strips_forbidden_keywords(
        raw in arb_json_value(),
    ) {
        let cleaned = sanitize_mcp_input_schema(Some(raw));
        prop_assert_eq!(cleaned.get("type"), Some(&Value::String("object".to_owned())));
        let serialized = serde_json::to_string(&cleaned)
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        prop_assert!(serialized.len() <= MAX_MCP_TOOL_SCHEMA_BYTES);
        let mut nodes = 0_usize;
        let check = check_schema_invariants(&cleaned, 0, &mut nodes);
        prop_assert!(check.is_ok(), "{check:?}");
        prop_assert!(nodes <= MAX_MCP_SCHEMA_NODES + 1);
    }

    #[test]
    fn exposed_mcp_tool_name_is_bounded_ascii_and_collision_resistant(
        srv_a in ".{0,64}",
        tool_a in ".{0,64}",
        srv_b in ".{0,64}",
        tool_b in ".{0,64}",
    ) {
        let name_a = exposed_mcp_tool_name(&srv_a, &tool_a);
        let name_b = exposed_mcp_tool_name(&srv_b, &tool_b);
        prop_assert!(name_a.starts_with("mcp__"));
        prop_assert!(name_a.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
        prop_assert!(name_a.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'));
        if (srv_a, tool_a) != (srv_b, tool_b) {
            prop_assert_ne!(name_a, name_b);
        }
    }

    #[test]
    fn parse_mcp_call_result_caps_media_attachments_and_text_size(
        valid_pngs in 0_usize..14,
        spoofed_blobs in 0_usize..6,
        text_chunks in prop::collection::vec("[a-z0-9 ]{0,128}", 0..8),
    ) {
        let dir = tempdir().map_err(|e| TestCaseError::fail(e.to_string()))?;
        let png_b64 = base64::engine::general_purpose::STANDARD
            .encode([137_u8, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0]);
        let spoof_b64 = base64::engine::general_purpose::STANDARD.encode(b"<svg onload=alert(1)>");
        let mut content = Vec::new();
        for t in text_chunks {
            content.push(json!({ "type": "text", "text": t }));
        }
        for _ in 0..spoofed_blobs {
            content.push(json!({ "type": "image", "mimeType": "image/png", "data": spoof_b64 }));
        }
        for _ in 0..valid_pngs {
            content.push(json!({ "type": "image", "mimeType": "image/png", "data": png_b64 }));
        }
        let raw = raw_from_val(&json!({ "content": content }))
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let out = parse_mcp_call_result_raw(&raw, Some(dir.path()))
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        prop_assert!(out.media_attachments.len() <= MAX_MCP_MEDIA_ATTACHMENTS);
        prop_assert_eq!(out.media_attachments.len(), valid_pngs.min(MAX_MCP_MEDIA_ATTACHMENTS));
        prop_assert!(out.text.len() <= MAX_MCP_TOOL_RESULT_BYTES + 32);
    }
}
