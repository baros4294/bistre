//! Explicit handling for engine event broadcasts and best-effort bookkeeping writes.
//!
//! `let _ =` is banned (`AGENTS.md` §2, `just guard`); these helpers name *why* an outcome may be
//! ignored and make every non-fatal failure visible in the trace log.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, EngineEvent};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

/// Constructs a typed [`BistreError`] carrying a diagnostic detail token.
#[inline]
pub(crate) fn diag_err(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

#[inline]
pub(crate) fn err_sync(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::SyncFailed, detail)
}

#[inline]
pub(crate) fn err_ota_integrity(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::OtaIntegrityFailed, detail)
}

#[inline]
pub(crate) fn err_stream(detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, detail)
}

pub(crate) fn io_err(detail: &str) -> impl Fn(std::io::Error) -> BistreError + '_ {
    move |err| {
        tracing::warn!(error = %err, detail, "io operation failed");
        crate::err_internal(detail)
    }
}

#[inline]
pub(crate) fn json_str<'a>(v: &'a serde_json::Value, k: &str) -> Option<&'a str> {
    v.get(k).and_then(serde_json::Value::as_str)
}

#[inline]
pub(crate) fn json_trimmed<'a>(v: &'a serde_json::Value, k: &str) -> Option<&'a str> {
    json_str(v, k).map(str::trim).filter(|s| !s.is_empty())
}

#[inline]
pub(crate) fn json_bool(v: &serde_json::Value, k: &str) -> Option<bool> {
    v.get(k).and_then(serde_json::Value::as_bool)
}

#[inline]
pub(crate) fn json_u64(v: &serde_json::Value, k: &str) -> Option<u64> {
    v.get(k).and_then(serde_json::Value::as_u64)
}

#[inline]
pub(crate) fn json_arr<'a>(
    v: &'a serde_json::Value,
    k: &str,
) -> Option<&'a Vec<serde_json::Value>> {
    v.get(k).and_then(serde_json::Value::as_array)
}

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
