use super::*;
use bistre_protocol::replay::digest_canonical_json_slice;
use serde_json::json;

#[test]
fn wire_tool_serializes_byte_identically_across_all_four_dialects() -> Result<(), serde_json::Error>
{
    let params_val = json!({
        "type": "object",
        "properties": {
            "path": { "type": "string" },
            "limit": { "type": "integer" }
        },
        "required": ["path"]
    });
    let schema = WireSchema::from_value(&params_val);

    let cases = [
        (
            WireTool::openai("read", "Read a file", schema.clone()),
            json!({
                "type": "function",
                "name": "read",
                "description": "Read a file",
                "parameters": params_val
            }),
        ),
        (
            WireTool::anthropic("read", "Read a file", schema.clone()),
            json!({
                "name": "read",
                "description": "Read a file",
                "input_schema": params_val
            }),
        ),
        (
            WireTool::anthropic_deferred("mcp__db__query", "Run SQL", schema.clone()),
            json!({
                "name": "mcp__db__query",
                "description": "Run SQL",
                "input_schema": params_val,
                "defer_loading": true
            }),
        ),
        (
            WireTool::anthropic_tool_search(),
            json!({
                "type": ANTHROPIC_TOOL_SEARCH_BM25,
                "name": "tool_search"
            }),
        ),
        (
            WireTool::custom_openai("read", "Read a file", schema),
            json!({
                "type": "function",
                "function": {
                    "name": "read",
                    "description": "Read a file",
                    "parameters": params_val
                }
            }),
        ),
    ];

    for (typed, expected_value) in &cases {
        assert_eq!(
            serde_json::to_string(typed)?,
            serde_json::to_string(expected_value)?
        );
    }

    let typed_slice: Vec<WireTool> = cases.iter().map(|(t, _)| t.clone()).collect();
    let value_slice: Vec<Value> = cases.iter().map(|(_, v)| v.clone()).collect();
    let converted = WireTool::to_values(&typed_slice);
    assert_eq!(converted, value_slice);
    assert_eq!(
        serde_json::to_string(&converted)?,
        serde_json::to_string(&value_slice)?
    );
    assert_eq!(
        crate::engine::run_machine::hash_tools_wire(Some(&typed_slice)),
        digest_canonical_json_slice(&value_slice)
    );
    Ok(())
}

#[test]
fn default_object_schema_matches_legacy_json_bytes() -> Result<(), serde_json::Error> {
    let default_schema = WireSchema::default_object();
    let legacy = json!({"type": "object", "properties": {}});
    assert_eq!(
        serde_json::to_string(&default_schema)?,
        serde_json::to_string(&legacy)?
    );
    Ok(())
}

#[test]
fn wire_function_def_canonical_json_blake3_match_value_bytes() -> Result<(), serde_json::Error> {
    let params_val = json!({
        "type": "object",
        "properties": {
            "path": { "type": "string" },
            "limit": { "type": "integer" }
        },
        "required": ["path"]
    });
    let defs = vec![
        WireFunctionDef::new("read", "Read a file", WireSchema::from_value(&params_val)),
        WireFunctionDef::new("noop", "No arguments", WireSchema::default_object()),
    ];
    let legacy_values = vec![
        json!({
            "name": "read",
            "description": "Read a file",
            "parameters": params_val
        }),
        json!({
            "name": "noop",
            "description": "No arguments",
            "parameters": { "type": "object", "properties": {} }
        }),
    ];
    let encoded_defs = serde_json::to_string(&defs)?;
    let encoded_values = serde_json::to_string(&legacy_values)?;
    assert_eq!(encoded_defs, encoded_values);
    assert!(
        encoded_defs.starts_with(r#"[{"description":"Read a file","name":"read","parameters":"#)
    );
    assert_eq!(
        bistre_protocol::replay::digest_canonical_json_bytes(encoded_defs.as_bytes()),
        digest_canonical_json_slice(&legacy_values)
    );
    Ok(())
}

#[test]
fn catalog_wire_tools_match_legacy_value_output_across_all_dialects()
-> Result<(), serde_json::Error> {
    let params_val = json!({
        "type": "object",
        "properties": { "query": { "type": "string" } },
        "required": ["query"]
    });
    let schema = WireSchema::from_value(&params_val);
    let mut catalog = crate::agent_tools::ActiveToolCatalog {
        canonical_schemas: vec![
            WireFunctionDef::new("mcp_call", "Call MCP tool", WireSchema::default_object()),
            WireFunctionDef::new(
                "mcp_schema",
                "Inspect MCP schema",
                WireSchema::default_object(),
            ),
            WireFunctionDef::new(
                "mcp_search",
                "Search MCP tools",
                WireSchema::default_object(),
            ),
            WireFunctionDef::new("read", "Read a file", schema.clone()),
        ],
        ..crate::agent_tools::ActiveToolCatalog::default()
    };
    catalog.deferred_mcp_schemas.insert(
        "mcp__db__query".to_owned(),
        WireFunctionDef::new("mcp__db__query", "Run SQL", schema),
    );
    let canonical_defs: &[WireFunctionDef] = &catalog.canonical_schemas;
    let deferred_defs: &std::collections::HashMap<String, WireFunctionDef> =
        &catalog.deferred_mcp_schemas;
    assert_eq!(canonical_defs.len(), 4);
    assert_eq!(deferred_defs.len(), 1);

    let openai_expected = vec![
        json!({"type": "function", "name": "mcp_call", "description": "Call MCP tool", "parameters": {"type": "object", "properties": {}}}),
        json!({"type": "function", "name": "mcp_schema", "description": "Inspect MCP schema", "parameters": {"type": "object", "properties": {}}}),
        json!({"type": "function", "name": "mcp_search", "description": "Search MCP tools", "parameters": {"type": "object", "properties": {}}}),
        json!({"type": "function", "name": "read", "description": "Read a file", "parameters": params_val}),
    ];
    let anthropic_expected = vec![
        json!({"name": "read", "description": "Read a file", "input_schema": params_val}),
        json!({"type": ANTHROPIC_TOOL_SEARCH_BM25, "name": "tool_search"}),
        json!({"name": "mcp__db__query", "description": "Run SQL", "input_schema": params_val, "defer_loading": true}),
    ];
    let custom_expected = vec![
        json!({"type": "function", "function": {"name": "mcp_call", "description": "Call MCP tool", "parameters": {"type": "object", "properties": {}}}}),
        json!({"type": "function", "function": {"name": "mcp_schema", "description": "Inspect MCP schema", "parameters": {"type": "object", "properties": {}}}}),
        json!({"type": "function", "function": {"name": "mcp_search", "description": "Search MCP tools", "parameters": {"type": "object", "properties": {}}}}),
        json!({"type": "function", "function": {"name": "read", "description": "Read a file", "parameters": params_val}}),
    ];

    assert_eq!(
        serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::OpenAi))?,
        serde_json::to_string(&openai_expected)?
    );
    assert_eq!(
        serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::GoogleGemini))?,
        serde_json::to_string(&openai_expected)?
    );
    assert_eq!(
        serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::Anthropic))?,
        serde_json::to_string(&anthropic_expected)?
    );
    assert_eq!(
        serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::CustomOpenAi))?,
        serde_json::to_string(&custom_expected)?
    );
    assert_eq!(
        catalog.wire_tools_for_dialect(ProviderDialect::Unknown),
        [] as [WireTool; 0]
    );
    Ok(())
}

#[test]
fn wire_schema_decoding_fails_closed_non_object_or_malformed_json() {
    for bad in [
        "", "   ", "{bad", "123", "\"text\"", "[1,2]", "null", "true",
    ] {
        assert!(
            WireSchema::from_json_str(bad).is_err(),
            "from_json_str must reject {bad}"
        );
        let err = WireSchema::decode_json_object(bad);
        assert!(err.is_err(), "decode_json_object must reject {bad}");
        if let Err(bistre_err) = err {
            assert_eq!(bistre_err.key, DiagnosticKey::InvalidInput);
        }
    }
    assert!(WireSchema::try_from_value(&json!(["not", "an", "object"])).is_err());
    let ok =
        WireSchema::decode_json_object(r#"{"type":"object","properties":{"a":{"type":"string"}}}"#);
    assert!(ok.is_ok());
}

#[test]
fn wire_tool_argument_decoding_fails_closed_with_structured_errors() -> BistreResult<()> {
    assert!(WireTool::decode_arguments_json("")?.is_empty());
    assert!(WireTool::decode_arguments_json("  \n\t ")?.is_empty());

    let parsed = WireTool::decode_arguments_json(r#"{"path":"src/lib.rs","limit":10}"#)?;
    assert_eq!(parsed.get("path"), Some(&json!("src/lib.rs")));
    assert_eq!(parsed.get("limit"), Some(&json!(10)));

    let malformed = WireTool::decode_arguments_json("{broken");
    assert_eq!(
        malformed
            .as_ref()
            .err()
            .map(|e| (e.key, e.detail_code.as_deref())),
        Some((
            DiagnosticKey::InvalidInput,
            Some("wire_tool_args_invalid_json")
        ))
    );

    for non_obj in ["[]", "42", "\"str\"", "null", "false"] {
        let res = WireTool::decode_arguments_json(non_obj);
        assert_eq!(
            res.as_ref()
                .err()
                .map(|e| (e.key, e.detail_code.as_deref())),
            Some((
                DiagnosticKey::InvalidInput,
                Some("wire_tool_args_not_object")
            ))
        );
    }

    let values = WireTool::try_to_values(&[WireTool::openai(
        "read",
        "Read file",
        WireSchema::default_object(),
    )])?;
    assert_eq!(values.len(), 1);
    Ok(())
}

#[test]
fn wire_tool_prod_file_stays_within_450_sloc_budget() -> Result<(), Box<dyn std::error::Error>> {
    let manifest = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let src = bistre_protocol::read_bounded_to_string(
        &manifest.join("src/agent/agent_tools/wire_tool.rs"),
        16 * 1024 * 1024,
    )?;
    let sloc = src
        .lines()
        .filter(|l| {
            let t = l.trim();
            !t.is_empty() && !t.starts_with("//")
        })
        .count();
    assert!(
        (30..=450).contains(&sloc),
        "wire_tool.rs: {sloc} prod SLOC (expected 30..=450)"
    );
    Ok(())
}
