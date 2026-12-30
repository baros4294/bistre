//! Unit tests for deterministic DAG branch folding, budget enforcement, lossless replay,
//! idempotency, and atomic tool-pair preservation.

use std::sync::Arc;

use serde_json::json;

use crate::NodeRole;

use super::fold::{
    FoldBranchRequest, FoldBudget, FoldOutcome, FoldPlan, build_branch_fold_node,
    default_dag_node_tokens, deterministic_fold_summary, fold_and_project_branch_in_dag,
    fold_branch_in_dag, partition_dag_turn_groups, plan_branch_fold,
};
use super::replay::{project_folded_context, unfold_branch, unfold_branch_until};
use super::{DagNode, InMemoryDag, NodeId, NodeKind, NodePayload};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn append_msg(
    dag: &mut InMemoryDag,
    thread_id: &str,
    parent: Option<NodeId>,
    role: NodeRole,
    content: &str,
    meta_and_ts: (Option<String>, i64),
) -> Result<NodeId, Box<dyn std::error::Error>> {
    let (meta, ts) = meta_and_ts;
    let parents = parent.into_iter().collect();
    let payload = NodePayload::Message {
        role,
        content: content.to_owned(),
        provider_meta_json: meta,
        sub_run_id: None,
        legacy_node_id: None,
    };
    let node = DagNode::new(thread_id.to_owned(), parents, payload, ts)?;
    let id = node.id;
    dag.insert(node)?;
    Ok(id)
}

fn seed_linear_chat(
    count: usize,
    body_repeat: usize,
) -> Result<(InMemoryDag, Vec<NodeId>), Box<dyn std::error::Error>> {
    let mut dag = InMemoryDag::new();
    let mut ids = Vec::with_capacity(count);
    let mut parent = None;
    for i in 0..count {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let body = format!("turn-{i}: {}", "payload ".repeat(body_repeat));
        let ts = i64::try_from(i).unwrap_or(0);
        let id = append_msg(&mut dag, "t-fold", parent, role, &body, (None, ts))?;
        parent = Some(id);
        ids.push(id);
    }
    Ok((dag, ids))
}

#[test]
fn deterministic_budget_produces_identical_folds() -> TestResult {
    let (mut dag_a, ids_a) = seed_linear_chat(12, 24)?;
    let (mut dag_b, ids_b) = seed_linear_chat(12, 24)?;
    let head_a = ids_a.last().ok_or("head_a")?;
    let head_b = ids_b.last().ok_or("head_b")?;
    let budget = FoldBudget::with_recent(320, 140, 2);

    let req_a = FoldBranchRequest {
        thread_id: "t-fold",
        head_id: head_a,
        budget,
        pinned_start: None,
        ref_name: Some("main"),
        created_at_ms: 100,
    };
    let req_b = FoldBranchRequest {
        thread_id: "t-fold",
        head_id: head_b,
        budget,
        pinned_start: None,
        ref_name: Some("main"),
        created_at_ms: 100,
    };
    let out_a = fold_branch_in_dag(
        &mut dag_a,
        &req_a,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let out_b = fold_branch_in_dag(
        &mut dag_b,
        &req_b,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;

    assert_eq!(out_a, out_b);
    let FoldOutcome::Folded {
        fold_node_id,
        new_head_id,
        projected_tokens,
        ..
    } = out_a
    else {
        return Err("expected folded outcome".into());
    };
    let fold_node = dag_a.get(&fold_node_id).ok_or("missing fold node")?;
    assert!(projected_tokens <= budget.max_context_tokens);
    assert_eq!(fold_node.kind, NodeKind::BranchFold);
    let projected = project_folded_context(&dag_a, &new_head_id)?;
    assert_eq!(
        projected.first().map(|n| n.kind),
        Some(NodeKind::BranchFold)
    );
    assert!(projected.len() >= 3);
    Ok(())
}

#[test]
fn lossless_replay_unfolds_nested_pinned_branches() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(10, 20)?;
    let pin = *ids.first().ok_or("pin")?;
    let head1 = *ids.last().ok_or("head1")?;
    let budget = FoldBudget::with_recent(260, 110, 2);

    let out1 = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head1,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 50,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id: f1_id,
        new_head_id: mut cursor,
        ..
    } = out1
    else {
        return Err("expected first fold".into());
    };
    let f1 = dag.get(&f1_id).ok_or("missing f1")?;
    assert_eq!(f1.parents.first(), Some(&pin));
    assert_eq!(f1.parents.len(), 2);

    for i in 10..16 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let body = format!("turn-{i}: {}", "payload ".repeat(20));
        cursor = append_msg(
            &mut dag,
            "t-fold",
            Some(cursor),
            role,
            &body,
            (None, i64::from(i)),
        )?;
    }

    let out2 = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &cursor,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 90,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        new_head_id: head2,
        projected_tokens,
        ..
    } = out2
    else {
        return Err("expected second fold".into());
    };
    assert!(projected_tokens <= budget.max_context_tokens);

    let unfolded = unfold_branch(&dag, &head2)?;
    assert_eq!(unfolded.len(), 16);
    for (idx, node) in unfolded.iter().enumerate() {
        let NodePayload::Message { content, .. } = node.payload.as_ref() else {
            return Err("expected message payload".into());
        };
        assert!(content.starts_with(&format!("turn-{idx}:")));
    }
    Ok(())
}

#[test]
fn repeated_folding_is_idempotent_bounded_growth() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(10, 20)?;
    let head = *ids.last().ok_or("head")?;
    let budget = FoldBudget::with_recent(280, 120, 2);

    let first = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head,
            budget,
            pinned_start: None,
            ref_name: Some("main"),
            created_at_ms: 100,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded { new_head_id, .. } = first else {
        return Err("expected fold".into());
    };
    let dag_size_after_first = dag.len();

    let second = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &new_head_id,
            budget,
            pinned_start: None,
            ref_name: Some("main"),
            created_at_ms: 200,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    assert!(matches!(second, FoldOutcome::Unchanged { .. }));
    assert_eq!(dag.len(), dag_size_after_first);

    // Even under a tighter forced budget, a lone BranchFold before protected recent turns is not re-folded.
    let tight = FoldBudget::with_recent(0, 120, 2);
    let active = project_folded_context(&dag, &new_head_id)?;
    let plan = plan_branch_fold(&active, &tight, None, default_dag_node_tokens);
    assert!(plan.is_none());
    Ok(())
}

#[test]
fn fold_preserves_atomic_assistant_tool_pairs() -> TestResult {
    let mut dag = InMemoryDag::new();
    let u0 = append_msg(
        &mut dag,
        "t-tool",
        None,
        NodeRole::User,
        &"alpha ".repeat(40),
        (None, 1),
    )?;
    let a0 = append_msg(
        &mut dag,
        "t-tool",
        Some(u0),
        NodeRole::Assistant,
        &"beta ".repeat(40),
        (None, 2),
    )?;
    let u1 = append_msg(
        &mut dag,
        "t-tool",
        Some(a0),
        NodeRole::User,
        "Run tool",
        (None, 3),
    )?;
    let call_meta = json!({
        "tool_calls": [{ "call_id": "c1", "name": "read", "arguments_json": "{}" }]
    })
    .to_string();
    let a1 = append_msg(
        &mut dag,
        "t-tool",
        Some(u1),
        NodeRole::Assistant,
        "",
        (Some(call_meta), 4),
    )?;
    let result_meta = json!({
        "tool_result": { "call_id": "c1", "name": "read", "is_error": false }
    })
    .to_string();
    let t1 = append_msg(
        &mut dag,
        "t-tool",
        Some(a1),
        NodeRole::Tool,
        "file contents",
        (Some(result_meta), 5),
    )?;

    let active = project_folded_context(&dag, &t1)?;
    let budget = FoldBudget::with_recent(120, 40, 1);
    let plan = plan_branch_fold(&active, &budget, None, default_dag_node_tokens)
        .ok_or("expected fold plan")?;
    assert!(plan.kept_node_ids.contains(&a1));
    assert!(plan.kept_node_ids.contains(&t1));
    assert!(!plan.folded_node_ids.contains(&a1));
    Ok(())
}

#[test]
fn dag_node_to_record_uses_canonical_node_id() -> TestResult {
    let payload = NodePayload::Message {
        role: NodeRole::User,
        content: "hello".to_owned(),
        provider_meta_json: None,
        sub_run_id: None,
        legacy_node_id: Some("legacy-uuid-discarded".to_owned()),
    };
    let node = DagNode::new("t1".to_owned(), Vec::new(), payload, 10)?;
    let rec = super::replay::dag_node_to_record(&node, None).ok_or("expected record")?;
    assert_eq!(rec.id, node.id.to_hex().as_str());
    assert_eq!(rec.role, NodeRole::User);
    assert_eq!(rec.content, "hello");

    let fold = DagNode::new(
        "t1".to_owned(),
        vec![node.id],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: node.id,
            folded_count: 1,
        },
        20,
    )?;
    let fold_rec = super::replay::dag_node_to_record(&fold, None).ok_or("expected fold record")?;
    assert_eq!(fold_rec.id, fold.id.to_hex().as_str());
    assert_eq!(fold_rec.role, NodeRole::System);
    assert!(
        fold_rec
            .provider_meta_json
            .as_deref()
            .is_some_and(|m| m.contains("\"branch_fold\":true"))
    );
    Ok(())
}

#[test]
fn late_pinned_start_excludes_pre_pin_budget() -> TestResult {
    let (dag, ids) = seed_linear_chat(12, 30)?;
    let head = ids.last().ok_or("head")?;
    let active = project_folded_context(&dag, head)?;
    let pin = ids.get(6).ok_or("pin")?;

    // [6..12) fits comfortably inside 500 tokens even though [0..12) exceeds 750 tokens.
    let generous = FoldBudget::with_recent(500, 180, 2);
    assert!(plan_branch_fold(&active, &generous, Some(pin), default_dag_node_tokens).is_none());

    // When [6..12) exceeds budget, [0..6) must not saturate tail_cap to 0.
    let tight = FoldBudget::with_recent(260, 140, 2);
    let plan = plan_branch_fold(&active, &tight, Some(pin), default_dag_node_tokens)
        .ok_or("expected fold plan")?;
    assert!(plan.kept_node_ids.len() >= 2);
    assert_eq!(plan.fold_ancestor.as_ref(), Some(pin));
    Ok(())
}

#[test]
fn streaming_fold_summary_respects_bounds_and_utf8() -> TestResult {
    let n1 = DagNode::new(
        "t1".to_owned(),
        vec![],
        NodePayload::Message {
            role: NodeRole::User,
            content: "  日本語テスト café résumé 🚀🔥  ".to_owned(),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        1,
    )?;
    let n2 = DagNode::new(
        "t1".to_owned(),
        vec![n1.id],
        NodePayload::Message {
            role: NodeRole::Assistant,
            content: "second turn with extra content ".repeat(10),
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        },
        2,
    )?;
    let refs = [&n1, &n2];
    let capped = deterministic_fold_summary(&refs, 40);
    assert_eq!(capped.chars().count(), 40);
    assert!(capped.ends_with("..."));
    assert!(capped.starts_with("[Folded 2 nodes]\nuser: "));
    assert_eq!(deterministic_fold_summary(&refs, 0), "");
    assert_eq!(deterministic_fold_summary(&refs, 3), "[Fo");
    let full = deterministic_fold_summary(&refs, 500);
    assert!(full.contains("日本語テスト café résumé 🚀🔥"));
    assert!(full.chars().count() <= 500);
    Ok(())
}

#[test]
fn unfold_branch_until_stops_at_preserved_fold_ancestor() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(10, 20)?;
    let pin = *ids.get(2).ok_or("pin")?;
    let head = *ids.last().ok_or("head")?;
    let budget = FoldBudget::with_recent(260, 110, 2);

    let out = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 50,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded { fold_node_id, .. } = out else {
        return Err("expected fold".into());
    };
    let fold_node = dag.get(&fold_node_id).ok_or("missing fold node")?;
    let NodePayload::BranchFold {
        folded_branch_head,
        folded_count,
        ..
    } = *fold_node.payload
    else {
        return Err("expected branch fold payload".into());
    };
    let fold_ancestor = fold_node
        .parents
        .first()
        .filter(|p| *p != &folded_branch_head);
    assert_eq!(fold_ancestor, Some(&pin));

    let bounded = unfold_branch_until(&dag, &folded_branch_head, fold_ancestor)?;
    let expected_end = 3 + usize::try_from(folded_count)?;
    let bounded_ids: Vec<NodeId> = bounded.iter().map(|n| n.id).collect();
    assert_eq!(Some(bounded_ids.as_slice()), ids.get(3..expected_end));

    // Unbounded unfold_branch_until(None) preserves full-branch replay back to the root.
    let full = unfold_branch_until(&dag, &folded_branch_head, None)?;
    let full_ids: Vec<NodeId> = full.iter().map(|n| n.id).collect();
    assert_eq!(Some(full_ids.as_slice()), ids.get(..expected_end));
    Ok(())
}

#[test]
fn unfold_branch_until_expands_nested_folds_and_stops_at_outer_ancestor() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(10, 20)?;
    let pin = *ids.get(1).ok_or("pin")?;
    let head1 = *ids.last().ok_or("head1")?;
    let budget = FoldBudget::with_recent(260, 110, 2);

    let out1 = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head1,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 50,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        new_head_id: mut cursor,
        ..
    } = out1
    else {
        return Err("expected first fold".into());
    };

    for i in 10..16 {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let body = format!("turn-{i}: {}", "payload ".repeat(20));
        cursor = append_msg(
            &mut dag,
            "t-fold",
            Some(cursor),
            role,
            &body,
            (None, i64::from(i)),
        )?;
    }

    let out2 = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &cursor,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 90,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id: outer_fold_id,
        ..
    } = out2
    else {
        return Err("expected second fold".into());
    };
    let outer_fold = dag.get(&outer_fold_id).ok_or("missing outer fold")?;
    let NodePayload::BranchFold {
        folded_branch_head,
        folded_count,
        ..
    } = *outer_fold.payload
    else {
        return Err("expected outer branch fold payload".into());
    };
    let outer_ancestor = outer_fold
        .parents
        .first()
        .filter(|p| *p != &folded_branch_head);
    assert_eq!(outer_ancestor, Some(&pin));

    let bounded = unfold_branch_until(&dag, &folded_branch_head, outer_ancestor)?;
    assert_eq!(bounded.len(), usize::try_from(folded_count)?);
    for (offset, node) in bounded.iter().enumerate() {
        let NodePayload::Message { content, .. } = node.payload.as_ref() else {
            return Err("expected message payload".into());
        };
        let expected_turn = offset + 2;
        assert!(content.starts_with(&format!("turn-{expected_turn}:")));
    }
    Ok(())
}

#[test]
fn fold_spill_overflow_and_thread_mismatch_invariants() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(140, 4)?;
    let head = *ids.last().ok_or("head")?;
    let budget = FoldBudget::with_recent(600, 320, 20);

    let wrong_thread = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "other-thread",
            head_id: &head,
            budget,
            pinned_start: None,
            ref_name: Some("main"),
            created_at_ms: 200,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    );
    assert_eq!(
        wrong_thread.err().map(|e| e.key),
        Some(crate::DiagnosticKey::StorageParentThreadMismatch)
    );

    let out = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head,
            budget,
            pinned_start: None,
            ref_name: Some("main"),
            created_at_ms: 200,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id,
        new_head_id,
        reanchored_tail_ids,
        ..
    } = out
    else {
        return Err("expected folded outcome".into());
    };
    assert!(reanchored_tail_ids.len() > 16);
    dag.get(&fold_node_id)
        .ok_or("missing fold node")?
        .verify_id()?;
    for (old_id, new_id) in &reanchored_tail_ids {
        assert_ne!(old_id, new_id);
        assert!(dag.get(old_id).is_some());
        dag.get(new_id)
            .ok_or("missing reanchored tail node")?
            .verify_id()?;
    }
    assert_eq!(unfold_branch(&dag, &new_head_id)?.len(), 140);
    Ok(())
}

#[test]
fn fused_fold_and_project_shares_tail_payloads_and_matches_replay() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(14, 24)?;
    let pin = *ids.first().ok_or("pin")?;
    let head = *ids.last().ok_or("head")?;
    let budget = FoldBudget::with_recent(320, 140, 2);

    let proj = fold_and_project_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head,
            budget,
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 100,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id,
        new_head_id,
        reanchored_tail_ids,
        ..
    } = proj.outcome
    else {
        return Err("expected folded outcome".into());
    };
    assert_ne!(reanchored_tail_ids.len(), 0);

    // Re-anchored tail nodes must share the exact Arc<NodePayload> allocation (zero deep clones)
    // and reuse the fold node's Arc<str> thread_id without allocating.
    let fold_node = dag.get(&fold_node_id).ok_or("missing fold node")?;
    for (old_id, new_id) in &reanchored_tail_ids {
        let old_node = dag.get(old_id).ok_or("missing old tail node")?;
        let new_node = dag.get(new_id).ok_or("missing new tail node")?;
        assert!(Arc::ptr_eq(&old_node.payload, &new_node.payload));
        assert!(Arc::ptr_eq(&fold_node.thread_id, &new_node.thread_id));
        new_node.verify_id()?;
    }

    // Fused projected_slots must match project_folded_context node-for-node.
    let mut fused_nodes = Vec::new();
    proj.projected_slots.project_into(&dag, &mut fused_nodes);
    let replayed = project_folded_context(&dag, &new_head_id)?;
    assert_eq!(fused_nodes.len(), replayed.len());
    for (a, b) in fused_nodes.iter().zip(replayed.iter()) {
        assert_eq!(a.id, b.id);
    }
    Ok(())
}

#[test]
fn preformatted_summary_batch_matches_reference_deterministically() -> TestResult {
    fn ref_summary(nodes: &[&DagNode], cap: usize) -> String {
        deterministic_fold_summary(nodes, cap)
    }
    fn ref_tokens(node: &DagNode) -> u64 {
        default_dag_node_tokens(node)
    }
    let mut dag_fast = InMemoryDag::new();
    let mut dag_ref = InMemoryDag::new();
    let mut parent_fast = None;
    let mut parent_ref = None;
    for i in 0..80_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let content = match i % 7 {
            0 => format!(
                "  Leading and trailing spaces #{i:03} {}   ",
                "data ".repeat(16)
            ),
            1 => format!(
                "Quotes \"and\" \\backslashes\\ #{i:03} {}",
                "word ".repeat(16)
            ),
            2 => format!("Embedded\nnewline #{i:03} {}", "line ".repeat(16)),
            3 => format!("UTF8 日本語テスト #{i:03} {}", "データ ".repeat(12)),
            4 => format!("short #{i:03}"),
            _ => format!("Clean ASCII payload #{i:03} {}", "data ".repeat(20)),
        };
        let payload = NodePayload::Message {
            role,
            content,
            provider_meta_json: None,
            sub_run_id: None,
            legacy_node_id: None,
        };
        let node_fast = DagNode::new(
            "t-parity".to_owned(),
            parent_fast.into_iter().collect(),
            payload.clone(),
            i64::try_from(i).unwrap_or(0),
        )?;
        let node_ref = DagNode::new(
            "t-parity".to_owned(),
            parent_ref.into_iter().collect(),
            payload,
            i64::try_from(i).unwrap_or(0),
        )?;
        parent_fast = Some(node_fast.id);
        parent_ref = Some(node_ref.id);
        dag_fast.insert(node_fast)?;
        dag_ref.insert(node_ref)?;
    }
    let head_fast = parent_fast.ok_or("head_fast")?;
    let head_ref = parent_ref.ok_or("head_ref")?;
    assert_eq!(head_fast, head_ref);

    let budget = FoldBudget::with_recent(512, 160, 2);
    let req_fast = FoldBranchRequest {
        thread_id: "t-parity",
        head_id: &head_fast,
        budget,
        pinned_start: None,
        ref_name: Some("main"),
        created_at_ms: 900,
    };
    let req_ref = FoldBranchRequest {
        thread_id: "t-parity",
        head_id: &head_ref,
        budget,
        pinned_start: None,
        ref_name: Some("main"),
        created_at_ms: 900,
    };
    let out_fast = fold_and_project_branch_in_dag(
        &mut dag_fast,
        &req_fast,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let out_ref = fold_and_project_branch_in_dag(&mut dag_ref, &req_ref, ref_summary, ref_tokens)?;
    assert_eq!(out_fast.outcome, out_ref.outcome);
    if let FoldOutcome::Folded { fold_node_id, .. } = out_fast.outcome {
        let fast_fold = dag_fast.get(&fold_node_id).ok_or("missing fast fold")?;
        let ref_fold = dag_ref.get(&fold_node_id).ok_or("missing ref fold")?;
        fast_fold.verify_id()?;
        assert_eq!(fast_fold.payload, ref_fold.payload);
    } else {
        return Err("expected folded outcome".into());
    }
    Ok(())
}

#[test]
fn absent_pinned_start_and_pinned_tool_tail_handle_boundaries() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(4, 12)?;
    let head = *ids.last().ok_or("missing head")?;
    let missing_pin = NodeId::from_hash(blake3::hash(b"missing-pin"));
    let budget = FoldBudget::with_recent(1, 20, 1);

    let out_missing = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head,
            budget,
            pinned_start: Some(&missing_pin),
            ref_name: None,
            created_at_ms: 500,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    assert!(matches!(out_missing, FoldOutcome::Folded { .. }));

    // Pinned assistant turn whose trailing tool results reach the branch head leaves nothing foldable.
    let mut tool_dag = InMemoryDag::new();
    let u0 = append_msg(&mut tool_dag, "t2", None, NodeRole::User, "go", (None, 1))?;
    let a1 = append_msg(
        &mut tool_dag,
        "t2",
        Some(u0),
        NodeRole::Assistant,
        "calling tool",
        (Some(json!({"tool_calls":[{"id":"c1"}]}).to_string()), 2),
    )?;
    let t2 = append_msg(
        &mut tool_dag,
        "t2",
        Some(a1),
        NodeRole::Tool,
        "tool output",
        (None, 3),
    )?;
    let out_tail = fold_branch_in_dag(
        &mut tool_dag,
        &FoldBranchRequest {
            thread_id: "t2",
            head_id: &t2,
            budget: FoldBudget::with_recent(1, 1, 1),
            pinned_start: Some(&a1),
            ref_name: None,
            created_at_ms: 10,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    assert!(matches!(
        out_tail,
        FoldOutcome::Unchanged { head_id, .. } if head_id == t2
    ));
    Ok(())
}

#[test]
fn build_fold_node_deduplicates_identical_ancestor_and_head_and_groups_orphan_tools() -> TestResult
{
    let head = NodeId::from_hash(blake3::hash(b"dedup-head"));
    let plan = FoldPlan {
        fold_ancestor: Some(head),
        folded_branch_head: head,
        folded_node_ids: vec![head],
        kept_node_ids: Vec::new(),
        folded_count: 1,
    };
    let node = build_branch_fold_node("t1".to_owned(), &plan, "summary".to_owned(), 42)?;
    assert_eq!(node.parents.as_slice(), &[head]);

    let mut dag = InMemoryDag::new();
    let t0 = append_msg(&mut dag, "t1", None, NodeRole::Tool, "orphan-0", (None, 1))?;
    let t1 = append_msg(
        &mut dag,
        "t1",
        Some(t0),
        NodeRole::Tool,
        "orphan-1",
        (None, 2),
    )?;
    let u2 = append_msg(&mut dag, "t1", Some(t1), NodeRole::User, "hello", (None, 3))?;
    let active = project_folded_context(&dag, &u2)?;
    assert_eq!(partition_dag_turn_groups(&active), vec![(0, 2), (2, 3)]);
    Ok(())
}

fn unfold_contents(
    dag: &InMemoryDag,
    head: &NodeId,
) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    Ok(unfold_branch(dag, head)?
        .into_iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.clone()),
            _ => None,
        })
        .collect())
}

#[test]
fn pin_fold_unpin_fold_absorbs_prior_fold_and_unfolds_losslessly() -> TestResult {
    let (mut dag, ids) = seed_linear_chat(8, 8)?;
    let head0 = *ids.last().ok_or("head0")?;
    let pin = *ids.get(1).ok_or("pin")?;
    let expected = unfold_contents(&dag, &head0)?;

    let first = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head0,
            budget: FoldBudget::with_recent(0, 1, 2),
            pinned_start: Some(&pin),
            ref_name: Some("main"),
            created_at_ms: 100,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id: fold1_id,
        new_head_id: head1,
        ..
    } = first
    else {
        return Err("expected first fold".into());
    };

    // Unpin and request a large tail (min_recent_groups = 4) that would otherwise keep fold1.
    let active1 = project_folded_context(&dag, &head1)?;
    let plan2 = plan_branch_fold(
        &active1,
        &FoldBudget::with_recent(0, 1, 4),
        None,
        default_dag_node_tokens,
    )
    .ok_or("expected second fold plan")?;
    assert!(plan2.folded_node_ids.contains(&fold1_id));
    assert!(
        plan2
            .kept_node_ids
            .iter()
            .all(|id| dag.get(id).is_some_and(|n| n.kind != NodeKind::BranchFold))
    );
    assert_eq!(plan2.folded_count, 6);

    let second = fold_and_project_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t-fold",
            head_id: &head1,
            budget: FoldBudget::with_recent(0, 1, 4),
            pinned_start: None,
            ref_name: Some("main"),
            created_at_ms: 200,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    let FoldOutcome::Folded {
        fold_node_id: fold2_id,
        new_head_id: head2,
        ..
    } = second.outcome
    else {
        return Err("expected second fold".into());
    };
    let fold2 = dag.get(&fold2_id).ok_or("missing fold2")?;
    match fold2.payload.as_ref() {
        NodePayload::BranchFold { folded_count, .. } => assert_eq!(*folded_count, 6),
        other => return Err(format!("expected BranchFold, got {other:?}").into()),
    }
    let projected2 = project_folded_context(&dag, &head2)?;
    assert_eq!(
        projected2
            .iter()
            .filter(|n| n.kind == NodeKind::BranchFold)
            .count(),
        1
    );
    assert_eq!(unfold_contents(&dag, &head2)?, expected);
    Ok(())
}

#[test]
fn fold_at_final_index_is_unfoldable_and_single_fold_stays_idempotent() -> TestResult {
    let mut dag = InMemoryDag::new();
    let m0 = append_msg(&mut dag, "t1", None, NodeRole::User, "m0", (None, 1))?;
    let m1 = append_msg(
        &mut dag,
        "t1",
        Some(m0),
        NodeRole::Assistant,
        "m1",
        (None, 2),
    )?;
    let f1 = DagNode::new(
        "t1".to_owned(),
        vec![m0, m1],
        NodePayload::BranchFold {
            summary: "[Folded 1]".to_owned(),
            folded_branch_head: m1,
            folded_count: 1,
        },
        3,
    )?;
    let f1_id = f1.id;
    dag.insert(f1)?;

    // Last BranchFold at final foldable index must be Unfoldable on both paths.
    let active_end = project_folded_context(&dag, &f1_id)?;
    assert!(
        plan_branch_fold(
            &active_end,
            &FoldBudget::with_recent(0, 1, 1),
            None,
            default_dag_node_tokens,
        )
        .is_none()
    );
    let out_end = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t1",
            head_id: &f1_id,
            budget: FoldBudget::with_recent(0, 1, 1),
            pinned_start: None,
            ref_name: None,
            created_at_ms: 4,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    assert!(matches!(out_end, FoldOutcome::Unchanged { head_id, .. } if head_id == f1_id));

    // Root BranchFold followed by two kept turns stays idempotent (single_existing_fold).
    let f_root = DagNode::new(
        "t1".to_owned(),
        vec![m1],
        NodePayload::BranchFold {
            summary: "[Folded 2]".to_owned(),
            folded_branch_head: m1,
            folded_count: 2,
        },
        5,
    )?;
    let f_root_id = f_root.id;
    dag.insert(f_root)?;
    let m2 = append_msg(
        &mut dag,
        "t1",
        Some(f_root_id),
        NodeRole::User,
        "m2",
        (None, 6),
    )?;
    let m3 = append_msg(
        &mut dag,
        "t1",
        Some(m2),
        NodeRole::Assistant,
        "m3",
        (None, 7),
    )?;
    let active_idem = project_folded_context(&dag, &m3)?;
    assert!(
        plan_branch_fold(
            &active_idem,
            &FoldBudget::with_recent(0, 1, 2),
            None,
            default_dag_node_tokens,
        )
        .is_none()
    );
    let out_idem = fold_branch_in_dag(
        &mut dag,
        &FoldBranchRequest {
            thread_id: "t1",
            head_id: &m3,
            budget: FoldBudget::with_recent(0, 1, 2),
            pinned_start: None,
            ref_name: None,
            created_at_ms: 8,
        },
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?;
    assert!(matches!(out_idem, FoldOutcome::Unchanged { head_id, .. } if head_id == m3));
    Ok(())
}

#[test]
fn reanchor_kept_slot_rejects_branch_fold_fail_closed() -> TestResult {
    let mut dag = InMemoryDag::new();
    let m0 = append_msg(&mut dag, "t1", None, NodeRole::User, "m0", (None, 1))?;
    let m1 = append_msg(
        &mut dag,
        "t1",
        Some(m0),
        NodeRole::Assistant,
        "m1",
        (None, 2),
    )?;
    let fold = DagNode::new(
        "t1".to_owned(),
        vec![m1],
        NodePayload::BranchFold {
            summary: "[Folded 2]".to_owned(),
            folded_branch_head: m1,
            folded_count: 2,
        },
        3,
    )?;
    let fold_id = fold.id;
    dag.insert(fold)?;

    let fold_slot = dag.get_slot_index(&fold_id).ok_or("missing fold slot")?;
    let parent_slot = dag.get_slot_index(&m0).ok_or("missing parent slot")?;
    let thread_id: Arc<str> = Arc::from("t1");
    let mut buf = Vec::new();
    let mut cached_kind = None;
    let err = dag
        .reanchor_kept_slot(
            fold_slot,
            parent_slot,
            m0,
            &thread_id,
            &mut buf,
            0,
            &mut cached_kind,
        )
        .err()
        .ok_or("expected reanchor_kept_slot to reject BranchFold")?;
    assert_eq!(err.key, crate::DiagnosticKey::InvalidInput);
    assert_eq!(err.detail_code.as_deref(), Some("dag_reanchor_branch_fold"));
    Ok(())
}
