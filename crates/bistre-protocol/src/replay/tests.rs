use serde_json::json;

use crate::{DiagnosticKey, NodeRole, ProviderDialect, ToolRiskTier};

use super::{
    ExchangeTerminal, ProviderExchangeQuery, REPLAY_BUNDLE_SCHEMA_VERSION,
    RecordedProviderExchange, RecordedToolExecution, RecordedToolOutcome, RecordedWireFrame,
    ReplayBundle, ReplayCursor, ReplayDiagnostic, ReplayFault, ReplayLineage, ReplayRecorder,
    ToolExecutionQuery, canonicalize_json_value, digest_canonical_json,
    digest_canonical_json_slice, fingerprint_request,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn sample_bundle() -> Result<ReplayBundle, Box<dyn std::error::Error>> {
    let mut rec = ReplayRecorder::new(
        "fixture-sample-01",
        ReplayLineage {
            thread_id: "thread-1".to_owned(),
            root_node_id: Some("node-root".to_owned()),
            parent_node_id: Some("node-user-1".to_owned()),
            run_id: Some("run-1".to_owned()),
            turn_id: Some("turn-1".to_owned()),
            dag_node_ids: vec!["node-root".to_owned(), "node-user-1".to_owned()],
        },
    );
    let fp = fingerprint_request(
        ProviderDialect::OpenAi,
        "test-chat-model",
        "You are helpful.",
        &[(NodeRole::User, "Read README.md")],
        "tools-hash-1",
        None,
    );
    rec.push_exchange(RecordedProviderExchange {
        exchange_index: 0,
        request_id: "run-1:llm:0".to_owned(),
        dialect: ProviderDialect::OpenAi,
        model: "test-chat-model".to_owned(),
        request_fingerprint: fp,
        http_status: 200,
        response_headers: vec![("content-type".to_owned(), "text/event-stream".to_owned())],
        frames: vec![
            RecordedWireFrame {
                index: 0,
                event: Some("response.output_text.delta".to_owned()),
                id: None,
                data: r#"{"type":"response.output_text.delta","delta":"Hello"}"#.to_owned(),
                is_plain_json: false,
            },
            RecordedWireFrame {
                index: 1,
                event: Some("response.completed".to_owned()),
                id: None,
                data: r#"{"type":"response.completed","response":{"status":"completed"}}"#
                    .to_owned(),
                is_plain_json: false,
            },
        ],
        terminal: ExchangeTerminal::Completed,
    });
    rec.push_tool_execution(RecordedToolExecution {
        execution_index: 0,
        tool_name: "read".to_owned(),
        call_id: "call_1".to_owned(),
        arguments_digest: digest_canonical_json(&json!({"path": "README.md", "start_line": 1})),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        outcome: RecordedToolOutcome::Succeeded {
            summary: "read README.md".to_owned(),
            output_text: "Bistre docs".to_owned(),
            diff_text: None,
            checkpoint_id: None,
            duration_ms: 4,
            media_attachments: Vec::new(),
            untrusted_source: Some("workspace_file:README.md".to_owned()),
            untrusted_max_bytes: Some(4096),
            already_framed: false,
        },
    });
    Ok(rec.seal()?)
}

#[test]
fn canonical_json_normalizes_nested_key_order() {
    let a = json!({"z": 1, "a": {"y": true, "x": [3, 2, 1]}});
    let b = json!({"a": {"x": [3, 2, 1], "y": true}, "z": 1});
    assert_eq!(canonicalize_json_value(&a), canonicalize_json_value(&b));
    assert_eq!(digest_canonical_json(&a), digest_canonical_json(&b));
    assert_eq!(digest_canonical_json(&a).len(), 64);
}

#[test]
fn digest_canonical_json_slice_matches_value_array_bit_for_bit() {
    use serde_json::Value;

    assert_eq!(
        digest_canonical_json_slice(&[]),
        digest_canonical_json(&Value::Array(Vec::new()))
    );
    let items = vec![
        json!({"z": 1, "a": {"y": true, "x": [3, 2, 1]}}),
        json!({"name": "write", "args": {"b": "two", "a": "one"}}),
    ];
    let reordered = vec![
        json!({"a": {"x": [3, 2, 1], "y": true}, "z": 1}),
        json!({"args": {"a": "one", "b": "two"}, "name": "write"}),
    ];
    assert_eq!(
        digest_canonical_json_slice(&items),
        digest_canonical_json(&Value::Array(items.clone()))
    );
    assert_eq!(
        digest_canonical_json_slice(&items),
        digest_canonical_json_slice(&reordered)
    );
}

#[test]
fn bundle_seal_verify_roundtrip_rejects_tampering() -> TestResult {
    let bundle = sample_bundle()?;
    assert_eq!(bundle.schema_version, REPLAY_BUNDLE_SCHEMA_VERSION);
    assert_eq!(bundle.content_hash.len(), 64);

    let encoded = bundle.to_verified_json()?;
    let decoded = ReplayBundle::from_verified_json(&encoded)?;
    assert_eq!(decoded, bundle);

    let mut tampered = bundle.clone();
    if let Some(ex) = tampered.exchanges.first_mut()
        && let Some(frame) = ex.frames.first_mut()
    {
        frame.data.push_str(" tampered");
    }
    let err = tampered
        .verify_integrity()
        .err()
        .ok_or("tampered bundle must fail")?;
    assert_eq!(err.key, DiagnosticKey::CryptoSignatureInvalid);

    let cursor_err = ReplayCursor::new(tampered)
        .err()
        .ok_or("cursor must reject tampered bundle")?;
    assert!(matches!(
        cursor_err,
        ReplayDiagnostic::IntegrityFailed { .. }
    ));
    Ok(())
}

#[test]
fn cursor_enforces_strict_sequence_diagnostics() -> TestResult {
    let bundle = sample_bundle()?;
    let mut cursor = ReplayCursor::new(bundle)?;

    let bad_query = ProviderExchangeQuery {
        dialect: ProviderDialect::Anthropic,
        model: "test-chat-model".to_owned(),
        fingerprint: fingerprint_request(
            ProviderDialect::Anthropic,
            "test-chat-model",
            "You are helpful.",
            &[(NodeRole::User, "Read README.md")],
            "tools-hash-1",
            None,
        ),
    };
    let mismatch = cursor
        .next_provider_exchange(&bad_query)
        .err()
        .ok_or("wrong dialect must fail")?;
    assert!(matches!(
        mismatch,
        ReplayDiagnostic::ProviderRequestMismatch { ref field, .. } if field == "dialect"
    ));

    let good_query = ProviderExchangeQuery {
        dialect: ProviderDialect::OpenAi,
        model: "test-chat-model".to_owned(),
        fingerprint: fingerprint_request(
            ProviderDialect::OpenAi,
            "test-chat-model",
            "You are helpful.",
            &[(NodeRole::User, "Read README.md")],
            "tools-hash-1",
            None,
        ),
    };
    let turn = cursor.next_provider_exchange(&good_query)?;
    assert_eq!(turn.frames.len(), 2);

    let extra = cursor
        .next_provider_exchange(&good_query)
        .err()
        .ok_or("extra provider call must fail")?;
    assert!(matches!(
        extra,
        ReplayDiagnostic::UnexpectedProviderCall { .. }
    ));

    let wrong_tool = cursor
        .next_tool_execution(&ToolExecutionQuery {
            tool_name: "read".to_owned(),
            call_id: "call_1".to_owned(),
            arguments_digest: digest_canonical_json(&json!({"path": "OTHER.md"})),
        })
        .err()
        .ok_or("argument mismatch must fail")?;
    assert!(matches!(
        wrong_tool,
        ReplayDiagnostic::ToolExecutionMismatch { ref field, .. } if field == "arguments_digest"
    ));

    let outcome = cursor.next_tool_execution(&ToolExecutionQuery {
        tool_name: "read".to_owned(),
        call_id: "call_1".to_owned(),
        arguments_digest: digest_canonical_json(&json!({"start_line": 1, "path": "README.md"})),
    })?;
    assert!(matches!(outcome, RecordedToolOutcome::Succeeded { .. }));
    cursor.assert_exhausted()?;
    Ok(())
}

#[test]
fn fault_injection_cuts_frames_at_exact_index() -> TestResult {
    let bundle = sample_bundle()?;
    let mut cursor = ReplayCursor::new(bundle)?
        .with_fault(ReplayFault::CancelStreamAtFrame {
            exchange_index: 0,
            at_frame: 1,
        })
        .with_fault(ReplayFault::CancelTool {
            execution_index: 0,
            indeterminate: true,
            detail: Some("injected_cancel".to_owned()),
        });

    let query = ProviderExchangeQuery {
        dialect: ProviderDialect::OpenAi,
        model: "test-chat-model".to_owned(),
        fingerprint: fingerprint_request(
            ProviderDialect::OpenAi,
            "test-chat-model",
            "You are helpful.",
            &[(NodeRole::User, "Read README.md")],
            "tools-hash-1",
            None,
        ),
    };
    let turn = cursor.next_provider_exchange(&query)?;
    assert_eq!(turn.frames.len(), 1);
    assert_eq!(
        turn.terminal,
        ExchangeTerminal::Cancelled { at_frame: Some(1) }
    );

    let tool_outcome = cursor.next_tool_execution(&ToolExecutionQuery {
        tool_name: "read".to_owned(),
        call_id: "call_1".to_owned(),
        arguments_digest: digest_canonical_json(&json!({"path": "README.md", "start_line": 1})),
    })?;
    assert_eq!(
        tool_outcome,
        RecordedToolOutcome::Cancelled {
            indeterminate: true,
            detail: Some("injected_cancel".to_owned()),
        }
    );
    Ok(())
}

fn legacy_dom_bundle_hash(bundle: &ReplayBundle) -> Result<String, Box<dyn std::error::Error>> {
    #[derive(serde::Serialize)]
    struct LegacyEnvelope<'a> {
        schema_version: u32,
        bundle_id: &'a str,
        lineage: &'a ReplayLineage,
        exchanges: &'a [RecordedProviderExchange],
        tool_executions: &'a [RecordedToolExecution],
    }

    let envelope = LegacyEnvelope {
        schema_version: bundle.schema_version,
        bundle_id: &bundle.bundle_id,
        lineage: &bundle.lineage,
        exchanges: &bundle.exchanges,
        tool_executions: &bundle.tool_executions,
    };
    let raw_val = crate::to_json_value(&envelope)?;
    let canonical = canonicalize_json_value(&raw_val);
    let mut hasher = blake3::Hasher::new();
    hasher.update(super::REPLAY_BUNDLE_DOMAIN_TAG);
    let len = u64::try_from(canonical.len()).unwrap_or(u64::MAX);
    hasher.update(&len.to_le_bytes());
    hasher.update(canonical.as_bytes());
    Ok(hasher.finalize().to_hex().to_string())
}

#[test]
fn direct_canonical_serializer_matches_dom_for_maps_arrays_and_unicode() -> TestResult {
    use std::collections::HashMap;

    #[derive(serde::Serialize)]
    struct NestedPayload {
        z_str: &'static str,
        a_arr: Vec<serde_json::Value>,
        m_map: HashMap<&'static str, serde_json::Value>,
        n_null: Option<u32>,
    }

    let mut m_map = HashMap::new();
    m_map.insert(
        "zebra",
        json!({"b": [1, 2, true, null], "a": "line1\nline2\t\"quoted\"\\"}),
    );
    m_map.insert(
        "alpha",
        json!({"emoji": "日本語\u{0000}\u{001f}🦀", "neg": -42}),
    );
    let payload = NestedPayload {
        z_str: "escape \"quotes\", \\slash, \r\n, \u{0008}\u{000c}, café 日本語",
        a_arr: vec![json!({"y": 2, "x": 1}), json!([false, 0, "ok"])],
        m_map,
        n_null: None,
    };

    let direct = super::canonical_ser::to_canonical_json_bytes(&payload)?;
    let dom = canonicalize_json_value(&crate::to_json_value(&payload)?);
    assert_eq!(String::from_utf8(direct)?, dom);
    Ok(())
}

#[test]
fn compute_bundle_content_hash_matches_dom_canonicalizer_byte_for_byte() -> TestResult {
    let mut bundle = sample_bundle()?;
    assert_eq!(
        super::compute_bundle_content_hash(&bundle)?,
        legacy_dom_bundle_hash(&bundle)?
    );

    let fp = fingerprint_request(
        ProviderDialect::Anthropic,
        "test-chat-model",
        "System prompt with \"quotes\" and 日本語\n\tcontrols\u{0007}",
        &[(NodeRole::User, "check \u{001f} unicode 🦀")],
        "tools-hash-2",
        Some("prev-resp-9"),
    );
    bundle.exchanges.push(RecordedProviderExchange {
        exchange_index: 1,
        request_id: "req-unicode-\"1\"".to_owned(),
        dialect: ProviderDialect::Anthropic,
        model: "test-chat-model".to_owned(),
        request_fingerprint: fp,
        http_status: 500,
        response_headers: vec![("x-note".to_owned(), "a\\b\nc".to_owned())],
        frames: vec![RecordedWireFrame {
            index: 0,
            event: None,
            id: Some("id-0".to_owned()),
            data: "{\"z\":1,\"a\":\"日本語\\n\"}".to_owned(),
            is_plain_json: true,
        }],
        terminal: ExchangeTerminal::HttpError {
            status: 500,
            diagnostic_key: DiagnosticKey::ProviderRequestFailed,
            detail_code: Some("upstream_500".to_owned()),
            body: "err\t\"body\"".to_owned(),
        },
    });
    bundle.tool_executions.push(RecordedToolExecution {
        execution_index: 1,
        tool_name: "bash".to_owned(),
        call_id: "call_2".to_owned(),
        arguments_digest: digest_canonical_json(&json!({"cmd": "echo \"日本語\""})),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        outcome: RecordedToolOutcome::FailedOutput {
            summary: "failed".to_owned(),
            output_text: "stderr\r\n\u{000b}".to_owned(),
            duration_ms: 19,
            untrusted_source: None,
            untrusted_max_bytes: None,
            already_framed: true,
        },
    });
    let sealed = bundle.seal()?;
    assert_eq!(sealed.content_hash, legacy_dom_bundle_hash(&sealed)?);
    sealed.verify_integrity()?;
    Ok(())
}

#[test]
fn canonical_serializer_determinism_and_invalid_map_key_rejection() -> TestResult {
    use std::collections::BTreeMap;

    struct PairMap<'a, K, V>(&'a [(K, V)]);
    impl<K: serde::Serialize, V: serde::Serialize> serde::Serialize for PairMap<'_, K, V> {
        fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
            use serde::ser::SerializeMap;
            let mut map = serializer.serialize_map(Some(self.0.len()))?;
            for (k, v) in self.0 {
                map.serialize_entry(k, v)?;
            }
            map.end()
        }
    }

    // 1. Key permutation invariance across nested objects.
    let a = json!({
        "z": {"b": [1, 2], "a": {"y": true, "x": null}},
        "a": [{"k2": "v2", "k1": "v1"}],
        "m": 42
    });
    let b = json!({
        "m": 42,
        "a": [{"k1": "v1", "k2": "v2"}],
        "z": {"a": {"x": null, "y": true}, "b": [1, 2]}
    });
    let bytes_a = super::canonical_ser::to_canonical_json_bytes(&a)?;
    let bytes_b = super::canonical_ser::to_canonical_json_bytes(&b)?;
    assert_eq!(bytes_a, bytes_b);
    assert_eq!(digest_canonical_json(&a), digest_canonical_json(&b));

    // 2. Scalar non-string map keys (integers, bools) serialize deterministically in sorted key order.
    let mut int_map = BTreeMap::new();
    int_map.insert(10_u32, "ten");
    int_map.insert(2_u32, "two");
    let int_json = String::from_utf8(super::canonical_ser::to_canonical_json_bytes(&int_map)?)?;
    // Lexicographical order on stringified keys: "10" < "2".
    assert_eq!(int_json, r#"{"10":"ten","2":"two"}"#);

    let mut bool_map = BTreeMap::new();
    bool_map.insert(true, 1);
    bool_map.insert(false, 0);
    let bool_json = String::from_utf8(super::canonical_ser::to_canonical_json_bytes(&bool_map)?)?;
    assert_eq!(bool_json, r#"{"false":0,"true":1}"#);

    // 3. Invalid map keys (Option::None, Vec/seq, float) must fail closed.
    let none_key_map: Vec<(Option<&str>, i32)> = vec![(None, 1)];
    assert!(super::canonical_ser::to_canonical_json_bytes(&PairMap(&none_key_map)).is_err());

    let seq_key_map = vec![(vec![1_u8, 2], "bad")];
    assert!(super::canonical_ser::to_canonical_json_bytes(&PairMap(&seq_key_map)).is_err());

    let float_key_map = vec![(1.5_f64, "bad")];
    assert!(super::canonical_ser::to_canonical_json_bytes(&PairMap(&float_key_map)).is_err());

    Ok(())
}
