use super::*;

fn sibling(id: &str, model: &str, content: &str, turns: u32) -> BranchSiblingInput {
    BranchSiblingInput {
        id: id.to_owned(),
        role: "assistant".to_owned(),
        model_id: model.to_owned(),
        content: content.to_owned(),
        created_at_ms: 1_700_000_001_000,
        descendant_count: turns,
        input_tokens: 100,
        output_tokens: 50,
    }
}

#[test]
fn projects_default_compare_index_and_ordered_diff_rows() {
    let req = BranchCompareRequest {
        parent_key: "u1".to_owned(),
        active_index: 1,
        compare_index: None,
        siblings: vec![
            sibling("a1", "test-model-a", "Line one\nLine two\n", 2),
            sibling("a2", "test-model-b", "Line one\nLine three\nLine four\n", 4),
        ],
    };
    let frame = project_branch_compare(&req);
    assert_eq!(frame.schema_version, BRANCH_COMPARE_SCHEMA_VERSION);
    assert_eq!(frame.active_index, 1);
    assert_eq!(frame.compare_index, 0);
    assert_eq!(frame.siblings.len(), 2);
    assert_eq!(
        frame.siblings.first().map(|s| s.created_at_ms),
        Some(1_700_000_001_000)
    );
    assert_eq!(frame.unchanged_lines, 1);
    assert_eq!(frame.added_lines, 1);
    assert_eq!(frame.removed_lines, 2);
    assert_eq!(frame.word_delta, -2);
    assert_eq!(
        frame.diff_rows,
        vec![
            BranchDiffRow {
                kind: BranchDiffRowKind::Unchanged,
                text: "Line one".to_owned(),
            },
            BranchDiffRow {
                kind: BranchDiffRowKind::Removed,
                text: "Line three".to_owned(),
            },
            BranchDiffRow {
                kind: BranchDiffRowKind::Removed,
                text: "Line four".to_owned(),
            },
            BranchDiffRow {
                kind: BranchDiffRowKind::Added,
                text: "Line two".to_owned(),
            },
        ]
    );
}

#[test]
fn ordered_diff_detects_reordered_lines_and_matches_counts_one_to_one() {
    let req = BranchCompareRequest {
        parent_key: "u-order".to_owned(),
        active_index: 0,
        compare_index: Some(1),
        siblings: vec![
            sibling("o1", "m1", "Alpha\nBeta\nGamma\n", 1),
            sibling("o2", "m2", "Gamma\nAlpha\nBeta\n", 1),
        ],
    };
    let frame = project_branch_compare(&req);
    let added = frame
        .diff_rows
        .iter()
        .filter(|r| r.kind == BranchDiffRowKind::Added)
        .count();
    let removed = frame
        .diff_rows
        .iter()
        .filter(|r| r.kind == BranchDiffRowKind::Removed)
        .count();
    let unchanged = frame
        .diff_rows
        .iter()
        .filter(|r| r.kind == BranchDiffRowKind::Unchanged)
        .count();
    assert_eq!(frame.added_lines, added);
    assert_eq!(frame.removed_lines, removed);
    assert_eq!(frame.unchanged_lines, unchanged);
    assert_eq!(frame.added_lines, 1);
    assert_eq!(frame.removed_lines, 1);
    assert_eq!(frame.unchanged_lines, 2);
}

#[test]
fn respects_explicit_compare_index_and_truncates_unicode_preview() {
    let long_arabic = "مرحبا بالعالم ".repeat(20);
    let req = BranchCompareRequest {
        parent_key: "u2".to_owned(),
        active_index: 0,
        compare_index: Some(2),
        siblings: vec![
            sibling("b1", "m1", "Short", 1),
            sibling("b2", "m2", "Middle", 2),
            sibling("b3", "m3", &long_arabic, 3),
        ],
    };
    let frame = project_branch_compare(&req);
    assert_eq!(frame.active_index, 0);
    assert_eq!(frame.compare_index, 2);
    let third = frame.siblings.get(2);
    assert!(third.is_some_and(|s| s.is_compared && s.preview.ends_with('…')));
}

#[test]
fn supports_more_than_64_siblings_within_bounded_cap() {
    let siblings = (0..80)
        .map(|i| sibling(&format!("s{i}"), "test-model", &format!("Branch {i}"), 1))
        .collect();
    let req = BranchCompareRequest {
        parent_key: "u-many".to_owned(),
        active_index: 79,
        compare_index: Some(12),
        siblings,
    };
    let frame = project_branch_compare(&req);
    assert_eq!(frame.siblings.len(), 80);
    assert_eq!(frame.active_index, 79);
    assert_eq!(frame.compare_index, 12);
}
