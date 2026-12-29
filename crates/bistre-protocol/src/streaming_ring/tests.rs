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

#[test]
fn full_durable_ring_rejects_new_durable_and_drops_incoming_streamed() {
    let mut ring = StreamingEventRing::new(2, 128 * 1024);
    for i in 0..2_u32 {
        assert_eq!(
            ring.push(EngineEvent::SteeringQueueChanged {
                thread_id: format!("t{i}"),
                pending_count: i,
            }),
            RingPushOutcome::Enqueued
        );
    }
    assert_eq!(
        ring.push(EngineEvent::SteeringQueueChanged {
            thread_id: "t2".into(),
            pending_count: 2,
        }),
        RingPushOutcome::FullDurable
    );
    assert_eq!(
        ring.push(delta("t1", "n1", "drop-me")),
        RingPushOutcome::EvictedStreamed(1)
    );
    assert_eq!(ring.dropped_streamed(), 1);
    assert_eq!(ring.len(), 2);
}
