//! SQLite query-plan (`EXPLAIN QUERY PLAN`), VM counter, and edge-case span deduplication tests
//! for `list_grounding_candidate_nodes`.

use rusqlite::{StatementStatus, params};
use tempfile::tempdir;

use super::query_plan_tests::{explain_plan, has_full_table_scan};
use crate::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn seed_grounding_corpus(
    storage: &StorageHandle,
    thread_id: &str,
    total_nodes: usize,
    grounded_indices: &[usize],
) -> TestResult {
    let mut conn = Connection::open(storage.db_path())?;
    conn.execute_batch("PRAGMA synchronous = OFF;")?;
    let tx = conn.transaction()?;
    {
        tx.execute(
            "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, 'Grounding Bench', 'act', 'general', ?3, 0, NULL, 1700000000000, 1700000000000)",
            params![thread_id, DEFAULT_WORKSPACE_ID, DEFAULT_ASSISTANT_ID],
        )?;
        let mut ins = tx.prepare(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, payload_json, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"\"}', ?7)",
        )?;
        let body = "A".repeat(4096);
        let plain_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"usage":{"input_tokens":10,"output_tokens":20}}"#;
        let grounded_meta = r#"{"origin":{"dialect":"openai_compatible","provider_id":"p","model_id":"test-chat-model","system_hash":"s","tools_hash":"t"},"grounding":{"v":1,"sources":[{"url":"https://docs.example/ref","title":"Ref"}]}}"#;
        let mut parent: Option<String> = None;
        for i in 0..total_nodes {
            let nid = format!("{thread_id}-n-{i:04}");
            let is_assistant = i % 2 == 1;
            let role = if is_assistant { "assistant" } else { "user" };
            let meta = if is_assistant && grounded_indices.contains(&i) {
                Some(grounded_meta)
            } else if is_assistant {
                Some(plain_meta)
            } else {
                None
            };
            ins.execute(params![
                &nid,
                thread_id,
                parent.as_deref(),
                role,
                &body,
                meta,
                1_700_000_000_000_i64 + i64::try_from(i).unwrap_or(0)
            ])?;
            parent = Some(nid);
        }
    }
    tx.commit()?;
    Ok(())
}

fn assert_grounding_plans_indexed(conn: &Connection) -> TestResult {
    let cand_plan = explain_plan(
        conn,
        grounding_queries::GROUNDING_CANDIDATES_SQL,
        params!["t-ground-500"],
    )?;
    assert!(
        cand_plan
            .iter()
            .any(|line| line.contains("idx_nodes_grounding_thread_rowid")),
        "candidates missed partial index idx_nodes_grounding_thread_rowid: {cand_plan:?}"
    );
    assert!(
        !has_full_table_scan(&cand_plan, "nodes"),
        "candidates scanned nodes: {cand_plan:?}"
    );
    assert!(
        !cand_plan.iter().any(|line| line.contains("TEMP B-TREE")),
        "candidates used temp B-tree: {cand_plan:?}"
    );

    for (label, sql, has_bounds) in [
        (
            "prev_boundary",
            grounding_queries::GROUNDING_PREV_BOUNDARY_SQL,
            1,
        ),
        (
            "next_boundary",
            grounding_queries::GROUNDING_NEXT_BOUNDARY_SQL,
            1,
        ),
        ("turn_span", grounding_queries::GROUNDING_TURN_SPAN_SQL, 2),
    ] {
        let plan = match has_bounds {
            1 => explain_plan(conn, sql, params!["t-ground-500", 250_i64])?,
            _ => explain_plan(conn, sql, params!["t-ground-500", 240_i64, 260_i64])?,
        };
        assert!(
            plan.iter()
                .any(|line| line.contains("idx_nodes_thread_rowid")),
            "{label} missed idx_nodes_thread_rowid: {plan:?}"
        );
        assert!(
            !has_full_table_scan(&plan, "nodes"),
            "{label} scanned nodes: {plan:?}"
        );
    }

    let batch_sql = grounding_queries::grounding_nodes_by_rowids_sql(5);
    let batch_plan = explain_plan(
        conn,
        &batch_sql,
        params!["t-ground-500", 50_i64, 150_i64, 250_i64, 350_i64, 450_i64],
    )?;
    assert!(
        !has_full_table_scan(&batch_plan, "nodes"),
        "batched standalone fetch scanned nodes: {batch_plan:?}"
    );
    assert!(
        !batch_plan.iter().any(|line| line.contains("TEMP B-TREE")),
        "batched standalone fetch used temp B-tree: {batch_plan:?}"
    );
    Ok(())
}

#[test]
fn grounding_queries_use_index_bounded_vm() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("grounding_plans.sqlite"))?;
    seed_grounding_corpus(&storage, "t-ground-500", 500, &[49, 149, 249, 349, 449])?;
    seed_grounding_corpus(&storage, "t-plain-100", 100, &[])?;
    let conn = storage.open_reader()?;
    assert_grounding_plans_indexed(&conn)?;

    let mut full_stmt = conn.prepare(
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
         FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC",
    )?;
    let full_count = full_stmt
        .query_map(["t-ground-500"], thread_repo::map_node_row)?
        .count();
    let full_vm_steps = full_stmt.get_status(StatementStatus::VmStep);
    assert_eq!(full_count, 500);

    let mut cand_stmt = conn.prepare(grounding_queries::GROUNDING_CANDIDATES_SQL)?;
    let cand_count = cand_stmt
        .query_map(["t-ground-500"], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })?
        .count();
    let cand_vm_steps = cand_stmt.get_status(StatementStatus::VmStep);
    assert_eq!(cand_count, 5);
    assert_eq!(cand_stmt.get_status(StatementStatus::FullscanStep), 0);
    assert_eq!(cand_stmt.get_status(StatementStatus::Sort), 0);
    let mut out = std::io::stdout().lock();
    if std::io::Write::write_fmt(
        &mut out,
        format_args!(
            "[GROUNDING_VM_STEPS] 500 nodes (4 KiB body, 5 grounded): full_scan={full_vm_steps} candidate_probe={cand_vm_steps}\n"
        ),
    )
    .is_err()
    {
        tracing::debug!("grounding_query_tests stdout closed");
    }
    assert!(
        cand_vm_steps < full_vm_steps,
        "expected candidate vm_steps ({cand_vm_steps}) < full scan ({full_vm_steps})"
    );
    assert!(
        cand_vm_steps < 6_000,
        "grounding candidate vm_steps={cand_vm_steps}"
    );
    assert_eq!(
        storage.list_grounding_candidate_nodes("t-plain-100")?.len(),
        0
    );
    assert_eq!(
        storage
            .list_grounding_candidate_nodes("t-ground-500")?
            .len(),
        5
    );
    Ok(())
}

#[test]
fn grounding_nodes_dedup_spans_preserve_order() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("grounding_spans.sqlite"))?;
    let thread = storage.create_thread(None, "Spans", ThreadMode::Act, None, None)?;
    let grounded = Some(
        r#"{"grounding":{"v":1,"sources":[{"url":"https://docs.example/a","title":"A"}]}}"#
            .to_owned(),
    );
    let fetch_res = Some(r#"{"tool_result":{"call_id":"c1","name":"web_fetch"}}"#.to_owned());
    let search_res = Some(r#"{"tool_result":{"call_id":"c2","name":"web_search"}}"#.to_owned());
    let mut parent = None;
    let mut add = |role: NodeRole,
                   body: &str,
                   meta: Option<String>|
     -> Result<String, Box<dyn std::error::Error>> {
        let n = storage.append_node(
            thread.id.clone(),
            parent.clone(),
            role,
            body.to_owned(),
            meta,
        )?;
        parent = Some(n.id.clone());
        Ok(n.id)
    };
    let _u_before = add(NodeRole::User, "q0", None)?;
    let a_before = add(NodeRole::Assistant, "r0", grounded.clone())?;
    let _u_plain = add(NodeRole::User, "plain", None)?;
    let _a_plain = add(NodeRole::Assistant, "plain reply", None)?;
    let u_s1 = add(NodeRole::User, "q1", None)?;
    let t_s1_a = add(NodeRole::Tool, "out1", fetch_res.clone())?;
    let t_s1_b = add(NodeRole::Tool, "out2", search_res)?;
    let a_s1 = add(NodeRole::Assistant, "r1", grounded.clone())?;
    let u_between = add(NodeRole::User, "q2", None)?;
    let a_between = add(NodeRole::Assistant, "r2", grounded.clone())?;
    let u_s2 = add(NodeRole::User, "q3", None)?;
    let t_s2 = add(NodeRole::Tool, "out3", fetch_res.clone())?;
    let u_shared = add(NodeRole::User, "q4", None)?;
    let t_s3 = add(NodeRole::Tool, "out4", fetch_res)?;
    let u_after = add(NodeRole::User, "q5", None)?;
    let a_after = add(NodeRole::Assistant, "r5", grounded)?;

    let got: Vec<String> = storage
        .list_grounding_candidate_nodes(&thread.id)?
        .into_iter()
        .map(|n| n.id)
        .collect();
    assert_eq!(
        got,
        vec![
            a_before, u_s1, t_s1_a, t_s1_b, a_s1, u_between, a_between, u_s2, t_s2, u_shared, t_s3,
            u_after, a_after,
        ]
    );
    Ok(())
}
