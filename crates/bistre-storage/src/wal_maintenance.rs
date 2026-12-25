//! Streaming WAL checkpointing (`agent_run_chunks`, Schema v15) and group-commit staging (AE-4).
//!
//! Coalesces streaming partial text/thinking deltas with zero-copy CRLF normalization,
//! bounded crash-loss thresholds (1 KiB / 235 ms), and cross-stream piggyback flushing.

use std::borrow::Cow;
use std::collections::HashMap;

/// v14 -> v15 (additive): `WITHOUT ROWID` append-only streaming chunk journal for O(1) WAL writes.
pub(crate) const SCHEMA_V15_AGENT_RUN_CHUNKS_SQL: &str = "CREATE TABLE IF NOT EXISTS agent_run_chunks (run_id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text', seq INTEGER NOT NULL, chunk TEXT NOT NULL, created_at_ms INTEGER NOT NULL, PRIMARY KEY (run_id, kind, seq), FOREIGN KEY (run_id) REFERENCES agent_runs(id) ON DELETE CASCADE) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS idx_agent_runs_thread_status ON agent_runs(thread_id, status, created_at_ms DESC); CREATE INDEX IF NOT EXISTS idx_nodes_thread_parent ON nodes(thread_id, parent_id);";

pub const WAL_FLUSH_BYTES_HARD: usize = 65_536;
pub(crate) const WAL_FLUSH_BYTES_SAFE: usize = 1_024;
pub(crate) const WAL_FLUSH_AGE_MS_THRESHOLD: f64 = 235.0;
pub(crate) const WAL_TICK_AGE_MS_THRESHOLD: f64 = 200.0;
pub(crate) const WAL_PIGGYBACK_AGE_MS: f64 = 125.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ChunkKind {
    Text,
    Thinking,
}

impl ChunkKind {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::Thinking => "thinking",
        }
    }
}

type StreamKey = (String, ChunkKind);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StagedChunkWrite {
    pub run_id: String,
    pub kind: ChunkKind,
    pub seq: i64,
    pub payload: String,
}

#[derive(Default, Debug)]
struct StreamBuf {
    held_cr: bool,
    unsaved: Vec<String>,
    unsaved_bytes: usize,
    first_unsaved_ms: Option<f64>,
    next_seq: i64,
}

#[derive(Default, Debug)]
pub struct StreamingWalCheckpointer {
    streams: HashMap<StreamKey, StreamBuf>,
}

fn emit_stream_chunk(key: &StreamKey, buf: &mut StreamBuf) -> Option<StagedChunkWrite> {
    buf.unsaved_bytes = 0;
    buf.first_unsaved_ms = None;
    let payload = std::mem::take(&mut buf.unsaved).concat();
    if payload.is_empty() {
        return None;
    }
    let seq = buf.next_seq;
    buf.next_seq = seq.saturating_add(1);
    Some(StagedChunkWrite {
        run_id: key.0.clone(),
        kind: key.1,
        seq,
        payload,
    })
}

impl StreamingWalCheckpointer {
    /// Zero-copy fast path when `!held_cr && !raw_delta.as_bytes().contains(&b'\r')`.
    fn normalize_delta<'a>(&mut self, key: &StreamKey, raw_delta: &'a str) -> Cow<'a, str> {
        let held = self.streams.get(key).is_some_and(|b| b.held_cr);
        if raw_delta.is_empty() {
            return Cow::Borrowed("");
        }
        if !held && !raw_delta.as_bytes().contains(&b'\r') {
            return Cow::Borrowed(raw_delta);
        }
        let mut s = raw_delta;
        let mut out = String::with_capacity(raw_delta.len() + usize::from(held));
        if held {
            out.push('\n');
            s = s.strip_prefix('\n').unwrap_or(s);
        }
        let buf = self.streams.entry(key.clone()).or_default();
        if let Some(rest) = s.strip_suffix('\r') {
            buf.held_cr = true;
            s = rest;
        } else {
            buf.held_cr = false;
        }
        if s.as_bytes().contains(&b'\r') {
            out.push_str(&s.replace("\r\n", "\n").replace('\r', "\n"));
        } else {
            out.push_str(s);
        }
        Cow::Owned(out)
    }

    fn collect_flush_batch(
        &mut self,
        ts_ms: f64,
        force_key: Option<(&str, ChunkKind)>,
    ) -> Vec<StagedChunkWrite> {
        self.streams
            .iter_mut()
            .filter_map(|(key, buf)| {
                let b = buf.unsaved_bytes;
                if b == 0 {
                    return None;
                }
                let age = ts_ms - buf.first_unsaved_ms.unwrap_or(ts_ms);
                let forced = force_key.is_some_and(|(fr, fk)| fr == key.0 && fk == key.1);
                (forced
                    || b >= WAL_FLUSH_BYTES_HARD
                    || (b > WAL_FLUSH_BYTES_SAFE && age >= WAL_PIGGYBACK_AGE_MS))
                    .then(|| emit_stream_chunk(key, buf))
                    .flatten()
            })
            .collect()
    }

    pub fn on_chunk<'a>(
        &mut self,
        run_id: &str,
        kind: ChunkKind,
        raw_delta: &'a str,
        ts_ms: f64,
    ) -> (Cow<'a, str>, Vec<StagedChunkWrite>) {
        let key = (run_id.to_owned(), kind);
        let normalized = self.normalize_delta(&key, raw_delta);
        if !normalized.is_empty() {
            let buf = self.streams.entry(key.clone()).or_default();
            if buf.unsaved_bytes == 0 {
                buf.first_unsaved_ms = Some(ts_ms);
            }
            buf.unsaved.push(normalized.as_ref().to_owned());
            buf.unsaved_bytes = buf.unsaved_bytes.saturating_add(normalized.len());
        }
        let cur_b = self.streams.get(&key).map_or(0, |b| b.unsaved_bytes);
        let should_flush = cur_b >= WAL_FLUSH_BYTES_HARD
            || self.streams.values().any(|b| {
                b.unsaved_bytes > WAL_FLUSH_BYTES_SAFE
                    && (ts_ms - b.first_unsaved_ms.unwrap_or(ts_ms)) >= WAL_FLUSH_AGE_MS_THRESHOLD
            });
        let batch = if should_flush {
            let force = (cur_b > WAL_FLUSH_BYTES_SAFE).then_some((run_id, kind));
            self.collect_flush_batch(ts_ms, force)
        } else {
            Vec::new()
        };
        (normalized, batch)
    }

    pub fn on_tick(&mut self, ts_ms: f64) -> Vec<StagedChunkWrite> {
        let trigger = self.streams.iter().find_map(|(k, b)| {
            let age = ts_ms - b.first_unsaved_ms.unwrap_or(ts_ms);
            (b.unsaved_bytes >= WAL_FLUSH_BYTES_HARD
                || (b.unsaved_bytes > WAL_FLUSH_BYTES_SAFE && age >= WAL_TICK_AGE_MS_THRESHOLD))
                .then(|| k.clone())
        });
        match trigger {
            Some((rid, kind)) => self.collect_flush_batch(ts_ms, Some((&rid, kind))),
            None => Vec::new(),
        }
    }

    pub fn finish(
        &mut self,
        run_id: &str,
        kind: ChunkKind,
        ts_ms: f64,
    ) -> (Option<&'static str>, Vec<StagedChunkWrite>) {
        let key = (run_id.to_owned(), kind);
        let mut tail = None;
        if let Some(buf) = self.streams.get_mut(&key)
            && std::mem::take(&mut buf.held_cr)
        {
            tail = Some("\n");
            buf.unsaved.push("\n".to_owned());
            buf.unsaved_bytes = buf.unsaved_bytes.saturating_add(1);
        }
        let batch = if self.streams.get(&key).is_some_and(|b| b.unsaved_bytes > 0) {
            self.collect_flush_batch(ts_ms, Some((run_id, kind)))
        } else {
            Vec::new()
        };
        if let Some(buf) = self.streams.get_mut(&key) {
            buf.unsaved.clear();
            buf.unsaved_bytes = 0;
            buf.first_unsaved_ms = None;
        }
        (tail, batch)
    }

    /// Re-stages a batch rejected by a saturated writer queue at the front of each stream's
    /// buffer in sequence order, preserving contiguity and restoring unsaved byte totals.
    pub fn restage_batch(&mut self, batch: Vec<StagedChunkWrite>, ts_ms: f64) {
        let mut grouped: HashMap<StreamKey, Vec<String>> = HashMap::new();
        for item in batch {
            let key = (item.run_id, item.kind);
            if !item.payload.is_empty() {
                grouped.entry(key.clone()).or_default().push(item.payload);
            }
            let buf = self.streams.entry(key).or_default();
            buf.next_seq = buf.next_seq.saturating_sub(1);
        }
        for (key, mut restaged) in grouped {
            let added: usize = restaged.iter().map(String::len).sum();
            let buf = self.streams.entry(key).or_default();
            restaged.extend(std::mem::take(&mut buf.unsaved));
            buf.unsaved = restaged;
            buf.unsaved_bytes = buf.unsaved_bytes.saturating_add(added);
            buf.first_unsaved_ms = Some(buf.first_unsaved_ms.map_or(ts_ms, |p| p.min(ts_ms)));
        }
    }

    #[must_use]
    pub fn total_unsaved_bytes(&self) -> usize {
        self.streams
            .values()
            .map(|b| b.unsaved_bytes)
            .fold(0, usize::saturating_add)
    }

    /// Forces every stream with unsaved bytes into a flush batch (used for hard-threshold
    /// blocking fallback under writer queue saturation).
    pub fn drain_all(&mut self, _ts_ms: f64) -> Vec<StagedChunkWrite> {
        self.streams
            .iter_mut()
            .filter_map(|(k, b)| emit_stream_chunk(k, b))
            .collect()
    }
}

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
