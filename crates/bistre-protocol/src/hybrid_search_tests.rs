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
