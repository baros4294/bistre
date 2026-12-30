//! Explicit handling for engine event broadcasts and best-effort bookkeeping writes.
//!
//! `let _ =` is banned (`AGENTS.md` §2, `just check`); these helpers name *why* an outcome may be
//! ignored and make every non-fatal failure visible in the trace log.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRecord, NodeRole,
};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

/// Internal engine broadcast envelope pairing an [`EngineEvent`] with its exact persisted
/// `engine_events_log` cursor when durability succeeded.
///
/// Fields are private so invalid pairings (such as a cursor attached to a streamed-only event or
/// cursor `0`) are unrepresentable on the internal event bus.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BroadcastEvent {
    event: EngineEvent,
    persisted_cursor: Option<u64>,
}

impl BroadcastEvent {
    /// Wraps a live (unpersisted or best-effort-failed) event with no persisted cursor.
    #[must_use]
    pub const fn live(event: EngineEvent) -> Self {
        Self {
            event,
            persisted_cursor: None,
        }
    }

    /// Wraps an event paired with its exact persisted storage cursor (`>= 1`).
    /// Non-persisted event variants or cursor `0` collapse to `None`.
    #[must_use]
    pub const fn persisted(event: EngineEvent, cursor: u64) -> Self {
        let persisted_cursor = if event.may_be_persisted() && cursor > 0 {
            Some(cursor)
        } else {
            None
        };
        Self {
            event,
            persisted_cursor,
        }
    }

    /// Wraps an event paired with an optional persisted storage cursor.
    #[must_use]
    pub const fn with_cursor(event: EngineEvent, cursor: Option<u64>) -> Self {
        match cursor {
            Some(c) => Self::persisted(event, c),
            None => Self::live(event),
        }
    }

    /// Borrows the inner [`EngineEvent`].
    #[must_use]
    pub const fn event(&self) -> &EngineEvent {
        &self.event
    }

    /// Returns the exact persisted `engine_events_log` cursor if this event was persisted.
    #[must_use]
    pub const fn persisted_cursor(&self) -> Option<u64> {
        self.persisted_cursor
    }

    /// Consumes the envelope, returning `(event, persisted_cursor)`.
    #[must_use]
    pub fn into_parts(self) -> (EngineEvent, Option<u64>) {
        (self.event, self.persisted_cursor)
    }

    /// Consumes the envelope, returning the inner [`EngineEvent`].
    #[must_use]
    pub fn into_event(self) -> EngineEvent {
        self.event
    }
}

/// Thin projection receiver over the engine event broadcast bus.
///
/// External consumers receive plain [`EngineEvent`] values via [`Self::recv`] and
/// [`Self::try_recv`], while `daemon_events` reads the full [`BroadcastEvent`] envelope via
/// `recv_envelope` / `try_recv_envelope` without maintaining a second broadcast channel.
#[derive(Debug)]
pub struct EngineEventReceiver {
    inner: EventReceiverInner,
}

#[derive(Debug)]
enum EventReceiverInner {
    Broadcast(broadcast::Receiver<BroadcastEvent>),
    Plain(broadcast::Receiver<EngineEvent>),
}

impl EngineEventReceiver {
    /// Wraps an internal [`BroadcastEvent`] broadcast receiver.
    #[must_use]
    pub(crate) const fn from_broadcast(rx: broadcast::Receiver<BroadcastEvent>) -> Self {
        Self {
            inner: EventReceiverInner::Broadcast(rx),
        }
    }

    /// Wraps a plain [`EngineEvent`] broadcast receiver (such as `LocalIpcEngine`).
    #[must_use]
    pub const fn from_plain(rx: broadcast::Receiver<EngineEvent>) -> Self {
        Self {
            inner: EventReceiverInner::Plain(rx),
        }
    }

    /// Receives the next [`EngineEvent`], stripping internal cursor metadata.
    pub async fn recv(&mut self) -> Result<EngineEvent, broadcast::error::RecvError> {
        match &mut self.inner {
            EventReceiverInner::Broadcast(rx) => rx.recv().await.map(BroadcastEvent::into_event),
            EventReceiverInner::Plain(rx) => rx.recv().await,
        }
    }

    /// Attempts to receive a buffered [`EngineEvent`] without awaiting.
    pub fn try_recv(&mut self) -> Result<EngineEvent, broadcast::error::TryRecvError> {
        match &mut self.inner {
            EventReceiverInner::Broadcast(rx) => rx.try_recv().map(BroadcastEvent::into_event),
            EventReceiverInner::Plain(rx) => rx.try_recv(),
        }
    }

    /// Creates a new receiver subscribed to the same underlying broadcast channel.
    #[must_use]
    pub fn resubscribe(&self) -> Self {
        match &self.inner {
            EventReceiverInner::Broadcast(rx) => Self::from_broadcast(rx.resubscribe()),
            EventReceiverInner::Plain(rx) => Self::from_plain(rx.resubscribe()),
        }
    }

    /// Receives the next [`BroadcastEvent`] preserving its persisted cursor metadata.
    #[cfg(feature = "daemon-server")]
    pub(crate) async fn recv_envelope(
        &mut self,
    ) -> Result<BroadcastEvent, broadcast::error::RecvError> {
        match &mut self.inner {
            EventReceiverInner::Broadcast(rx) => rx.recv().await,
            EventReceiverInner::Plain(rx) => rx.recv().await.map(BroadcastEvent::live),
        }
    }

    /// Attempts to receive a buffered [`BroadcastEvent`] without awaiting.
    #[cfg(feature = "daemon-server")]
    pub(crate) fn try_recv_envelope(
        &mut self,
    ) -> Result<BroadcastEvent, broadcast::error::TryRecvError> {
        match &mut self.inner {
            EventReceiverInner::Broadcast(rx) => rx.try_recv(),
            EventReceiverInner::Plain(rx) => rx.try_recv().map(BroadcastEvent::live),
        }
    }
}

/// Broadcasts `EngineEvent::DiagnosticRaised`.
pub(crate) fn emit_diag(
    events_tx: &broadcast::Sender<BroadcastEvent>,
    key: DiagnosticKey,
    detail_code: Option<String>,
) {
    emit(
        events_tx,
        EngineEvent::DiagnosticRaised { key, detail_code },
    );
}

/// Constructs a `NodeRecord` from explicit fields.
pub(crate) fn make_node(
    ids: (String, &str, Option<String>),
    role: NodeRole,
    content: String,
    provider_meta_json: Option<String>,
    created_at_ms: i64,
) -> NodeRecord {
    NodeRecord {
        id: ids.0,
        thread_id: ids.1.to_owned(),
        parent_id: ids.2,
        role,
        content,
        provider_meta_json,
        created_at_ms,
    }
}

/// Broadcasts `ev` paired with its optional persisted storage cursor.
pub(crate) fn emit_with_cursor(
    events_tx: &broadcast::Sender<BroadcastEvent>,
    ev: EngineEvent,
    persisted_cursor: Option<u64>,
) {
    if let EngineEvent::DiagnosticRaised { key, detail_code } = &ev {
        crate::diag_log::record(
            "warn",
            "diag",
            &format!(
                "key={} detail={}",
                key.as_key(),
                detail_code.as_deref().unwrap_or("")
            ),
        );
    }
    if events_tx
        .send(BroadcastEvent::with_cursor(ev, persisted_cursor))
        .is_err()
    {
        tracing::trace!("engine event had no subscribers");
    }
}

/// Broadcasts `ev` without a persisted cursor. A broadcast send fails only when no UI is
/// subscribed, which is not an error.
pub(crate) fn emit(events_tx: &broadcast::Sender<BroadcastEvent>, ev: EngineEvent) {
    emit_with_cursor(events_tx, ev, None);
}

/// Appends `ev` to the durable per-thread event log, then broadcasts it paired with the persisted
/// cursor. A failed append is logged with its diagnostic key; the live UI still receives the event.
pub(crate) fn emit_logged(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<BroadcastEvent>,
    thread_id: Option<String>,
    ev: EngineEvent,
) {
    let cursor = note_write(
        "engine_event_log",
        storage.append_engine_event_log(thread_id, &ev),
    );
    emit_with_cursor(events_tx, ev, cursor);
}

/// Records the failure of a best-effort bookkeeping write (run checkpoints, step records, draft
/// clears) whose loss never corrupts canonical history. Returns the value on success.
pub(crate) fn note_write<T>(what: &'static str, result: BistreResult<T>) -> Option<T> {
    match result {
        Ok(value) => Some(value),
        Err(err) => {
            tracing::warn!(
                what,
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "best-effort write failed"
            );
            None
        }
    }
}

/// Converts a pure parse or integer-conversion `Result` to `Option` when failure is expected.
pub(crate) fn ok_opt<T, E>(res: Result<T, E>) -> Option<T> {
    match res {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

/// Appends and broadcasts a `DiagnosticRaised` event for an optional thread.
pub(crate) fn emit_diag_logged(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<BroadcastEvent>,
    thread_id: Option<String>,
    key: DiagnosticKey,
    detail_code: Option<String>,
) {
    emit_logged(
        storage,
        events_tx,
        thread_id,
        EngineEvent::DiagnosticRaised { key, detail_code },
    );
}

/// Logs a non-fatal `BistreError` at `WARN` level with its diagnostic key and detail code.
pub(crate) fn warn_err(err: &BistreError, msg: &str) {
    tracing::warn!(
        key = err.key.as_key(),
        detail = err.detail_code.as_deref().unwrap_or(""),
        "{msg}"
    );
}

/// Logs a non-fatal `BistreError` at `DEBUG` level with its diagnostic key and detail code.
pub(crate) fn debug_err(err: &BistreError, msg: &str) {
    tracing::debug!(
        key = err.key.as_key(),
        detail = err.detail_code.as_deref().unwrap_or(""),
        "{msg}"
    );
}

/// Converts a `Result` to `Option`, invoking `on_err` on failure.
pub(crate) fn ok_or_log<T, E>(res: Result<T, E>, on_err: impl FnOnce(E)) -> Option<T> {
    match res {
        Ok(val) => Some(val),
        Err(err) => {
            on_err(err);
            None
        }
    }
}

/// Converts a `BistreResult` to `Option`, logging non-fatal failures at `WARN` level.
pub(crate) fn ok_or_warn<T>(res: BistreResult<T>, msg: &str) -> Option<T> {
    ok_or_log(res, |err| warn_err(&err, msg))
}

/// Converts a `BistreResult` to `Option`, logging non-fatal failures at `DEBUG` level.
pub(crate) fn ok_or_debug<T>(res: BistreResult<T>, msg: &str) -> Option<T> {
    ok_or_log(res, |err| debug_err(&err, msg))
}
