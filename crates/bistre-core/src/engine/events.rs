//! Explicit handling for engine event broadcasts and best-effort bookkeeping writes.
//!
//! `let _ =` is banned (`AGENTS.md` §2, `just guard`); these helpers name *why* an outcome may be
//! ignored and make every non-fatal failure visible in the trace log.

use crate::tool_spill::{err_internal, err_invalid};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, EngineEvent};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

/// Broadcasts `ev`. A broadcast send fails only when no UI is subscribed, which is not an error.
pub(crate) fn emit(events_tx: &broadcast::Sender<EngineEvent>, ev: EngineEvent) {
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
    if events_tx.send(ev).is_err() {
        tracing::trace!("engine event had no subscribers");
    }
}

/// Appends `ev` to the durable per-thread event log, then broadcasts it. A failed append is
/// logged with its diagnostic key; the live UI still receives the event.
pub(crate) fn emit_logged(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: Option<String>,
    ev: EngineEvent,
) {
    note_write(
        "engine_event_log",
        storage.append_engine_event_log(thread_id, &ev),
    );
    emit(events_tx, ev);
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

/// Broadcasts a `DiagnosticRaised` event.
pub(crate) fn emit_diag(
    events_tx: &broadcast::Sender<EngineEvent>,
    key: DiagnosticKey,
    detail_code: Option<String>,
) {
    emit(
        events_tx,
        EngineEvent::DiagnosticRaised { key, detail_code },
    );
}

/// Appends and broadcasts a `DiagnosticRaised` event for an optional thread.
pub(crate) fn emit_diag_logged(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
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

/// Constructs an `InvalidInput` error with a detail message.
pub(crate) fn invalid_input(detail: impl Into<String>) -> BistreError {
    err_invalid(detail)
}

/// Constructs an `InternalError` error with a detail message.
pub(crate) fn internal_err(detail: impl Into<String>) -> BistreError {
    err_internal(detail)
}
