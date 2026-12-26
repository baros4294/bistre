//! Bounded streaming ring buffer with deterministic delta coalescing and backpressure.
//!
//! Shared by `bistre-daemon` event streaming and client/FFI consumers so high-frequency token
//! bursts coalesce in-place without unbounded heap growth or per-chunk allocations.

use crate::{EngineEvent, StreamChunk};

/// Default maximum ring slot capacity before backpressure evicts oldest streamed-only deltas.
pub const DEFAULT_STREAM_RING_SLOTS: usize = 256;
/// Default maximum estimated payload bytes held in the ring (`512 KiB`).
pub const DEFAULT_STREAM_RING_BYTES: usize = 512 * 1024;
/// Maximum byte length of a single coalesced delta chunk (`64 KiB`).
pub const MAX_COALESCED_CHUNK_BYTES: usize = 64 * 1024;
/// Idle slot retention threshold; empty rings shrink back to this capacity on idle ticks.
const IDLE_RING_SLOTS: usize = 32;

/// Outcome of pushing an event into [`StreamingEventRing`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RingPushOutcome {
    /// Appended into a ring slot without eviction.
    Enqueued,
    /// Coalesced in-place into the tail `DeltaBatch` or `ThinkingDelta` slot.
    Coalesced,
    /// Evicted one or more oldest streamed-only delta/thinking slots to stay within bounds.
    EvictedStreamed(usize),
    /// Ring is saturated with non-evictable durable events; caller should flush or signal lag.
    FullDurable,
}

#[derive(Debug)]
struct RingEntry {
    event: EngineEvent,
    approx_bytes: usize,
}

/// Bounded ring buffer for [`EngineEvent`] streams with in-place coalescing for contiguous
/// `DeltaBatch` and `ThinkingDelta` bursts and deterministic backpressure.
#[derive(Debug)]
pub struct StreamingEventRing {
    slots: Vec<Option<RingEntry>>,
    head: usize,
    len: usize,
    max_slots: usize,
    max_bytes: usize,
    buffered_bytes: usize,
    dropped_streamed: u64,
}

impl Default for StreamingEventRing {
    fn default() -> Self {
        Self::new(DEFAULT_STREAM_RING_SLOTS, DEFAULT_STREAM_RING_BYTES)
    }
}

impl StreamingEventRing {
    /// Creates a bounded ring holding at most `max_slots` entries and `max_bytes` payload bytes.
    #[must_use]
    pub fn new(max_slots: usize, max_bytes: usize) -> Self {
        let cap = max_slots.max(2);
        let bytes = max_bytes.max(1024);
        Self {
            slots: Vec::new(),
            head: 0,
            len: 0,
            max_slots: cap,
            max_bytes: bytes,
            buffered_bytes: 0,
            dropped_streamed: 0,
        }
    }

    /// Number of queued events currently in the ring.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.len
    }

    /// Returns `true` when no events are queued.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Approximate payload bytes currently retained in the ring.
    #[must_use]
    pub const fn buffered_bytes(&self) -> usize {
        self.buffered_bytes
    }

    /// Total number of streamed-only delta/thinking events evicted under backpressure.
    #[must_use]
    pub const fn dropped_streamed(&self) -> u64 {
        self.dropped_streamed
    }

    /// Current allocated slot capacity of the backing ring storage.
    #[must_use]
    pub const fn allocated_slots(&self) -> usize {
        self.slots.capacity()
    }

    /// Pushes `event` into the ring, coalescing contiguous `DeltaBatch` / `ThinkingDelta`
    /// bursts in-place and applying deterministic backpressure when full.
    pub fn push(&mut self, event: EngineEvent) -> RingPushOutcome {
        let added_bytes = approx_event_bytes(&event);
        if self.try_coalesce_tail(&event, added_bytes) {
            return RingPushOutcome::Coalesced;
        }
        let mut evicted = 0_usize;
        while self.len >= self.max_slots
            || (self.len > 0 && self.buffered_bytes.saturating_add(added_bytes) > self.max_bytes)
        {
            if !self.evict_oldest_streamed() {
                if event.is_streamed_only() {
                    self.dropped_streamed = self.dropped_streamed.saturating_add(1);
                    return RingPushOutcome::EvictedStreamed(evicted.saturating_add(1));
                }
                return RingPushOutcome::FullDurable;
            }
            evicted = evicted.saturating_add(1);
        }
        self.ensure_capacity_for_push();
        let cap = self.slots.len();
        let tail_idx = (self.head + self.len) % cap;
        if let Some(slot) = self.slots.get_mut(tail_idx) {
            *slot = Some(RingEntry {
                event,
                approx_bytes: added_bytes,
            });
            self.len += 1;
            self.buffered_bytes = self.buffered_bytes.saturating_add(added_bytes);
        }
        if evicted > 0 {
            RingPushOutcome::EvictedStreamed(evicted)
        } else {
            RingPushOutcome::Enqueued
        }
    }

    /// Pops the oldest event in FIFO order.
    pub fn pop_front(&mut self) -> Option<EngineEvent> {
        if self.len == 0 || self.slots.is_empty() {
            return None;
        }
        let cap = self.slots.len();
        let entry = self.slots.get_mut(self.head)?.take()?;
        self.head = (self.head + 1) % cap;
        self.len -= 1;
        self.buffered_bytes = self.buffered_bytes.saturating_sub(entry.approx_bytes);
        if self.len == 0 {
            self.head = 0;
            self.buffered_bytes = 0;
        }
        Some(entry.event)
    }

    /// Releases excess backing slot storage when the ring is empty so idle streams stay compact.
    pub fn shrink_if_idle(&mut self) {
        if self.len == 0 && self.slots.capacity() > IDLE_RING_SLOTS {
            self.slots = Vec::new();
            self.head = 0;
        }
    }

    fn tail_entry_mut(&mut self) -> Option<&mut RingEntry> {
        if self.len == 0 || self.slots.is_empty() {
            return None;
        }
        let cap = self.slots.len();
        let idx = (self.head + self.len - 1) % cap;
        self.slots.get_mut(idx)?.as_mut()
    }

    fn try_coalesce_tail(&mut self, incoming: &EngineEvent, added_bytes: usize) -> bool {
        if self.buffered_bytes.saturating_add(added_bytes) > self.max_bytes {
            return false;
        }
        let Some(tail) = self.tail_entry_mut() else {
            return false;
        };
        match (&mut tail.event, incoming) {
            (
                EngineEvent::DeltaBatch {
                    thread_id: tail_tid,
                    chunks: tail_chunks,
                },
                EngineEvent::DeltaBatch { thread_id, chunks },
            ) if tail_tid == thread_id => {
                if !can_coalesce_chunks(tail_chunks, chunks) {
                    return false;
                }
                let delta_bytes = merge_chunks(tail_chunks, chunks);
                tail.approx_bytes = tail.approx_bytes.saturating_add(delta_bytes);
                self.buffered_bytes = self.buffered_bytes.saturating_add(delta_bytes);
                true
            }
            (
                EngineEvent::ThinkingDelta {
                    thread_id: tail_thread,
                    node_id: tail_node,
                    delta: tail_delta,
                },
                EngineEvent::ThinkingDelta {
                    thread_id,
                    node_id,
                    delta,
                },
            ) if tail_thread == thread_id
                && tail_node == node_id
                && tail_delta.len().saturating_add(delta.len()) <= MAX_COALESCED_CHUNK_BYTES =>
            {
                tail_delta.push_str(delta);
                tail.approx_bytes = tail.approx_bytes.saturating_add(delta.len());
                self.buffered_bytes = self.buffered_bytes.saturating_add(delta.len());
                true
            }
            _ => false,
        }
    }

    fn evict_oldest_streamed(&mut self) -> bool {
        if self.len == 0 || self.slots.is_empty() {
            return false;
        }
        let cap = self.slots.len();
        let mut found_offset = None;
        for offset in 0..self.len {
            let idx = (self.head + offset) % cap;
            if let Some(Some(entry)) = self.slots.get(idx)
                && entry.event.is_streamed_only()
            {
                found_offset = Some(offset);
                break;
            }
        }
        let Some(offset) = found_offset else {
            return false;
        };
        let remove_idx = (self.head + offset) % cap;
        if let Some(removed) = self.slots.get_mut(remove_idx).and_then(Option::take) {
            self.buffered_bytes = self.buffered_bytes.saturating_sub(removed.approx_bytes);
            self.dropped_streamed = self.dropped_streamed.saturating_add(1);
        }
        for shift in offset..self.len.saturating_sub(1) {
            let dst = (self.head + shift) % cap;
            let src = (self.head + shift + 1) % cap;
            let next_val = self.slots.get_mut(src).and_then(Option::take);
            if let Some(slot) = self.slots.get_mut(dst) {
                *slot = next_val;
            }
        }
        self.len -= 1;
        if self.len == 0 {
            self.head = 0;
            self.buffered_bytes = 0;
        }
        true
    }

    fn ensure_capacity_for_push(&mut self) {
        if self.len < self.slots.len() {
            return;
        }
        let current = self.slots.len();
        let next_cap = if current == 0 {
            self.max_slots.clamp(2, IDLE_RING_SLOTS)
        } else {
            current.saturating_mul(2).min(self.max_slots)
        };
        let mut next = Vec::with_capacity(next_cap);
        for offset in 0..self.len {
            let idx = (self.head + offset) % current;
            next.push(self.slots.get_mut(idx).and_then(Option::take));
        }
        next.resize_with(next_cap, || None);
        self.slots = next;
        self.head = 0;
    }
}

fn can_coalesce_chunks(tail: &[StreamChunk], incoming: &[StreamChunk]) -> bool {
    let tail_bytes: usize = tail.iter().map(|c| c.text_delta.len()).sum();
    let incoming_bytes: usize = incoming.iter().map(|c| c.text_delta.len()).sum();
    tail_bytes.saturating_add(incoming_bytes) <= MAX_COALESCED_CHUNK_BYTES
        && tail.len().saturating_add(incoming.len()) <= 64
}

fn merge_chunks(tail: &mut Vec<StreamChunk>, incoming: &[StreamChunk]) -> usize {
    let mut added = 0_usize;
    for chunk in incoming {
        if let Some(last) = tail.last_mut()
            && last.node_id == chunk.node_id
        {
            last.text_delta.push_str(&chunk.text_delta);
            added = added.saturating_add(chunk.text_delta.len());
        } else {
            added = added
                .saturating_add(chunk.node_id.len())
                .saturating_add(chunk.text_delta.len());
            tail.push(chunk.clone());
        }
    }
    added
}

fn approx_event_bytes(event: &EngineEvent) -> usize {
    match event {
        EngineEvent::DeltaBatch { thread_id, chunks } => thread_id.len().saturating_add(
            chunks
                .iter()
                .map(|c| c.node_id.len().saturating_add(c.text_delta.len()))
                .sum(),
        ),
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => thread_id
            .len()
            .saturating_add(node_id.len())
            .saturating_add(delta.len()),
        EngineEvent::NodeCommitted { node } => node
            .id
            .len()
            .saturating_add(node.thread_id.len())
            .saturating_add(node.content.len())
            .saturating_add(node.provider_meta_json.as_ref().map_or(0, String::len)),
        EngineEvent::ToolExecutionUpdated {
            output_text,
            diff_text,
            arguments_json,
            ..
        } => output_text
            .len()
            .saturating_add(arguments_json.len())
            .saturating_add(diff_text.as_ref().map_or(0, String::len))
            .saturating_add(128),
        _ => 128,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn delta(tid: &str, nid: &str, text: &str) -> EngineEvent {
        EngineEvent::DeltaBatch {
            thread_id: tid.to_owned(),
            chunks: vec![StreamChunk {
                node_id: nid.to_owned(),
                text_delta: text.to_owned(),
            }],
        }
    }

    #[test]
    fn coalesces_delta_and_thinking_bursts_in_place() {
        let mut ring = StreamingEventRing::new(8, 128 * 1024);
        assert_eq!(
            ring.push(delta("t1", "n1", "hel")),
            RingPushOutcome::Enqueued
        );
        assert_eq!(
            ring.push(delta("t1", "n1", "lo")),
            RingPushOutcome::Coalesced
        );
        assert_eq!(ring.len(), 1);
        assert_eq!(ring.pop_front(), Some(delta("t1", "n1", "hello")));

        let th1 = EngineEvent::ThinkingDelta {
            thread_id: "t1".into(),
            node_id: "n1".into(),
            delta: "step ".into(),
        };
        let th2 = EngineEvent::ThinkingDelta {
            thread_id: "t1".into(),
            node_id: "n1".into(),
            delta: "one".into(),
        };
        assert_eq!(ring.push(th1), RingPushOutcome::Enqueued);
        assert_eq!(ring.push(th2), RingPushOutcome::Coalesced);
        assert_eq!(ring.len(), 1);
        assert_eq!(
            ring.pop_front(),
            Some(EngineEvent::ThinkingDelta {
                thread_id: "t1".into(),
                node_id: "n1".into(),
                delta: "step one".into(),
            })
        );
    }

    #[test]
    fn wrap_around_preserves_fifo_order_and_shrinks_when_idle() {
        let mut ring = StreamingEventRing::new(64, 128 * 1024);
        for i in 0..48_u32 {
            let ev = EngineEvent::SteeringQueueChanged {
                thread_id: format!("t{i}"),
                pending_count: i,
            };
            assert_eq!(ring.push(ev), RingPushOutcome::Enqueued);
        }
        assert!(ring.allocated_slots() > IDLE_RING_SLOTS);
        for i in 0..24_u32 {
            assert_eq!(
                ring.pop_front(),
                Some(EngineEvent::SteeringQueueChanged {
                    thread_id: format!("t{i}"),
                    pending_count: i,
                })
            );
        }
        for i in 48..72_u32 {
            let ev = EngineEvent::SteeringQueueChanged {
                thread_id: format!("t{i}"),
                pending_count: i,
            };
            assert_eq!(ring.push(ev), RingPushOutcome::Enqueued);
        }
        for i in 24..72_u32 {
            assert_eq!(
                ring.pop_front(),
                Some(EngineEvent::SteeringQueueChanged {
                    thread_id: format!("t{i}"),
                    pending_count: i,
                })
            );
        }
        assert!(ring.is_empty());
        ring.shrink_if_idle();
        assert_eq!(ring.allocated_slots(), 0);
    }

    #[test]
    fn backpressure_evicts_streamed_deltas_and_preserves_durable_events() {
        let mut ring = StreamingEventRing::new(3, 128 * 1024);
        assert_eq!(ring.push(delta("t1", "n1", "a")), RingPushOutcome::Enqueued);
        assert_eq!(
            ring.push(EngineEvent::RunStarted {
                thread_id: "t1".into(),
                node_id: "n1".into(),
            }),
            RingPushOutcome::Enqueued
        );
        assert_eq!(ring.push(delta("t2", "n2", "b")), RingPushOutcome::Enqueued);
        let outcome = ring.push(EngineEvent::RunFinished {
            thread_id: "t1".into(),
            node_id: "n1".into(),
            cancelled: false,
            failed: false,
        });
        assert_eq!(outcome, RingPushOutcome::EvictedStreamed(1));
        assert_eq!(ring.dropped_streamed(), 1);
        assert_eq!(
            ring.pop_front(),
            Some(EngineEvent::RunStarted {
                thread_id: "t1".into(),
                node_id: "n1".into(),
            })
        );
        assert_eq!(ring.pop_front(), Some(delta("t2", "n2", "b")));
        assert_eq!(
            ring.pop_front(),
            Some(EngineEvent::RunFinished {
                thread_id: "t1".into(),
                node_id: "n1".into(),
                cancelled: false,
                failed: false,
            })
        );
    }
}
