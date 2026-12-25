//! Pure in-memory streaming chunk coalescer with CRLF normalization and group-commit staging.

use std::borrow::Cow;
use std::collections::HashMap;

pub const WAL_FLUSH_BYTES_HARD: usize = 65_536;
const WAL_FLUSH_BYTES_SAFE: usize = 1_024;
const WAL_FLUSH_AGE_MS_THRESHOLD: f64 = 235.0;
const WAL_TICK_AGE_MS_THRESHOLD: f64 = 200.0;
const WAL_PIGGYBACK_AGE_MS: f64 = 125.0;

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

    pub fn drain_all(&mut self, _ts_ms: f64) -> Vec<StagedChunkWrite> {
        self.streams
            .iter_mut()
            .filter_map(|(k, b)| emit_stream_chunk(k, b))
            .collect()
    }
}
