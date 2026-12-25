//! Streaming WAL checkpointing (`agent_run_chunks`, Schema v15) and group-commit staging (AE-4).
//!
//! Coalesces streaming partial text/thinking deltas with zero-copy CRLF normalization,
//! bounded crash-loss thresholds (1 KiB / 235 ms), and cross-stream piggyback flushing.

use std::collections::HashMap;

pub use bistre_protocol::storage_dto::wal::{
    ChunkKind, StagedChunkWrite, StreamingWalCheckpointer, WAL_FLUSH_BYTES_HARD,
};

/// v14 -> v15 (additive): `WITHOUT ROWID` append-only streaming chunk journal for O(1) WAL writes.
pub(crate) const SCHEMA_V15_AGENT_RUN_CHUNKS_SQL: &str = "CREATE TABLE IF NOT EXISTS agent_run_chunks (run_id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text', seq INTEGER NOT NULL, chunk TEXT NOT NULL, created_at_ms INTEGER NOT NULL, PRIMARY KEY (run_id, kind, seq), FOREIGN KEY (run_id) REFERENCES agent_runs(id) ON DELETE CASCADE) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS idx_agent_runs_thread_status ON agent_runs(thread_id, status, created_at_ms DESC); CREATE INDEX IF NOT EXISTS idx_nodes_thread_parent ON nodes(thread_id, parent_id);";

pub(crate) fn write_staged_chunks(
    conn: &mut rusqlite::Connection,
    batch: &[StagedChunkWrite],
    now: i64,
) -> bistre_protocol::BistreResult<()> {
    crate::run_tx(conn, |tx| {
        let mut seq_cache: HashMap<(String, &'static str), i64> = HashMap::new();
        for item in batch {
            let kind_str = item.kind.as_str();
            let key = (item.run_id.clone(), kind_str);
            let seq = match seq_cache.get(&key).copied() {
                Some(next) => next,
                None => crate::query_one(
                    tx,
                    "SELECT COALESCE(MAX(seq) + 1, 0) FROM agent_run_chunks WHERE run_id = ?1 AND kind = ?2",
                    rusqlite::params![&item.run_id, kind_str],
                    |r| r.get(0),
                )?,
            };
            seq_cache.insert(key, seq.saturating_add(1));
            crate::thread_repo::exec_cached(
                tx,
                "INSERT INTO agent_run_chunks (run_id, kind, seq, chunk, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5)",
                rusqlite::params![item.run_id, kind_str, seq, item.payload, now],
            )?;
            crate::thread_repo::exec_cached(
                tx,
                "UPDATE agent_runs SET last_heartbeat_ms = ?2 WHERE id = ?1",
                rusqlite::params![item.run_id, now],
            )?;
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wal_checkpointer_normalizes_split_crlf_and_piggybacks_group_commits() {
        let mut ck = StreamingWalCheckpointer::default();
        let (n1, b1) = ck.on_chunk("r1", ChunkKind::Text, "hello\r", 0.0);
        assert_eq!(n1.as_ref(), "hello");
        assert_eq!(b1.len(), 0);

        let (n2, b2) = ck.on_chunk("r1", ChunkKind::Text, "\nworld", 10.0);
        assert_eq!(n2.as_ref(), "\nworld");
        assert_eq!(b2.len(), 0);

        let big = "x".repeat(2_000);
        let (_, b3) = ck.on_chunk("r2", ChunkKind::Thinking, &big, 20.0);
        assert_eq!(b3.len(), 0);

        let tick = ck.on_tick(250.0);
        assert_eq!(tick.len(), 1);
        assert_eq!(tick.first().map(|t| t.run_id.as_str()), Some("r2"));
        assert_eq!(tick.first().map(|t| t.kind), Some(ChunkKind::Thinking));
        assert_eq!(tick.first().map(|t| t.seq), Some(0));

        let (tail, fin) = ck.finish("r1", ChunkKind::Text, 260.0);
        assert!(tail.is_none());
        assert_eq!(fin.len(), 1);
        assert_eq!(
            fin.first().map(|f| f.payload.as_str()),
            Some("hello\nworld")
        );
    }
}
