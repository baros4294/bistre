//! Thin FFI boundary: runtime lifecycle, single JSON RPC dispatch over
//! IPC-only desktop transport (`bistre-ipc-client`) or opt-in `in-process-engine` (`bistre-core`),
//! zero-copy streaming deltas, binary audio/checkpoint blobs, Markdown AST projection,
//! and Linux desktop helpers.

use bistre_protocol::{DiagnosticKey, ProviderDialect};
use serde_json::{Value, json};

#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
use crate::state::ActiveEngine;
use crate::state::{
    LIFECYCLE_LOCK, OpenedEngine, cancel_event_subscribers, current_engine, current_event_stream,
    ffi_err, install_engine, open_engine, open_engine_with_boot_snapshot, retire_engine,
};

mod action_stream;
mod display_frame;
mod event_bin;
mod projection;
pub mod runtime_handler;
mod shell_state;
mod stream;
pub use action_stream::{
    parse_action_trigger_bin, project_branch_compare_bin, query_action_stream_bin,
};
pub use display_frame::{
    project_diff_frame_bin, project_display_frame_bin, project_markdown_plain_text,
    stream_projector_create, stream_projector_destroy, stream_projector_push_bin,
    stream_projector_reset,
};
#[cfg(test)]
pub(crate) use projection::project_node_json;
pub(crate) use projection::{needs_ui_projection, project_agent_run_json, project_ui_response};
pub(crate) use shell_state::{
    hydrate_shell_reducers_assistants, hydrate_shell_reducers_provider_upsert,
    hydrate_shell_reducers_providers, hydrate_shell_reducers_runs, hydrate_shell_reducers_settings,
    hydrate_shell_reducers_thread_remove, hydrate_shell_reducers_thread_upsert,
    hydrate_shell_reducers_threads,
};
#[cfg(feature = "in-process-engine")]
pub(crate) use shell_state::{hydrate_shell_reducers_boot, hydrate_shell_reducers_thread};
#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
pub(crate) use shell_state::{
    hydrate_shell_reducers_projected_boot, hydrate_shell_reducers_projected_thread,
};
pub use shell_state::{
    shell_reducer_create, shell_reducer_destroy, shell_reducer_dispatch_bin,
    shell_reducer_snapshot_bin,
};
pub(crate) use stream::pump_event_stream;
#[cfg(test)]
pub(crate) use stream::{
    buffer_deltas_with, buffer_thinking_with, encode_event_frame, flush_pending_with,
};

/// Event frame pushed to Flutter: hot 16 ms text/thinking deltas and hot engine events bypass JSON encoding.
/// `kind`: `0` = delta, `1` = thinking, `2` = json (`text` holds serialized `EngineEvent`),
/// `3` = lagged, `4` = binary (`payload` holds compact little-endian hot `EngineEvent`).
#[derive(Debug, Clone)]
pub struct EventFrame {
    pub kind: u8,
    pub thread_id: String,
    pub node_id: String,
    pub text: String,
    pub payload: Vec<u8>,
}

impl EventFrame {
    pub(crate) const fn delta(thread_id: String, node_id: String, text_delta: String) -> Self {
        Self {
            kind: 0,
            thread_id,
            node_id,
            text: text_delta,
            payload: Vec::new(),
        }
    }

    pub(crate) const fn thinking(thread_id: String, node_id: String, delta: String) -> Self {
        Self {
            kind: 1,
            thread_id,
            node_id,
            text: delta,
            payload: Vec::new(),
        }
    }

    pub(crate) const fn json(payload: String) -> Self {
        Self {
            kind: 2,
            thread_id: String::new(),
            node_id: String::new(),
            text: payload,
            payload: Vec::new(),
        }
    }

    pub(crate) const fn lagged() -> Self {
        Self {
            kind: 3,
            thread_id: String::new(),
            node_id: String::new(),
            text: String::new(),
            payload: Vec::new(),
        }
    }

    pub(crate) const fn binary(payload: Vec<u8>) -> Self {
        Self {
            kind: 4,
            thread_id: String::new(),
            node_id: String::new(),
            text: String::new(),
            payload,
        }
    }
}

/// Files or raw PNG bytes retrieved from the Linux clipboard.
#[derive(Debug, Clone)]
pub struct ClipboardAttachments {
    pub files: Vec<String>,
    pub png: Option<Vec<u8>>,
}

pub(crate) async fn init_runtime_with<F, Fut>(open_fn: F) -> Result<String, String>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Result<OpenedEngine, String>>,
{
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    if let Err(err) = retire_engine().await {
        tracing::warn!(error = %err, "ignoring prior engine retirement error during init_runtime");
    }
    let opened = open_fn().await?;
    match opened.engine.health_json().await {
        Ok(health) => {
            install_engine(opened);
            Ok(health)
        }
        Err(err) => {
            if let Err(shutdown_err) = opened.engine.shutdown().await {
                tracing::warn!(
                    error = %ffi_err(shutdown_err),
                    "failed candidate engine shutdown error after health check failure"
                );
            }
            drop(opened);
            Err(ffi_err(err))
        }
    }
}

/// Initializes the local Rust engine or connects to `bistre-daemon`, returning `AppHealthSnapshot` JSON.
pub async fn init_runtime(data_dir: String, vault_key: Option<Vec<u8>>) -> Result<String, String> {
    init_runtime_with(|| open_engine(&data_dir, vault_key)).await
}

/// Initializes the local Rust engine or connects to `bistre-daemon` via a single `ipc_mux_boot`
/// handshake, returning the compact little-endian `BootSnapshotBytes` in one FFI call.
pub async fn init_and_boot_snapshot_bin(
    data_dir: String,
    vault_key: Option<Vec<u8>>,
    node_window_limit: usize,
) -> Result<Vec<u8>, String> {
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    if let Err(err) = retire_engine().await {
        tracing::warn!(error = %err, "ignoring prior engine retirement error during init_and_boot_snapshot_bin");
    }
    let (opened, boot_bytes) =
        open_engine_with_boot_snapshot(&data_dir, vault_key, node_window_limit).await?;
    install_engine(opened);
    Ok(boot_bytes)
}

/// Reclaims idle SQLite page/reader caches (in-process engine) and returns freed native heap
/// pages to the OS allocator (`mallopt(M_PURGE)` on Android, `malloc_trim(0)` on glibc Linux).
pub async fn reclaim_idle_memory() -> Result<(), String> {
    #[cfg(feature = "in-process-engine")]
    if let Some(engine) = crate::state::current_in_process_direct() {
        bistre_core::task_spawn::spawn_blocking_erased(move || {
            engine.storage().reclaim_idle_memory()
        })
        .await
        .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
        .map_err(ffi_err)?;
    }
    #[cfg(not(feature = "in-process-engine"))]
    std::future::ready(()).await;
    crate::reclaim_allocator_memory();
    Ok(())
}

/// Shuts down the active engine (checkpoints SQLite WAL in-process; detaches from daemon).
pub async fn shutdown_runtime() -> Result<(), String> {
    let _lifecycle = LIFECYCLE_LOCK.lock().await;
    retire_engine().await
}

/// Dispatches any `EngineClient` RPC method by name with positional JSON array arguments.
pub async fn rpc_call(method: String, params_json: String) -> Result<String, String> {
    current_engine()?
        .call_rpc_json(&method, &params_json)
        .await
        .map_err(ffi_err)
}

/// Dispatches hot-path projection and snapshot RPCs returning compact little-endian binary payloads.
pub async fn rpc_call_bin(method: String, params_json: String) -> Result<Vec<u8>, String> {
    current_engine()?
        .call_rpc_bin(&method, &params_json)
        .await
        .map_err(ffi_err)
}

/// Synthesizes text to raw audio bytes without base64 round-trip across FFI.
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
pub async fn get_checkpoint_blob(checkpoint_id: String) -> Result<Option<Vec<u8>>, String> {
    current_engine()?
        .get_checkpoint_blob(checkpoint_id)
        .await
        .map_err(ffi_err)
}

/// Transcribes a desktop dictation WAV clip without base64 round-trip across FFI.
pub async fn transcribe_dictation_audio(wav_bytes: Vec<u8>) -> Result<String, String> {
    current_engine()?
        .transcribe_dictation_audio(wav_bytes)
        .await
        .map_err(ffi_err)
}

/// Resets the IPC relaunch circuit-breaker budget and wakes the event-stream supervisor
/// immediately without tearing down the active engine.
pub fn reconnect_event_stream() -> Result<(), String> {
    current_engine()?.reconnect_event_stream();
    Ok(())
}

/// Cancels any active `subscribe_events` stream task immediately without waiting for the next event.
pub fn unsubscribe_events() -> Result<(), String> {
    cancel_event_subscribers();
    Ok(())
}

/// Streams engine events to a callback with 16 ms contiguous `DeltaBatch` coalescing and generation cancellation.
pub async fn subscribe_events_with(emit: impl FnMut(EventFrame) -> bool) -> Result<(), String> {
    let stream = current_event_stream()?;
    pump_event_stream(stream, emit).await;
    Ok(())
}

/// Every API format with its default server URL and chat endpoint path (JSON array).
#[must_use]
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
#[must_use]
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
#[must_use]
pub fn resolve_provider_endpoint_json(dialect: &str, base_url: &str) -> String {
    let r = bistre_protocol::resolve_endpoint(ProviderDialect::parse(dialect), base_url);
    json!({ "chat_url": r.chat_url, "models_url": r.models_url }).to_string()
}

/// The built-in chat-title prompt shown while the user's override is empty.
#[must_use]
pub fn default_title_prompt() -> String {
    bistre_protocol::DEFAULT_TITLE_PROMPT.to_owned()
}

/// Dispatches Linux desktop helper actions (`pick_folder`, `notify`, `open_*`, `speak_*`).
pub async fn linux_host_call(action: String, args_json: String) -> Result<String, String> {
    let args: Value = serde_json::from_str(&args_json)
        .map_err(|_| format!("{}:args", DiagnosticKey::InvalidInput.as_key()))?;
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        match current_engine()? {
            ActiveEngine::Ipc(client) => {
                let out = client
                    .linux_host_call(action, args)
                    .await
                    .map_err(ffi_err)?;
                Ok(out.to_string())
            }
            #[cfg(test)]
            ActiveEngine::TestStub(_) => Err(DiagnosticKey::InvalidInput.as_key().to_owned()),
        }
    }
    #[cfg(feature = "desktop-in-process")]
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
                bistre_core::desktop_helpers::notify(
                    str_arg("title"),
                    str_arg("body"),
                    sound,
                    str_arg("urgency"),
                )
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
        not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))),
        not(feature = "desktop-in-process")
    ))]
    {
        drop((action, args));
        std::future::ready(Err(format!(
            "{}:desktop_host_disabled",
            DiagnosticKey::InvalidInput.as_key()
        )))
        .await
    }
}

/// Plays a short RIFF/WAVE clip on Linux through `pw-play`, `paplay`, or `aplay`.
pub async fn linux_play_wav_bytes(wav_bytes: Vec<u8>) -> Result<bool, String> {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        match current_engine()? {
            ActiveEngine::Ipc(client) => client
                .linux_play_wav_bytes(&wav_bytes)
                .await
                .map_err(ffi_err),
            #[cfg(test)]
            ActiveEngine::TestStub(_) => Err(DiagnosticKey::InvalidInput.as_key().to_owned()),
        }
    }
    #[cfg(feature = "desktop-in-process")]
    {
        bistre_core::desktop_helpers::play_wav_bytes(&wav_bytes)
            .await
            .map_err(ffi_err)
    }
    #[cfg(all(
        not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))),
        not(feature = "desktop-in-process")
    ))]
    {
        drop(wav_bytes);
        std::future::ready(Err(format!(
            "{}:desktop_host_disabled",
            DiagnosticKey::InvalidInput.as_key()
        )))
        .await
    }
}

/// Reads copied files or raw PNG bytes from the Linux clipboard.
pub async fn linux_clipboard_attachments() -> Result<ClipboardAttachments, String> {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        match current_engine()? {
            ActiveEngine::Ipc(client) => {
                let (files, png) = client
                    .linux_clipboard_attachments()
                    .await
                    .map_err(ffi_err)?;
                Ok(ClipboardAttachments { files, png })
            }
            #[cfg(test)]
            ActiveEngine::TestStub(_) => Err(DiagnosticKey::InvalidInput.as_key().to_owned()),
        }
    }
    #[cfg(feature = "desktop-in-process")]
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
        not(all(any(windows, target_os = "linux"), not(feature = "in-process-engine"))),
        not(feature = "desktop-in-process")
    ))]
    {
        std::future::ready(Err(format!(
            "{}:desktop_host_disabled",
            DiagnosticKey::InvalidInput.as_key()
        )))
        .await
    }
}

#[cfg(test)]
mod contract_tests;
