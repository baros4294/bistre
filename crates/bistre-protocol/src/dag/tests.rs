//! Unit tests for content-addressed Node DAG determinism, integrity, branching, and refs.

use std::sync::Arc;

use crate::{DiagnosticKey, NodeRole, ToolRiskTier};

use super::{
    DagNode, InMemoryDag, NodeId, NodeKind, NodeParents, NodePayload, PlanScope, compute_node_id,
    compute_node_id_from_digest, compute_payload_digest, decode_hex_bytes, encode_hex_bytes,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn msg_payload(role: NodeRole, content: &str) -> NodePayload {
    NodePayload::Message {
        role,
        content: content.to_owned(),
        provider_meta_json: None,
        sub_run_id: None,
        legacy_node_id: None,
    }
}

#[test]
fn content_addressing_deterministic_sensitive() -> TestResult {
    let p1 = msg_payload(NodeRole::User, "hello world");
    let p2 = msg_payload(NodeRole::User, "hello world");
    let p_mut = msg_payload(NodeRole::User, "hello world!");

    let id1 = compute_node_id("t1", NodeKind::Message, &[], &p1)?;
    let id2 = compute_node_id("t1", NodeKind::Message, &[], &p2)?;
    let id_other_thread = compute_node_id("t2", NodeKind::Message, &[], &p1)?;
    let id_mut = compute_node_id("t1", NodeKind::Message, &[], &p_mut)?;

    assert_eq!(id1, id2);
    assert_ne!(id1, id_other_thread);
    assert_ne!(id1, id_mut);
    assert_eq!(id1.to_hex().len(), 64);

    let child_a = compute_node_id(
        "t1",
        NodeKind::Message,
        std::slice::from_ref(&id1),
        &msg_payload(NodeRole::Assistant, "reply"),
    )?;
    let child_b = compute_node_id(
        "t1",
        NodeKind::Message,
        std::slice::from_ref(&id_mut),
        &msg_payload(NodeRole::Assistant, "reply"),
    )?;
    assert_ne!(child_a, child_b);
    Ok(())
}

#[test]
fn node_id_parser_hex_validation() -> TestResult {
    let id = compute_node_id(
        "t1",
        NodeKind::Plan,
        &[],
        &NodePayload::Plan {
            scope: PlanScope::Goal,
            title: "Ship DAG".to_owned(),
            status: "active".to_owned(),
            body_json: "{}".to_owned(),
        },
    )?;
    let hex = id.to_hex();
    assert_eq!(NodeId::parse(hex.as_str())?, id);
    assert!(NodeId::parse("too_short").is_err());
    assert!(NodeId::parse(&hex.as_str().to_ascii_uppercase()).is_err());
    assert_eq!(size_of::<NodeId>(), 32);
    let json = serde_json::to_string(&id)?;
    assert_eq!(json, format!("\"{hex}\""));
    assert_eq!(serde_json::from_str::<NodeId>(&json)?, id);
    assert_eq!(id.to_string(), hex.as_str());

    let encoded = encode_hex_bytes(&[0x00, 0xab, 0xff]);
    assert_eq!(encoded, "00abff");
    assert_eq!(decode_hex_bytes(&encoded)?, vec![0x00, 0xab, 0xff]);
    assert!(decode_hex_bytes("abc").is_err());
    Ok(())
}

#[test]
fn dag_dedup_branching_lca_refs() -> TestResult {
    let mut dag = InMemoryDag::new();
    let root = DagNode::new("t1".to_owned(), vec![], msg_payload(NodeRole::User, "q"), 1)?;
    assert!(dag.insert(root.clone())?);
    assert!(!dag.insert(root.clone())?);
    assert_eq!(dag.len(), 1);

    let a1 = DagNode::new(
        "t1".to_owned(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch a"),
        2,
    )?;
    let b1 = DagNode::new(
        "t1".to_owned(),
        vec![root.id],
        msg_payload(NodeRole::Assistant, "branch b"),
        3,
    )?;
    let fold = DagNode::new(
        "t1".to_owned(),
        vec![a1.id, b1.id],
        NodePayload::BranchFold {
            summary: "merged".to_owned(),
            folded_branch_head: b1.id,
            folded_count: 1,
        },
        4,
    )?;
    assert!(dag.insert(a1.clone())?);
    assert!(dag.insert(b1.clone())?);
    assert!(dag.insert(fold.clone())?);

    let head = dag.set_ref("t1".to_owned(), "main", fold.id, 5)?;
    assert_eq!(head.head_node_id, fold.id);
    assert_eq!(
        dag.get_ref("t1", "main").map(|r| &r.head_node_id),
        Some(&fold.id)
    );
    assert_eq!(dag.common_ancestor(&a1.id, &b1.id), Some(root.id));
    assert_eq!(dag.linear_branch(&fold.id)?.len(), 3);
    assert_eq!(dag.ancestors(&fold.id)?.len(), 4);
    Ok(())
}

#[test]
fn dag_rejects_invalid_graph_writes() -> TestResult {
    let mut dag = InMemoryDag::new();
    let root = DagNode::new("t1".to_owned(), vec![], msg_payload(NodeRole::User, "q"), 1)?;
    dag.insert(root.clone())?;

    let mut tampered = root.clone();
    tampered.payload = Arc::new(msg_payload(NodeRole::User, "tampered"));
    assert_eq!(
        tampered.verify_id().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let cross_thread = DagNode::new(
        "t2".to_owned(),
        vec![root.id],
        NodePayload::ToolCall {
            run_id: "r1".to_owned(),
            step_index: 0,
            tool_name: "read_file".to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            idempotency_key: "k1".to_owned(),
            status: "ok".to_owned(),
            input_json: "{}".to_owned(),
            output_json: "{}".to_owned(),
            duration_ms: 5,
            completed_at_ms: Some(10),
            legacy_step_id: None,
        },
        2,
    )?;
    assert_eq!(
        dag.insert(cross_thread).err().map(|e| e.key),
        Some(DiagnosticKey::StorageParentThreadMismatch)
    );

    let missing_parent_id = compute_node_id(
        "t1",
        NodeKind::Message,
        &[],
        &msg_payload(NodeRole::User, "x"),
    )?;
    let orphan = DagNode::new(
        "t1".to_owned(),
        vec![missing_parent_id],
        msg_payload(NodeRole::Assistant, "orphan"),
        3,
    )?;
    assert_eq!(
        dag.insert(orphan).err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    Ok(())
}

#[test]
fn insert_verified_enforces_parent_invariants() -> TestResult {
    let mut dag = InMemoryDag::new();
    let p0 = DagNode::new(
        "t1".to_owned(),
        vec![],
        msg_payload(NodeRole::User, "p0"),
        1,
    )?;
    let p1 = DagNode::new(
        "t1".to_owned(),
        vec![],
        msg_payload(NodeRole::User, "p1"),
        2,
    )?;
    assert!(dag.insert_verified(p0.clone())?);
    assert!(!dag.insert_verified(p0.clone())?);
    assert!(dag.insert_verified(p1.clone())?);

    let dup2 = DagNode::new(
        "t1".to_owned(),
        vec![p0.id, p0.id],
        msg_payload(NodeRole::Assistant, "dup2"),
        3,
    )?;
    assert_eq!(
        dag.insert_verified(dup2).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let dup3 = DagNode::new(
        "t1".to_owned(),
        vec![p0.id, p1.id, p0.id],
        msg_payload(NodeRole::Assistant, "dup3"),
        4,
    )?;
    assert_eq!(
        dag.insert_verified(dup3).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let mut self_ref = p0.clone();
    self_ref.id = NodeId::parse(&"1".repeat(64))?;
    self_ref.parents = NodeParents::one(self_ref.id);
    assert_eq!(
        dag.insert_verified(self_ref).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    Ok(())
}

#[test]
fn canonical_encoding_matches_serde_json_and_single_shot_node_id() -> TestResult {
    let mut tricky = String::from("line1\nline2\r\t\"quoted\"\\slash\x08\x0c日本語🚀");
    for code in 0_u8..0x20_u8 {
        tricky.push(char::from(code));
    }
    let parent = NodeId::parse(&"a".repeat(64))?;
    let payloads = [
        NodePayload::Message {
            role: NodeRole::User,
            content: tricky.clone(),
            provider_meta_json: Some(r#"{"k":"v\n"}"#.to_owned()),
            sub_run_id: Some("sub-1".to_owned()),
            legacy_node_id: Some("leg-1".to_owned()),
        },
        NodePayload::BranchFold {
            summary: tricky,
            folded_branch_head: parent,
            folded_count: 42,
        },
    ];
    for payload in &payloads {
        let canonical = super::encode_canonical_payload(payload)?;
        let serde_val: serde_json::Value = serde_json::from_str(&canonical)?;
        let expected_val = serde_json::to_value(payload)?;
        assert_eq!(serde_val, expected_val);
        let id_fast = compute_node_id("t-enc", payload.kind(), &[parent], payload)?;
        let (id_and_json, json_str) =
            super::compute_node_id_and_json("t-enc", payload.kind(), &[parent], payload)?;
        assert_eq!(id_fast, id_and_json);
        assert_eq!(canonical, json_str);
    }
    Ok(())
}

#[test]
fn swar_json_escape_and_hex_match_reference_across_alignments() -> TestResult {
    let parent = NodeId::parse(&"0123456789abcdef".repeat(4))?;
    assert_eq!(
        parent.to_hex().as_str(),
        encode_hex_bytes(parent.as_bytes())
    );
    let specials = ['\x00', '\x08', '\t', '\n', '\x0c', '\r', '\x1f', '"', '\\'];
    for offset in 0..9_usize {
        let mut s = "x".repeat(offset);
        for &ch in &specials {
            s.push(ch);
            s.push_str("abc日本語");
        }
        let payload = msg_payload(NodeRole::User, &s);
        let canonical = super::encode_canonical_payload(&payload)?;
        let expected = serde_json::to_value(&payload)?;
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&canonical)?,
            expected
        );
        let id_fast = compute_node_id("t-align", payload.kind(), &[parent], &payload)?;
        let (id_ref, _) =
            super::compute_node_id_and_json("t-align", payload.kind(), &[parent], &payload)?;
        assert_eq!(id_fast, id_ref);
    }
    Ok(())
}

#[test]
fn v2_payload_digest_and_dag_node_json_serde_round_trip() -> TestResult {
    let p0 = compute_node_id(
        "t-v2",
        NodeKind::Message,
        &[],
        &msg_payload(NodeRole::User, "p0"),
    )?;
    let p1 = compute_node_id(
        "t-v2",
        NodeKind::Message,
        &[],
        &msg_payload(NodeRole::User, "p1"),
    )?;
    let p2 = compute_node_id(
        "t-v2",
        NodeKind::Message,
        &[],
        &msg_payload(NodeRole::User, "p2"),
    )?;

    let payload = msg_payload(NodeRole::Assistant, "v2 payload body");
    let digest = compute_payload_digest(&payload)?;
    let id_direct = compute_node_id("t-v2", NodeKind::Message, &[p0, p1], &payload)?;
    let id_from_digest = compute_node_id_from_digest("t-v2", NodeKind::Message, &[p0, p1], &digest);
    assert_eq!(id_direct, id_from_digest);

    // Parent order and raw bytes affect v2 NodeId.
    let id_swapped = compute_node_id_from_digest("t-v2", NodeKind::Message, &[p1, p0], &digest);
    assert_ne!(id_direct, id_swapped);

    // NodeParents inline (0, 1, 2) and overflow (3) serialize identically to JSON arrays.
    for raw in [vec![], vec![p0], vec![p0, p1], vec![p0, p1, p2]] {
        let parents = NodeParents::from(raw.clone());
        assert_eq!(parents.as_slice(), raw.as_slice());
        assert_eq!(
            serde_json::to_string(&parents)?,
            serde_json::to_string(&raw)?
        );
        let decoded: NodeParents = serde_json::from_str(&serde_json::to_string(&parents)?)?;
        assert_eq!(decoded, parents);
    }

    // DagNode preserves exact external JSON representation with Arc<str> and Arc<NodePayload>.
    let node = DagNode::new("t-v2", vec![p0, p1], payload, 42)?;
    let json = serde_json::to_string(&node)?;
    let val: serde_json::Value = serde_json::from_str(&json)?;
    assert_eq!(
        val.get("thread_id").and_then(serde_json::Value::as_str),
        Some("t-v2")
    );
    assert_eq!(
        val.get("parents")
            .and_then(serde_json::Value::as_array)
            .map(Vec::len),
        Some(2)
    );
    assert_eq!(
        val.get("payload")
            .and_then(|p| p.get("kind"))
            .and_then(serde_json::Value::as_str),
        Some("message")
    );
    assert_eq!(
        val.get("payload")
            .and_then(|p| p.get("content"))
            .and_then(serde_json::Value::as_str),
        Some("v2 payload body")
    );
    let round_trip: DagNode = serde_json::from_str(&json)?;
    assert_eq!(round_trip, node);
    round_trip.verify_id()?;
    Ok(())
}
