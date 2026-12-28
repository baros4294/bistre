#[cfg(not(debug_assertions))]
use std::time::Instant;

use serde_json::{Value, json};

use super::*;

fn mk_candidate(
    id: &str,
    bm25_lexical: f64,
    branch_relation: DagBranchRelation,
    tool_outcome: ToolOutcomeSignal,
    is_pinned: bool,
    created_at_ms: i64,
) -> HybridCandidate {
    HybridCandidate {
        id: id.to_owned(),
        source_kind: match branch_relation {
            DagBranchRelation::MemoryScoped(_) => HybridSourceKind::MemoryEntry,
            _ => HybridSourceKind::DagNode,
        },
        thread_id: "t-1".to_owned(),
        thread_title: "Main".to_owned(),
        workspace_id: "ws-1".to_owned(),
        role: Some(NodeRole::Assistant),
        memory_scope: match branch_relation {
            DagBranchRelation::MemoryScoped(s) => Some(s),
            _ => None,
        },
        memory_key: None,
        snippet: "snippet".to_owned(),
        created_at_ms,
        is_pinned,
        branch_relation,
        tool_outcome,
        bm25_lexical,
    }
}

#[test]
fn bm25_normalization_is_monotonic_and_bounded() {
    assert_eq!(normalize_fts5_bm25(0.0), 0.0);
    assert_eq!(normalize_fts5_bm25(5.0), 0.0);
    assert_eq!(normalize_fts5_bm25(f64::NAN), 0.0);
    assert_eq!(normalize_fts5_bm25(f64::INFINITY), 0.0);
    let weak = normalize_fts5_bm25(-0.5);
    let mid = normalize_fts5_bm25(-2.0);
    let strong = normalize_fts5_bm25(-10.0);
    assert!(weak > 0.0 && weak < mid && mid < strong && strong < 1.0);
}

#[test]
fn branch_ancestry_ranks_active_above_sibling_above_cross_thread() {
    let now = 1_700_000_000_000_i64;
    let ranked = rank_hybrid_candidates(
        vec![
            mk_candidate(
                "cross",
                0.6,
                DagBranchRelation::SameWorkspaceThread,
                ToolOutcomeSignal::NotTool,
                false,
                now,
            ),
            mk_candidate(
                "sibling",
                0.6,
                DagBranchRelation::SiblingBranch,
                ToolOutcomeSignal::NotTool,
                false,
                now,
            ),
            mk_candidate(
                "active",
                0.6,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                false,
                now,
            ),
        ],
        now,
        10,
    );
    let ids: Vec<&str> = ranked.iter().map(|h| h.id.as_str()).collect();
    assert_eq!(ids, vec!["active", "sibling", "cross"]);
}

#[test]
fn tool_outcome_ranks_success_above_neutral_above_masked_above_error() {
    let now = 1_700_000_000_000_i64;
    let ranked = rank_hybrid_candidates(
        vec![
            mk_candidate(
                "err",
                0.7,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::Error,
                false,
                now,
            ),
            mk_candidate(
                "masked",
                0.7,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::Masked,
                false,
                now,
            ),
            mk_candidate(
                "plain",
                0.7,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                false,
                now,
            ),
            mk_candidate(
                "ok",
                0.7,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::Success,
                false,
                now,
            ),
        ],
        now,
        10,
    );
    let ids: Vec<&str> = ranked.iter().map(|h| h.id.as_str()).collect();
    assert_eq!(ids, vec!["ok", "plain", "masked", "err"]);
}

#[test]
fn pinned_recency_and_deterministic_tie_breaking() {
    let now = 1_700_000_000_000_i64;
    let day = 86_400_000_i64;
    assert!((recency_decay(now, now) - 1.0).abs() < 1e-9);
    assert!((recency_decay(now - 14 * day, now) - 0.5).abs() < 1e-9);

    let ranked = rank_hybrid_candidates(
        vec![
            mk_candidate(
                "b-tie",
                0.5,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                false,
                now - day,
            ),
            mk_candidate(
                "a-tie",
                0.5,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                false,
                now - day,
            ),
            mk_candidate(
                "newer",
                0.5,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                false,
                now,
            ),
            mk_candidate(
                "pinned-old",
                0.5,
                DagBranchRelation::ActiveBranchAncestor,
                ToolOutcomeSignal::NotTool,
                true,
                now - 30 * day,
            ),
        ],
        now,
        10,
    );
    let ids: Vec<&str> = ranked.iter().map(|h| h.id.as_str()).collect();
    assert_eq!(ids, vec!["pinned-old", "newer", "a-tie", "b-tie"]);
}

#[test]
fn classify_tool_outcome_reads_explicit_metadata_and_masking() {
    assert_eq!(
        classify_tool_outcome(NodeRole::User, None, None, "hello", false),
        ToolOutcomeSignal::NotTool
    );
    assert_eq!(
        classify_tool_outcome(
            NodeRole::Tool,
            Some(r#"{"tool_result":{"name":"shell","is_error":true}}"#),
            None,
            "exit 1",
            false,
        ),
        ToolOutcomeSignal::Error
    );
    assert_eq!(
        classify_tool_outcome(
            NodeRole::Tool,
            Some(r#"{"tool_result":{"name":"shell","is_error":false}}"#),
            None,
            "ok",
            false,
        ),
        ToolOutcomeSignal::Success
    );
    assert_eq!(
        classify_tool_outcome(
            NodeRole::Tool,
            Some(r#"{"tool_result":{"name":"read","is_error":false}}"#),
            None,
            "[tool output masked; call history_open]",
            false,
        ),
        ToolOutcomeSignal::Masked
    );
    assert_eq!(
        classify_tool_outcome(NodeRole::Tool, None, None, "raw output", true),
        ToolOutcomeSignal::Masked
    );
}

fn reference_dom_extract_tool_is_error(
    provider_meta_json: Option<&str>,
    payload_json: Option<&str>,
) -> Option<bool> {
    if let Some(raw) = provider_meta_json
        && (raw.contains("\"is_error\"") || raw.contains("\\u"))
        && let Ok(v) = serde_json::from_str::<Value>(raw)
        && let Some(flag) = v.pointer("/tool_result/is_error").and_then(Value::as_bool)
    {
        return Some(flag);
    }
    if let Some(raw) = payload_json
        && (raw.contains("\"is_error\"") || raw.contains("\\u"))
        && let Ok(v) = serde_json::from_str::<Value>(raw)
        && let Some(flag) = v.get("is_error").and_then(Value::as_bool)
    {
        return Some(flag);
    }
    None
}

#[test]
fn extract_tool_is_error_matches_dom_across_edge_cases() {
    let cases: &[(Option<&str>, Option<&str>)] = &[
        (None, None),
        (Some(""), Some("")),
        (Some("{broken"), Some(r#"{"is_error":true}"#)),
        (Some("null"), Some(r#"{"is_error":false}"#)),
        (Some("[1,2]"), Some("{broken")),
        (Some(r#"{"is_error":true}"#), None),
        (Some(r#"{"is_error":true}"#), Some(r#"{"is_error":false}"#)),
        (
            Some(r#"{"tool_result":"not-an-object","is_error":true}"#),
            Some(r#"{"is_error":true}"#),
        ),
        (
            Some(r#"{"tool_result":{"is_error":"true"}}"#),
            Some(r#"{"is_error":false}"#),
        ),
        (
            Some(r#"{"tool_result":{"is_error":null}}"#),
            Some(r#"{"is_error":true}"#),
        ),
        (
            Some(r#"{"tool_result":{"is_error":false}}"#),
            Some(r#"{"is_error":true}"#),
        ),
        (
            Some(r#"{"tool_result":{"is_error":true}}"#),
            Some(r#"{"is_error":false}"#),
        ),
        (Some(r#"{"tool_result":{"\u0069s_error":true}}"#), None),
        (None, Some(r#"{"\u0069s_error":true}"#)),
        (None, Some(r#"{"is_error":"not-bool"}"#)),
        (None, Some(r#"{"is_error":null}"#)),
        (None, Some(r#"{"other":123}"#)),
    ];
    for &(meta, payload) in cases {
        assert_eq!(
            extract_tool_is_error(meta, payload),
            reference_dom_extract_tool_is_error(meta, payload),
            "mismatch for meta={meta:?} payload={payload:?}"
        );
    }
}

#[test]
fn zero_dom_extract_tool_is_error_matches_dom_and_beats_dom_on_large_payloads() {
    let bulky_meta = json!({
        "tool_result": {
            "call_id": "call-99",
            "name": "shell",
            "is_error": true,
            "stdout_preview": "line\n".repeat(16_384)
        },
        "reasoning_blocks": vec!["thought ".repeat(256); 64],
        "server_state": { "opaque": "z".repeat(65_536) }
    })
    .to_string();
    let bulky_payload = json!({
        "is_error": false,
        "items": vec!["entry ".repeat(128); 128],
        "body": "w".repeat(65_536)
    })
    .to_string();

    assert_eq!(
        extract_tool_is_error(Some(&bulky_meta), Some(&bulky_payload)),
        Some(true)
    );
    assert_eq!(
        extract_tool_is_error(None, Some(&bulky_payload)),
        Some(false)
    );

    #[cfg(not(debug_assertions))]
    {
        const ITERS: usize = 50;
        let t_dom = Instant::now();
        for _ in 0..ITERS {
            std::hint::black_box(reference_dom_extract_tool_is_error(
                Some(&bulky_meta),
                Some(&bulky_payload),
            ));
            std::hint::black_box(reference_dom_extract_tool_is_error(
                None,
                Some(&bulky_payload),
            ));
        }
        let dom_elapsed = t_dom.elapsed();

        let t_zero_dom = Instant::now();
        for _ in 0..ITERS {
            std::hint::black_box(extract_tool_is_error(
                Some(&bulky_meta),
                Some(&bulky_payload),
            ));
            std::hint::black_box(extract_tool_is_error(None, Some(&bulky_payload)));
        }
        let zero_dom_elapsed = t_zero_dom.elapsed();

        assert!(
            zero_dom_elapsed < dom_elapsed,
            "zero-DOM ({zero_dom_elapsed:?}) should beat Value DOM ({dom_elapsed:?})"
        );
    }
}

#[test]
fn memory_scope_kind_try_parse_fails_closed_and_preserves_wire_format()
-> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(
        MemoryScopeKind::try_parse("thread"),
        Some(MemoryScopeKind::Thread)
    );
    assert_eq!(
        MemoryScopeKind::try_parse("  workspace  "),
        Some(MemoryScopeKind::Workspace)
    );
    assert_eq!(
        MemoryScopeKind::try_parse("global"),
        Some(MemoryScopeKind::Global)
    );
    for invalid in ["", "   ", "project", "team", "Global", "THREAD", "user"] {
        assert_eq!(
            MemoryScopeKind::try_parse(invalid),
            None,
            "try_parse must fail closed on {invalid:?}"
        );
    }
    assert_eq!(MemoryScopeKind::parse("project"), MemoryScopeKind::Global);

    let entry = crate::MemoryEntryRecord {
        id: "m-1".to_owned(),
        scope: MemoryScopeKind::Workspace,
        scope_id: "ws-1".to_owned(),
        key: "k".to_owned(),
        content: "v".to_owned(),
        source_thread_id: None,
        pinned: true,
        updated_at_ms: 42,
    };
    let encoded = serde_json::to_string(&entry)?;
    assert!(encoded.contains(r#""scope":"workspace""#));
    let decoded: crate::MemoryEntryRecord = serde_json::from_str(&encoded)?;
    assert_eq!(decoded, entry);
    Ok(())
}
