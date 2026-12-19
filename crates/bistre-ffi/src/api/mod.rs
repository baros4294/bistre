//! Thin `flutter_rust_bridge` v2 boundary: runtime lifecycle, single JSON RPC dispatch over
//! `bistre_core::dispatch_engine_rpc`, zero-copy streaming deltas, binary audio, and Linux helpers.

use std::sync::{Arc, LazyLock, Mutex};

use bistre_core::EngineClient;
#[cfg(feature = "in-process-engine")]
use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::{
    BistreError, DiagnosticKey, EngineEvent, ProviderDialect, StreamChunk, lock_or_recover,
};
use flutter_rust_bridge::frb;
use serde_json::{Value, json};
use tokio::sync::broadcast::error::{RecvError, TryRecvError};

use crate::frb_generated::StreamSink;

pub mod runtime_handler;

static ENGINE: LazyLock<Mutex<Option<Arc<dyn EngineClient>>>> = LazyLock::new(|| Mutex::new(None));
static LIFECYCLE_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));
static WRITER_LOCK: LazyLock<Mutex<Option<bistre_core::daemon_launch::WriterLock>>> =
    LazyLock::new(|| Mutex::new(None));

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

fn ffi_err(err: BistreError) -> String {
    match err.detail_code {
        Some(detail) => format!("{}:{detail}", err.key.as_key()),
        None => err.key.as_key().to_owned(),
    }
}

fn current_engine() -> Result<Arc<dyn EngineClient>, String> {
    lock_or_recover(&ENGINE, "ffi_engine")
        .clone()
        .ok_or_else(|| DiagnosticKey::RuntimeNotInitialized.as_key().to_owned())
}

async fn retire_engine() -> Result<(), String> {
    let previous = lock_or_recover(&ENGINE, "ffi_engine").take();
    let res = match previous {
        Some(old) => old.shutdown().await.map_err(ffi_err),
        None => Ok(()),
    };
    drop(lock_or_recover(&WRITER_LOCK, "writer_lock").take());
    res
}

async fn open_engine(
    data_dir: &str,
    vault_key: Option<Vec<u8>>,
) -> Result<Arc<dyn EngineClient>, String> {
    let vault_key = vault_key.map(zeroize::Zeroizing::new);
    #[cfg(feature = "in-process-engine")]
    if let Some(bytes) = vault_key {
        let key = VaultKey::from_slice(&bytes).map_err(ffi_err)?;
        let dir = data_dir.to_owned();
        let engine = tokio::task::spawn_blocking(move || InProcessEngine::open(dir, Some(key)))
            .await
            .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
            .map_err(ffi_err)?;
        return Ok(engine as Arc<dyn EngineClient>);
    }
    #[cfg(not(feature = "in-process-engine"))]
    if vault_key.is_some() {
        return Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ));
    }
    #[cfg(any(windows, target_os = "linux"))]
    {
        let desktop = bistre_core::daemon_launch::open_desktop_engine(
            std::path::Path::new(data_dir),
            bistre_core::daemon_launch::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        let (engine, lock) = desktop.into_parts();
        *lock_or_recover(&WRITER_LOCK, "writer_lock") = lock;
        Ok(engine)
    }
    #[cfg(all(not(any(windows, target_os = "linux")), feature = "in-process-engine"))]
    {
        let key = bistre_core::vault_key::resolve_vault_key(std::path::Path::new(data_dir)).await;
        let dir = data_dir.to_owned();
        let engine = tokio::task::spawn_blocking(move || InProcessEngine::open(dir, key))
            .await
            .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
            .map_err(ffi_err)?;
        Ok(engine as Arc<dyn EngineClient>)
    }
    #[cfg(all(
        not(any(windows, target_os = "linux")),
        not(feature = "in-process-engine")
    ))]
    {
        Err(format!(
            "{}:in_process_engine_disabled:{data_dir}",
            DiagnosticKey::InvalidInput.as_key()
        ))
    }
}

/// Initializes the local Rust engine or connects to `bistre-daemon`, returning `AppHealthSnapshot` JSON.
#[frb]
pub async fn init_runtime(data_dir: String, vault_key: Option<Vec<u8>>) -> Result<String, String> {
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    retire_engine().await?;
    let engine = open_engine(&data_dir, vault_key).await?;
    *lock_or_recover(&ENGINE, "ffi_engine") = Some(Arc::clone(&engine));
    let snap = engine.health().await.map_err(ffi_err)?;
    serde_json::to_string(&snap).map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())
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
    let mut result = bistre_core::dispatch_engine_rpc(engine.as_ref(), &method, params)
        .await
        .map_err(ffi_err)?;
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

/// Transcribes a desktop dictation WAV clip without base64 round-trip across FFI.
#[frb]
pub async fn transcribe_dictation_audio(wav_bytes: Vec<u8>) -> Result<String, String> {
    current_engine()?
        .transcribe_dictation_audio(wav_bytes)
        .await
        .map_err(ffi_err)
}

/// Streams engine events to Dart with 16 ms contiguous `DeltaBatch` coalescing.
#[frb]
pub async fn subscribe_events(sink: StreamSink<EventFrame>) -> Result<(), String> {
    let mut rx = current_engine()?.subscribe_events();
    let mut pending: Option<(String, String, String)> = None;
    loop {
        match rx.recv().await {
            Ok(EngineEvent::DeltaBatch { thread_id, chunks }) => {
                if !buffer_deltas(&mut pending, &thread_id, chunks, &sink) {
                    break;
                }
                let mut trailing = None;
                let mut lagged = false;
                loop {
                    match rx.try_recv() {
                        Ok(EngineEvent::DeltaBatch { thread_id, chunks }) => {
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

/// Resolves a provider's chat and models URLs exactly as outbound requests build them (JSON).
#[frb(sync)]
pub fn resolve_provider_endpoint_json(dialect: String, base_url: String) -> String {
    let r = bistre_core::credentials::resolve_endpoint(ProviderDialect::parse(&dialect), &base_url);
    json!({ "chat_url": r.chat_url, "models_url": r.models_url }).to_string()
}

/// The built-in chat-title prompt shown while the user's override is empty.
#[frb(sync)]
pub fn default_title_prompt() -> String {
    bistre_core::utility::DEFAULT_TITLE_PROMPT.to_owned()
}

/// Dispatches Linux desktop helper actions (`pick_folder`, `notify`, `open_*`, `speak_*`).
#[frb]
pub async fn linux_host_call(action: String, args_json: String) -> Result<String, String> {
    let args: Value = serde_json::from_str(&args_json)
        .map_err(|_| format!("{}:args", DiagnosticKey::InvalidInput.as_key()))?;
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

/// Plays a short RIFF/WAVE clip on Linux through `pw-play`, `paplay`, or `aplay`.
#[frb]
pub async fn linux_play_wav_bytes(wav_bytes: Vec<u8>) -> Result<bool, String> {
    bistre_core::desktop_helpers::play_wav_bytes(&wav_bytes)
        .await
        .map_err(ffi_err)
}

/// Reads copied files or raw PNG bytes from the Linux clipboard.
#[frb]
pub async fn linux_clipboard_attachments() -> Result<ClipboardAttachments, String> {
    let got = bistre_core::desktop_helpers::clipboard_attachments()
        .await
        .map_err(ffi_err)?;
    Ok(ClipboardAttachments {
        files: got.files,
        png: got.png,
    })
}

fn flush_pending(
    pending: &mut Option<(String, String, String)>,
    sink: &StreamSink<EventFrame>,
) -> bool {
    if let Some((thread_id, node_id, text_delta)) = pending.take() {
        return sink
            .add(EventFrame::delta(thread_id, node_id, text_delta))
            .is_ok();
    }
    true
}

fn buffer_deltas(
    pending: &mut Option<(String, String, String)>,
    thread_id: &str,
    chunks: Vec<StreamChunk>,
    sink: &StreamSink<EventFrame>,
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
                    && sink.add(EventFrame::delta(t, n, buf)).is_err()
                {
                    return false;
                }
            }
            None => *pending = Some((thread_id.to_owned(), node_id, text_delta)),
        }
    }
    true
}

fn send_event(event: EngineEvent, sink: &StreamSink<EventFrame>) -> bool {
    let frame = match event {
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => EventFrame::thinking(thread_id, node_id, delta),
        other => match serde_json::to_value(&other) {
            Ok(mut val) => {
                if let Some(node) = val.get_mut("node") {
                    project_node_json(node);
                }
                if let Some(run) = val.get_mut("run") {
                    project_agent_run_json(run);
                }
                EventFrame::json(val.to_string())
            }
            Err(err) => {
                tracing::warn!(%err, "engine event serialization failed");
                return true;
            }
        },
    };
    sink.add(frame).is_ok()
}

fn project_ui_response(method: &str, value: &mut Value) {
    match method {
        "append_node"
        | "send_and_stream_reply"
        | "send_and_stream_reply_with_attachments"
        | "steer_active_run_now"
        | "edit_user_node_and_stream"
        | "edit_reply"
        | "compact_thread"
        | "rewrite_compaction_summary"
        | "translate_node" => project_node_json(value),
        "list_nodes" | "list_nodes_window" => project_array(value, project_node_json),
        "update_provider"
        | "set_provider_api_key"
        | "clear_provider_api_key"
        | "create_provider"
        | "import_provider_share_code" => project_provider_json(value),
        "list_providers" => project_array(value, project_provider_json),
        "resolve_indeterminate_run" => project_agent_run_json(value),
        "list_agent_runs" => project_array(value, project_agent_run_json),
        "list_checkpoints" => project_array(value, |item| {
            if let Some(obj) = item.as_object_mut() {
                obj.remove("pre_image_blob");
            }
        }),
        _ => {}
    }
}

fn project_array(value: &mut Value, f: fn(&mut Value)) {
    if let Some(arr) = value.as_array_mut() {
        for item in arr {
            f(item);
        }
    }
}

fn project_provider_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    let raw_dialect = obj
        .get("dialect")
        .and_then(Value::as_str)
        .unwrap_or("custom_openai");
    let dialect = match raw_dialect {
        "open_ai" | "openai" => ProviderDialect::OpenAi,
        "google_gemini" | "gemini" => ProviderDialect::GoogleGemini,
        "anthropic" => ProviderDialect::Anthropic,
        _ => ProviderDialect::CustomOpenAi,
    };
    let base_url = obj
        .get("base_url")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let is_local = bistre_core::net::is_loopback_url(base_url);
    let requires_api_key =
        dialect.requires_api_key() || bistre_protocol::dialect::is_openrouter_base(base_url);
    obj.insert(
        "dialect".to_owned(),
        Value::String(dialect.as_str().to_owned()),
    );
    obj.insert("is_local".to_owned(), Value::Bool(is_local));
    obj.insert("requires_api_key".to_owned(), Value::Bool(requires_api_key));
}

fn project_node_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    let raw_meta = obj
        .get("provider_meta_json")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let parsed_meta = raw_meta.as_deref().and_then(|s| {
        let Ok(v) = serde_json::from_str::<Value>(s) else {
            return None;
        };
        Some(v)
    });
    let interrupted = parsed_meta
        .as_ref()
        .and_then(|v| v.get("interrupted"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let truncated = parsed_meta
        .as_ref()
        .and_then(|v| v.get("truncated"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let attachments: Vec<Value> =
        bistre_core::attachments::parse_node_attachments(raw_meta.as_deref())
            .into_iter()
            .map(|a| {
                json!({
                    "name": a.name,
                    "mime_type": a.mime_type,
                    "size_bytes": a.size_bytes,
                    "blob_rel_path": a.blob_rel_path,
                })
            })
            .collect();
    let slim_meta = bistre_core::replay_policy::ui_node_meta(raw_meta.as_deref());
    obj.insert(
        "provider_meta_json".to_owned(),
        slim_meta.map_or(Value::Null, Value::String),
    );
    obj.insert("attachments".to_owned(), Value::Array(attachments));
    obj.insert("interrupted".to_owned(), Value::Bool(interrupted));
    obj.insert("truncated".to_owned(), Value::Bool(truncated));
}

fn project_agent_run_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    for (field, cap) in [
        ("partial_text_buffer", 240_usize),
        ("partial_thinking_buffer", 160_usize),
    ] {
        if let Some(s) = obj.get(field).and_then(Value::as_str) {
            let clipped: String = s.chars().take(cap).collect();
            obj.insert(field.to_owned(), Value::String(clipped));
        }
    }
}

#[cfg(test)]
mod contract_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_err_preserves_key_and_detail() {
        assert_eq!(
            ffi_err(BistreError::new(DiagnosticKey::StorageNotFound)),
            "diag.storage.not_found"
        );
        assert_eq!(
            ffi_err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "bg_task_limit_reached"
            )),
            "diag.validation.invalid_input:bg_task_limit_reached"
        );
    }

    #[test]
    fn project_provider_adds_local_and_api_key_flags() {
        let mut val = json!({
            "dialect": "open_ai",
            "base_url": "http://127.0.0.1:11434/v1",
        });
        project_provider_json(&mut val);
        assert_eq!(val.get("dialect").and_then(Value::as_str), Some("openai"));
        assert_eq!(val.get("is_local").and_then(Value::as_bool), Some(true));
        assert_eq!(
            val.get("requires_api_key").and_then(Value::as_bool),
            Some(true)
        );
    }

    #[test]
    fn project_agent_run_caps_preview_buffers() {
        let mut val = json!({
            "partial_text_buffer": "a".repeat(400),
            "partial_thinking_buffer": "b".repeat(400),
        });
        project_agent_run_json(&mut val);
        assert_eq!(
            val.get("partial_text_buffer")
                .and_then(Value::as_str)
                .map(str::len),
            Some(240)
        );
        assert_eq!(
            val.get("partial_thinking_buffer")
                .and_then(Value::as_str)
                .map(str::len),
            Some(160)
        );
    }
}
