//! Storage tests for threads, node deletion, search, the writer, and branch walks.

use std::sync::mpsc;
use std::thread;

use crate::*;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn parent_from_another_thread_refused() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("graph.db"))?;
    let a = storage.create_thread(None, "A", ThreadMode::Act, None, None)?;
    let b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    let in_a = storage.append_node(a.id.clone(), None, NodeRole::User, "a".to_owned(), None)?;
    let crossed = storage.append_node(
        b.id.clone(),
        Some(in_a.id.clone()),
        NodeRole::User,
        "b".to_owned(),
        None,
    );
    assert_eq!(
        crossed.err().map(|e| e.key),
        Some(DiagnosticKey::StorageParentThreadMismatch)
    );
    let missing = storage.append_node(
        b.id.clone(),
        Some("no-such-node".to_owned()),
        NodeRole::User,
        "b".to_owned(),
        None,
    );
    assert!(missing.is_err(), "an unknown parent is refused too");
    assert_eq!(storage.list_nodes(&b.id)?, [] as [NodeRecord; 0]);
    assert!(
        storage
            .append_node(
                a.id.clone(),
                Some(in_a.id),
                NodeRole::Assistant,
                "ok".to_owned(),
                None
            )
            .is_ok()
    );
    Ok(())
}

/// Deleting a chat deletes everything derived from it (event log rows, run journal and
/// steps), and the event log never keeps message text in the first place.
#[test]
fn deleting_chat_removes_event_run_journal() -> TestResult {
    use crate::harness::CreateAgentRunParams;
    use bistre_protocol::{EngineEvent, UnattendedPolicy};
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("events.db"))?;
    let thread = storage.create_thread(None, "private", ThreadMode::Act, None, None)?;
    let node = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "my secret plan".to_owned(),
        None,
    )?;
    storage.append_engine_event_log(
        Some(thread.id.clone()),
        &EngineEvent::NodeCommitted { node: node.clone() },
    )?;
    let logged = storage.read_engine_events_after(0, 10)?;
    let text = serde_json::to_string(&logged.iter().map(|r| &r.event).collect::<Vec<_>>())?;
    assert!(
        !text.contains("my secret plan"),
        "the log keeps ids, not text: {text}"
    );
    assert!(text.contains(&node.id), "the node id is kept for replay");

    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(node.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    assert!(
        storage
            .append_agent_run_chunks_queued(vec![wal_maintenance::StagedChunkWrite {
                run_id: run.id.clone(),
                kind: wal_maintenance::ChunkKind::Text,
                seq: 0,
                payload: "partial secret".to_owned(),
            }])?
            .is_none()
    );

    storage.delete_thread(thread.id.clone())?;
    assert_eq!(
        storage.read_engine_events_after(0, 10)?,
        [] as [bistre_protocol::CursorEventRecord; 0]
    );
    assert_eq!(
        storage.list_agent_runs(Some(&thread.id), false, 10)?,
        [] as [bistre_protocol::AgentRunRecord; 0]
    );
    Ok(())
}

/// Deleting a 25,000-message chat completes and removes every node.
#[test]
fn deleting_25k_chat_removes_every_node() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("big.db");
    let storage = StorageHandle::open_test_ephemeral(&db_path)?;
    let thread = storage.create_thread(None, "long", ThreadMode::Act, None, None)?;
    // Seed 25,000 linked nodes in one transaction (avoiding 25,000 separate WAL commits
    // on Windows NTFS) while exercising the full 25k-node delete_thread path and FTS triggers.
    {
        let mut conn = Connection::open(&db_path)?;
        let tx = conn.transaction()?;
        {
            let mut stmt = tx.prepare(
                "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, payload_json, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, NULL, '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"\"}', ?6)",
            )?;
            let mut parent: Option<String> = None;
            for i in 0_i64..25_000 {
                let id = format!("node-{i:06}");
                let role = if i % 2 == 0 { "user" } else { "assistant" };
                stmt.execute(rusqlite::params![
                    &id,
                    &thread.id,
                    parent.as_deref(),
                    role,
                    format!("m{i}"),
                    1_700_000_000_000_i64 + i,
                ])?;
                parent = Some(id);
            }
        }
        tx.commit()?;
    }
    assert_eq!(storage.list_nodes(&thread.id)?.len(), 25_000);
    storage.delete_thread(thread.id.clone())?;
    assert_eq!(storage.list_nodes(&thread.id)?, [] as [NodeRecord; 0]);
    Ok(())
}

/// Deleting a chat deletes what was kept for it alone (keys ending in `:<chat id>`: its
/// checklist, reply prefill, last-viewed mark); other chats' keys and global keys stay.
#[test]
fn deleting_chat_deletes_saved_values() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("kv.db"))?;
    let gone = storage.create_thread(None, "gone", ThreadMode::Act, None, None)?;
    let kept = storage.create_thread(None, "kept", ThreadMode::Act, None, None)?;
    for chat in [&gone.id, &kept.id] {
        storage.set_kv_meta(format!("thread_todos:{chat}"), "[]".to_owned())?;
        storage.set_kv_meta(format!("thread_reply_prefill:{chat}"), "hi".to_owned())?;
        storage.set_kv_meta(format!("thread.last_viewed_rev:{chat}"), "3".to_owned())?;
    }
    storage.set_kv_meta("agent.web_search".to_owned(), "off".to_owned())?;
    storage.delete_thread(gone.id.clone())?;
    for prefix in [
        "thread_todos",
        "thread_reply_prefill",
        "thread.last_viewed_rev",
    ] {
        assert_eq!(storage.get_kv_meta(&format!("{prefix}:{}", gone.id))?, None);
        assert!(
            storage
                .get_kv_meta(&format!("{prefix}:{}", kept.id))?
                .is_some()
        );
    }
    assert!(storage.get_kv_meta("agent.web_search")?.is_some());
    Ok(())
}

/// A corrupt full-text index must never block saving messages. Writes
/// drop the search triggers and mark the index stale in the same transaction, then succeed;
/// search keeps working through a plain scan until the index is rebuilt.
#[test]
fn corrupt_search_index_never_blocks_writes() -> TestResult {
    let dir = tempdir()?;
    let db = dir.path().join("fts.db");
    let storage = StorageHandle::open(&db)?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let first = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "the quick brown fox".to_owned(),
        None,
    )?;
    {
        let conn = Connection::open(&db)?;
        // A missing structure record makes every FTS5 write fail with SQLITE_CORRUPT_VTAB.
        conn.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])?;
    }
    let second = storage.append_node(
        thread.id.clone(),
        Some(first.id.clone()),
        NodeRole::Assistant,
        "jumps over the lazy dog".to_owned(),
        None,
    );
    assert!(second.is_ok(), "writes survive a corrupt index: {second:?}");
    assert_eq!(
        storage.get_kv_meta("search.fts_stale")?.as_deref(),
        Some("1")
    );
    let hits = storage.search_nodes("lazy dog", Some(&thread.id), 10)?;
    assert_eq!(hits.len(), 1, "stale index: search falls back to a scan");
    storage.delete_node(thread.id.clone(), first.id)?;
    assert_eq!(storage.list_nodes(&thread.id)?.len(), 1);
    Ok(())
}

/// CJK text and mid-word substrings are found (trigram index; queries shorter than three
/// characters use a bounded scan), and Latin words keep the word index with ranking.
#[test]
fn search_finds_cjk_substrings() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("tri.db"))?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for text in [
        "我爱北京天安门",
        "the quick brownfox jumps",
        "Xin chào thế giới",
    ] {
        let node = storage.append_node(
            thread.id.clone(),
            parent,
            NodeRole::User,
            text.to_owned(),
            None,
        )?;
        parent = Some(node.id);
    }
    let found = |q: &str| -> Result<usize, Box<dyn std::error::Error>> {
        Ok(storage.search_nodes(q, Some(&thread.id), 10)?.len())
    };
    assert_eq!(found("北京天")?, 1, "CJK via trigram");
    assert_eq!(found("北京")?, 1, "two CJK characters via scan");
    assert_eq!(found("brownfo")?, 1, "mid-word substring via trigram");
    assert_eq!(found("thế giới")?, 1, "Vietnamese words");
    assert_eq!(found("quick")?, 1, "Latin word via the word index");
    Ok(())
}

/// A stale search index is rebuilt once at the next open (never live, during writes),
/// restoring indexed search and both sets of triggers.
#[test]
fn stale_search_index_rebuilt_on_open() -> TestResult {
    let dir = tempdir()?;
    let db = dir.path().join("rebuild.db");
    let thread_id = {
        let storage = StorageHandle::open(&db)?;
        let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
        let first = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "alpha beta".to_owned(),
            None,
        )?;
        {
            let conn = Connection::open(&db)?;
            conn.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])?;
        }
        storage.append_node(
            thread.id.clone(),
            Some(first.id),
            NodeRole::Assistant,
            "gamma delta".to_owned(),
            None,
        )?;
        assert_eq!(
            storage.get_kv_meta("search.fts_stale")?.as_deref(),
            Some("1")
        );
        storage.shutdown()?;
        thread.id
    };
    let storage = StorageHandle::open(&db)?;
    assert_eq!(storage.get_kv_meta("search.fts_stale")?, None);
    let conn = storage.open_reader()?;
    let indexed: i64 = conn.query_row(
        "SELECT COUNT(*) FROM nodes_fts WHERE nodes_fts MATCH 'gamma'",
        [],
        |row| row.get(0),
    )?;
    assert_eq!(
        indexed, 1,
        "the word index holds the row written while stale"
    );
    let triggers: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'nodes_%'",
        [],
        |row| row.get(0),
    )?;
    assert_eq!(triggers, 2, "nodes_ai and nodes_au triggers are back");
    assert_eq!(
        storage.search_nodes("gamma", Some(&thread_id), 10)?.len(),
        1
    );
    Ok(())
}

/// After a disk I/O error (for example once the machine wakes from sleep) the
/// writer reopens its connection, so the next write works instead of failing forever.
#[test]
fn writer_reopens_connection_after_io_error() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("io.db"))?;
    // Simulate a dead handle: swap in a connection to nowhere and fail with an I/O error.
    let failed: BistreResult<()> = storage.write(|conn| {
        *conn = Connection::open_in_memory().map_err(map_sqlite_err)?;
        Err(BistreError::new(DiagnosticKey::StorageIoError))
    });
    assert_eq!(
        failed.err().map(|e| e.key),
        Some(DiagnosticKey::StorageIoError)
    );
    let thread = storage.create_thread(None, "after wake", ThreadMode::Act, None, None);
    assert!(
        thread.is_ok(),
        "the next write reaches the database: {thread:?}"
    );
    Ok(())
}

/// A backup never occupies the single writer, so runs keep saving while it copies. Here
/// the writer is held busy; the backup must still finish.
#[test]
fn backup_does_not_wait_writer() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("live.db"))?;
    storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let (release_tx, release_rx) = mpsc::channel::<()>();
    let (held_tx, held_rx) = mpsc::channel::<()>();
    let busy = Arc::clone(&storage);
    let holder = thread::spawn(move || {
        busy.write(move |_| {
            held_tx
                .send(())
                .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
            release_rx
                .recv_timeout(std::time::Duration::from_secs(10))
                .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
        })
    });
    held_rx.recv_timeout(std::time::Duration::from_secs(5))?;
    let (done_tx, done_rx) = mpsc::channel();
    let snap = Arc::clone(&storage);
    let dest = dir.path().join("backup.db");
    let backup = thread::spawn(move || done_tx.send(snap.backup_database(&dest)));
    let outcome = done_rx.recv_timeout(std::time::Duration::from_secs(5));
    release_tx.send(())?;
    holder.join().map_err(|_| "holder panicked")??;
    backup.join().map_err(|_| "backup panicked")??;
    assert!(
        matches!(outcome, Ok(Ok(()))),
        "the backup finished while the writer was busy: {outcome:?}"
    );
    Ok(())
}

/// The branch walk returns exactly the leaf's ancestry, root first, skipping siblings.
#[test]
fn branch_walk_returns_leaf_ancestry() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("b.sqlite"))?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "root".to_owned(),
        None,
    )?;
    let a = storage.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "a".to_owned(),
        None,
    )?;
    let sibling = storage.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "other".to_owned(),
        None,
    )?;
    let leaf = storage.append_node(
        thread.id.clone(),
        Some(a.id.clone()),
        NodeRole::User,
        "leaf".to_owned(),
        None,
    )?;
    let branch = storage.list_branch(&thread.id, &leaf.id)?;
    let ids: Vec<&str> = branch.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(ids, vec![root.id.as_str(), a.id.as_str(), leaf.id.as_str()]);
    assert!(!ids.contains(&sibling.id.as_str()));
    assert_eq!(storage.list_branch(&thread.id, "missing")?.len(), 0);
    Ok(())
}

#[test]
fn list_nodes_window_paginates_tracks_rev() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("window.sqlite"))?;
    let thread = storage.create_thread(None, "win", ThreadMode::Act, None, None)?;
    assert_eq!(storage.thread_history_rev(&thread.id)?, 0);

    let mut parent = None;
    let mut ids = Vec::new();
    for i in 0..6 {
        let n = storage.append_node(
            thread.id.clone(),
            parent.clone(),
            if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            },
            format!("msg-{i}"),
            None,
        )?;
        parent = Some(n.id.clone());
        ids.push(n.id);
    }
    let rev = storage.thread_history_rev(&thread.id)?;
    assert!(rev >= 6);

    let contents =
        |page: &[NodeRecord]| -> Vec<String> { page.iter().map(|n| n.content.clone()).collect() };
    let newest_three = storage.list_nodes_window(&thread.id, None, 3)?;
    assert_eq!(contents(&newest_three), ["msg-3", "msg-4", "msg-5"]);
    // The next page starts before the oldest node shown, even when timestamps tie.
    let anchor = newest_three
        .first()
        .map(|n| n.id.clone())
        .ok_or("empty page")?;
    let older = storage.list_nodes_window(&thread.id, Some(&anchor), 3)?;
    assert_eq!(contents(&older), ["msg-0", "msg-1", "msg-2"]);
    let anchor = older.first().map(|n| n.id.clone()).ok_or("empty page")?;
    assert_eq!(
        storage.list_nodes_window(&thread.id, Some(&anchor), 3)?,
        Vec::new()
    );
    let other = storage.create_thread(None, "other", ThreadMode::Act, None, None)?;
    assert_eq!(
        storage
            .list_nodes_window(&other.id, Some(&anchor), 3)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    Ok(())
}

fn seed_branching_chat_graph(
    storage: &StorageHandle,
) -> Result<(String, NodeRecord, NodeRecord, NodeRecord), Box<dyn std::error::Error>> {
    let chat = storage.create_thread(None, "Trip", ThreadMode::Act, None, None)?;
    let tid = chat.id.clone();
    let q1 = storage.append_node(tid.clone(), None, NodeRole::User, "q1".to_owned(), None)?;
    let a1 = storage.append_node(
        tid.clone(),
        Some(q1.id.clone()),
        NodeRole::Assistant,
        "a1".to_owned(),
        Some(format!(r#"{{"answers":"{}"}}"#, q1.id)),
    )?;
    storage.append_node(
        tid.clone(),
        Some(a1.id.clone()),
        NodeRole::User,
        "q2b".to_owned(),
        None,
    )?;
    let q2 = storage.append_node(
        tid.clone(),
        Some(a1.id.clone()),
        NodeRole::User,
        "q2".to_owned(),
        None,
    )?;
    // The last message written is the chat's active head.
    storage.append_node(
        tid.clone(),
        Some(q2.id.clone()),
        NodeRole::Assistant,
        "a2".to_owned(),
        None,
    )?;
    super::seed_attachment_row(storage, &tid, Some(&q1.id), "abc", "files/map.txt", "")?;
    Ok((tid, q1, a1, q2))
}

#[test]
fn branch_copies_chat_turn_deletes_tail() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("graph.db"))?;
    let (tid, q1, a1, q2) = seed_branching_chat_graph(&storage)?;

    // Branch at the first reply: two messages with new ids, the reference remapped, and the
    // carried per-chat values copied with the same rewrite (others stay behind).
    storage.set_kv_meta(format!("carry:{tid}"), format!("[\"{}\"]", a1.id))?;
    storage.set_kv_meta(format!("stay:{tid}"), "x".to_owned())?;
    let fork = storage.fork_thread(&tid, &a1.id, &["carry:"])?;
    assert_eq!(fork.title, "Trip");
    let copied = storage.list_nodes(&fork.id)?;
    let contents: Vec<&str> = copied.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(contents, vec!["q1", "a1"]);
    assert!(copied.iter().all(|n| n.id != q1.id && n.id != a1.id));
    let [c0, c1] = copied.as_slice() else {
        return Err("expected 2 forked nodes".into());
    };
    assert_eq!(fork.active_head_node_id.as_deref(), Some(c1.id.as_str()));
    assert_eq!(c1.parent_id.as_deref(), Some(c0.id.as_str()));
    let meta = c1.provider_meta_json.clone().unwrap_or_default();
    assert!(meta.contains(&c0.id) && !meta.contains(&q1.id), "{meta}");
    let files = super::list_attachment_nodes(&storage, &fork.id)?;
    assert_eq!(files.len(), 1);
    assert_eq!(
        files.first().and_then(|(_, node_id)| node_id.as_deref()),
        Some(c0.id.as_str())
    );
    let carry_key = format!("carry:{}", fork.id);
    assert_eq!(
        storage.get_kv_meta(&carry_key)?,
        Some(format!("[\"{}\"]", c1.id))
    );
    assert_eq!(storage.get_kv_meta(&format!("stay:{}", fork.id))?, None);
    assert!(storage.fork_thread(&tid, "no-such-node", &[]).is_err());

    // Removing the second question removes its reply too; the other branch stays.
    storage.delete_from_node(tid.clone(), q2.id.clone())?;
    let left: Vec<String> = storage
        .list_nodes(&tid)?
        .into_iter()
        .map(|n| n.content)
        .collect();
    assert_eq!(left, vec!["q1", "a1", "q2b"]);
    let head = storage
        .get_thread(&tid)?
        .and_then(|t| t.active_head_node_id);
    assert_eq!(head.as_deref(), Some(a1.id.as_str()));
    assert!(storage.delete_from_node(tid.clone(), q2.id).is_err());

    // Clearing keeps the chat and its title, with no messages or message files left.
    storage.clear_thread_messages(tid.clone())?;
    assert!(storage.list_nodes(&tid)?.is_empty() && storage.list_attachment_refs(&tid)?.is_empty());
    assert_eq!(
        storage
            .get_thread(&tid)?
            .map(|t| (t.title, t.active_head_node_id)),
        Some(("Trip".to_owned(), None))
    );
    assert_eq!(storage.list_nodes(&fork.id)?.len(), 2);
    Ok(())
}
