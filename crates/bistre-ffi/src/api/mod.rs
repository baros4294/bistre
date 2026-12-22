//! Thin `flutter_rust_bridge` v2 boundary: runtime lifecycle, single JSON RPC dispatch over
//! IPC-only desktop transport (`bistre-ipc-client`) or opt-in `in-process-engine` (`bistre-core`),
//! zero-copy streaming deltas, binary audio/checkpoint blobs, and Linux desktop helpers.

use bistre_protocol::{
    DiagnosticKey, EngineEvent, ProviderDialect, SequencedEngineEvent, StreamChunk,
};
use flutter_rust_bridge::frb;
use serde_json::{Value, json};
use tokio::sync::broadcast::error::{RecvError, TryRecvError};

use crate::frb_generated::StreamSink;
#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
use crate::state::ActiveEngine;
use crate::state::{
    LIFECYCLE_LOCK, current_engine, current_event_stream, ffi_err, install_engine, open_engine,
    retire_engine, wait_shutdown,
};

mod projection;
pub mod runtime_handler;
pub(crate) use projection::{project_agent_run_json, project_node_json, project_ui_response};

/// Event frame pushed to Flutter: hot 16 ms text/thinking deltas bypass JSON encoding.
/// `kind`: `0` = delta, `1` = thinking, `2` = json (`text` holds serialized `EngineEvent`), `3` = lagged.
#[frb]
#[derive(Debug, Clone)]
pub struct EventFrame {
    pub kind: u8,
    pub thread_id: String,
    pub node_id: String,
    pub text: String,
}

impl EventFrame {
    const fn delta(thread_id: String, node_id: String, text_delta: String) -> Self {
        Self {
            kind: 0,
            thread_id,
            node_id,
            text: text_delta,
        }
    }

    const fn thinking(thread_id: String, node_id: String, delta: String) -> Self {
        Self {
            kind: 1,
            thread_id,
            node_id,
            text: delta,
        }
    }

    const fn json(payload: String) -> Self {
        Self {
            kind: 2,
            thread_id: String::new(),
            node_id: String::new(),
            text: payload,
        }
    }

    const fn lagged() -> Self {
        Self {
            kind: 3,
            thread_id: String::new(),
            node_id: String::new(),
            text: String::new(),
        }
    }
}

/// Files or raw PNG bytes retrieved from the Linux clipboard.
#[frb]
#[derive(Debug, Clone)]
pub struct ClipboardAttachments {
    pub files: Vec<String>,
    pub png: Option<Vec<u8>>,
}

/// Initializes the local Rust engine or connects to `bistre-daemon`, returning `AppHealthSnapshot` JSON.
#[frb]
pub async fn init_runtime(data_dir: String, vault_key: Option<Vec<u8>>) -> Result<String, String> {
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    retire_engine().await?;
    let engine = open_engine(&data_dir, vault_key).await?;
    install_engine(engine.clone());
    engine.health_json().await.map_err(ffi_err)
}

/// Shuts down the active engine (checkpoints SQLite WAL in-process; detaches from daemon).
#[frb]
pub async fn shutdown_runtime() -> Result<(), String> {
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    retire_engine().await
}

/// Dispatches any `EngineClient` RPC method by name with positional JSON array arguments.
#[frb]
pub async fn rpc_call(method: String, params_json: String) -> Result<String, String> {
    let engine = current_engine()?;
    let params: Value = serde_json::from_str(&params_json)
        .map_err(|_| format!("{}:rpc_params", DiagnosticKey::InvalidInput.as_key()))?;
    let mut result = engine.call_raw(&method, params).await.map_err(ffi_err)?;
    project_ui_response(&method, &mut result);
    serde_json::to_string(&result).map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())
}

/// Synthesizes text to raw audio bytes without base64 round-trip across FFI.
#[frb]
pub async fn synthesize_speech(
    provider_id: String,
    model_id: String,
    text: String,
    voice: Option<String>,
) -> Result<Vec<u8>, String> {
    current_engine()?
        .synthesize_speech(provider_id, model_id, text, voice)
        .await
        .map_err(ffi_err)
}

/// Fetches raw pre-image bytes for one workspace checkpoint without base64 round-trip across FFI.
#[frb]
pub async fn get_checkpoint_blob(checkpoint_id: String) -> Result<Option<Vec<u8>>, String> {
    current_engine()?
        .get_checkpoint_blob(checkpoint_id)
        .await
        .map_err(ffi_err)
}

/// Transcribes a desktop dictation WAV clip without base64 round-trip across FFI.
#[frb]
pub async fn transcribe_dictation_audio(wav_bytes: Vec<u8>) -> Result<String, String> {
    current_engine()?
        .transcribe_dictation_audio(wav_bytes)
        .await
        .map_err(ffi_err)
}

/// Resets the IPC relaunch circuit-breaker budget and wakes the event-stream supervisor
/// immediately without tearing down the active engine.
#[frb]
pub async fn reconnect_event_stream() -> Result<(), String> {
    current_engine()?.reconnect_event_stream();
    Ok(())
}

/// Streams engine events to Dart with 16 ms contiguous `DeltaBatch` coalescing and shutdown cancellation.
#[frb]
pub async fn subscribe_events(sink: StreamSink<EventFrame>) -> Result<(), String> {
    let (mut rx, mut shutdown_rx) = current_event_stream()?;
    let mut pending: Option<(String, String, String)> = None;
    loop {
        let next = tokio::select! {
            biased;
            () = wait_shutdown(&mut shutdown_rx) => break,
            item = rx.recv() => item,
        };
        match next {
            Ok(SequencedEngineEvent {
                event: EngineEvent::DeltaBatch { thread_id, chunks },
                ..
            }) => {
                if !buffer_deltas(&mut pending, &thread_id, chunks, &sink) {
                    break;
                }
                let mut trailing = None;
                let mut lagged = false;
                loop {
                    match rx.try_recv() {
                        Ok(SequencedEngineEvent {
                            event: EngineEvent::DeltaBatch { thread_id, chunks },
                            ..
                        }) => {
                            if !buffer_deltas(&mut pending, &thread_id, chunks, &sink) {
                                return Ok(());
                            }
                        }
                        Ok(other) => {
                            trailing = Some(other);
                            break;
                        }
                        Err(TryRecvError::Lagged(_)) => {
                            lagged = true;
                            break;
                        }
                        Err(TryRecvError::Empty | TryRecvError::Closed) => break,
                    }
                }
                if lagged {
                    pending = None;
                    if sink.add(EventFrame::lagged()).is_err() {
                        break;
                    }
                    continue;
                }
                if !flush_pending(&mut pending, &sink) {
                    break;
                }
                if let Some(other) = trailing
                    && !send_event(other, &sink)
                {
                    break;
                }
            }
            Ok(other) => {
                if !flush_pending(&mut pending, &sink) || !send_event(other, &sink) {
                    break;
                }
            }
            Err(RecvError::Lagged(_)) => {
                pending = None;
                if sink.add(EventFrame::lagged()).is_err() {
                    break;
                }
            }
            Err(RecvError::Closed) => break,
        }
    }
    Ok(())
}

/// Every API format with its default server URL and chat endpoint path (JSON array).
#[frb(sync)]
pub fn provider_dialect_descriptors_json() -> String {
    let items: Vec<Value> = ProviderDialect::ALL
        .into_iter()
        .map(|d| {
            json!({
                "id": d.as_str(),
                "default_base_url": d.default_base_url(),
                "endpoint_path": d.default_endpoint_path(),
                "requires_api_key": d.requires_api_key(),
            })
        })
        .collect();
    Value::Array(items).to_string()
}

/// Curated static provider presets with canonical URLs, API-key flags, and offline icon slugs.
#[frb(sync)]
pub fn provider_presets_json() -> String {
    let items: Vec<Value> = bistre_protocol::PROVIDER_PRESETS
        .into_iter()
        .map(|p| {
            json!({
                "name": p.name,
                "dialect": p.dialect.as_str(),
                "default_base_url": p.default_base_url,
                "requires_api_key": p.requires_api_key,
                "icon_slug": p.icon_slug,
            })
        })
        .collect();
    Value::Array(items).to_string()
}

/// Resolves a provider's chat and models URLs exactly as outbound requests build them (JSON).
#[frb(sync)]
pub fn resolve_provider_endpoint_json(dialect: String, base_url: String) -> String {
    let r = bistre_protocol::resolve_endpoint(ProviderDialect::parse(&dialect), &base_url);
    json!({ "chat_url": r.chat_url, "models_url": r.models_url }).to_string()
}

/// The built-in chat-title prompt shown while the user's override is empty.
#[frb(sync)]
pub fn default_title_prompt() -> String {
    bistre_protocol::DEFAULT_TITLE_PROMPT.to_owned()
}

/// Dispatches Linux desktop helper actions (`pick_folder`, `notify`, `open_*`, `speak_*`).
#[frb]
pub async fn linux_host_call(action: String, args_json: String) -> Result<String, String> {
    let args: Value = serde_json::from_str(&args_json)
        .map_err(|_| format!("{}:args", DiagnosticKey::InvalidInput.as_key()))?;
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        let ActiveEngine::Ipc(client) = current_engine()?;
        let out = client
            .linux_host_call(action, args)
            .await
            .map_err(ffi_err)?;
        Ok(out.to_string())
    }
    #[cfg(feature = "in-process-engine")]
    {
        let str_arg = |k: &str| args.get(k).and_then(Value::as_str).unwrap_or_default();
        let out = match action.as_str() {
            "pick_folder" => json!(
                bistre_core::desktop_helpers::pick_folder(str_arg("title"))
                    .await
                    .map_err(ffi_err)?
            ),
            "notify" => {
                let sound = args
                    .get("play_sound")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                bistre_core::desktop_helpers::notify(str_arg("title"), str_arg("body"), sound)
                    .await
                    .map_err(ffi_err)?;
                Value::Null
            }
            "open_file" => {
                bistre_core::desktop_helpers::open_file(str_arg("path"))
                    .await
                    .map_err(ffi_err)?;
                Value::Null
            }
            "open_web_link" => {
                bistre_core::desktop_helpers::open_web_link(str_arg("url"))
                    .await
                    .map_err(ffi_err)?;
                Value::Null
            }
            "open_folder" => {
                bistre_core::desktop_helpers::open_folder(str_arg("path"))
                    .await
                    .map_err(ffi_err)?;
                Value::Null
            }
            "speak_text_aloud" => json!(
                bistre_core::desktop_helpers::speak_text_aloud(str_arg("text"))
                    .await
                    .map_err(ffi_err)?
            ),
            "stop_speaking" => {
                bistre_core::desktop_helpers::stop_speaking();
                Value::Null
            }
            _ => {
                return Err(format!(
                    "{}:unknown_linux_action",
                    DiagnosticKey::InvalidInput.as_key()
                ));
            }
        };
        Ok(out.to_string())
    }
    #[cfg(all(
        not(any(windows, target_os = "linux")),
        not(feature = "in-process-engine")
    ))]
    {
        drop((action, args));
        Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ))
    }
}

/// Plays a short RIFF/WAVE clip on Linux through `pw-play`, `paplay`, or `aplay`.
#[frb]
pub async fn linux_play_wav_bytes(wav_bytes: Vec<u8>) -> Result<bool, String> {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        let ActiveEngine::Ipc(client) = current_engine()?;
        client
            .linux_play_wav_bytes(&wav_bytes)
            .await
            .map_err(ffi_err)
    }
    #[cfg(feature = "in-process-engine")]
    {
        bistre_core::desktop_helpers::play_wav_bytes(&wav_bytes)
            .await
            .map_err(ffi_err)
    }
    #[cfg(all(
        not(any(windows, target_os = "linux")),
        not(feature = "in-process-engine")
    ))]
    {
        drop(wav_bytes);
        Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ))
    }
}

/// Reads copied files or raw PNG bytes from the Linux clipboard.
#[frb]
pub async fn linux_clipboard_attachments() -> Result<ClipboardAttachments, String> {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        let ActiveEngine::Ipc(client) = current_engine()?;
        let (files, png) = client
            .linux_clipboard_attachments()
            .await
            .map_err(ffi_err)?;
        Ok(ClipboardAttachments { files, png })
    }
    #[cfg(feature = "in-process-engine")]
    {
        let got = bistre_core::desktop_helpers::clipboard_attachments()
            .await
            .map_err(ffi_err)?;
        Ok(ClipboardAttachments {
            files: got.files,
            png: got.png,
        })
    }
    #[cfg(all(
        not(any(windows, target_os = "linux")),
        not(feature = "in-process-engine")
    ))]
    {
        Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ))
    }
}

pub(crate) fn flush_pending_with(
    pending: &mut Option<(String, String, String)>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    if let Some((thread_id, node_id, text_delta)) = pending.take() {
        return emit(EventFrame::delta(thread_id, node_id, text_delta));
    }
    true
}

fn flush_pending(
    pending: &mut Option<(String, String, String)>,
    sink: &StreamSink<EventFrame>,
) -> bool {
    flush_pending_with(pending, &mut |frame| sink.add(frame).is_ok())
}

pub(crate) fn buffer_deltas_with(
    pending: &mut Option<(String, String, String)>,
    thread_id: &str,
    chunks: Vec<StreamChunk>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    for StreamChunk {
        node_id,
        text_delta,
    } in chunks
    {
        match pending {
            Some((t, n, buf)) if t == thread_id && *n == node_id => buf.push_str(&text_delta),
            Some(_) => {
                if let Some((t, n, buf)) =
                    pending.replace((thread_id.to_owned(), node_id, text_delta))
                    && !emit(EventFrame::delta(t, n, buf))
                {
                    return false;
                }
            }
            None => *pending = Some((thread_id.to_owned(), node_id, text_delta)),
        }
    }
    true
}

fn buffer_deltas(
    pending: &mut Option<(String, String, String)>,
    thread_id: &str,
    chunks: Vec<StreamChunk>,
    sink: &StreamSink<EventFrame>,
) -> bool {
    buffer_deltas_with(pending, thread_id, chunks, &mut |frame| {
        sink.add(frame).is_ok()
    })
}

pub(crate) fn encode_event_frame(sequenced: SequencedEngineEvent) -> Option<EventFrame> {
    let SequencedEngineEvent {
        daemon_epoch,
        event_seq,
        event,
    } = sequenced;
    match event {
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => Some(EventFrame::thinking(thread_id, node_id, delta)),
        other => match serde_json::to_value(&other) {
            Ok(mut val) => {
                if let Some(node) = val.get_mut("node") {
                    project_node_json(node);
                }
                if let Some(run) = val.get_mut("run") {
                    project_agent_run_json(run);
                }
                if let Some(obj) = val.as_object_mut() {
                    if let Some(seq) = event_seq {
                        obj.insert("event_seq".to_owned(), json!(seq));
                    }
                    if let Some(epoch) = daemon_epoch {
                        obj.insert("daemon_epoch".to_owned(), json!(epoch));
                    }
                }
                Some(EventFrame::json(val.to_string()))
            }
            Err(err) => {
                tracing::warn!(%err, "engine event serialization failed");
                None
            }
        },
    }
}

fn send_event(sequenced: SequencedEngineEvent, sink: &StreamSink<EventFrame>) -> bool {
    encode_event_frame(sequenced).is_none_or(|frame| sink.add(frame).is_ok())
}

#[cfg(test)]
mod contract_tests;
