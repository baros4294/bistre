//! Fail-closed Computer use (desktop) and Phone use (Android) tool contract and host-action
//! broker (Spec 04 & Spec 06).
//!
//! Safety invariants:
//! - Off by default (`settings.ui_prefs.computerUseEnabled == true` required to expose the tool).
//! - Never exposed to sub-agents, read-only Plan mode, or Write mode.
//! - Every single call requires explicit user approval (never auto-approved by preset, tool-allow
//!   policy, or `ApproveForThread`).
//! - All inputs are parsed and bounded at the boundary (`text <= 4,000` chars, `key <= 64` chars,
//!   coordinates `0..=16_384`, scroll delta `-10_000..=10_000`).
//! - Screenshots returned by the host stay strictly in memory for the immediate next model step
//!   and are never persisted to SQLite or disk.

use std::{
    borrow::Cow,
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use crate::providers::AtomicStopSignal;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, ToolRiskTier, lock_or_recover,
};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use serde_json::Value;
#[cfg(test)]
use serde_json::json;
use tokio::sync::{broadcast, oneshot};
use uuid::Uuid;

use crate::{events::emit, tools::ToolExecutionOutput};

/// Maximum characters accepted by the `type` action.
pub(crate) const MAX_TYPE_CHARS: usize = 4_000;
/// Maximum byte length accepted by the `key` chord action.
pub(crate) const MAX_KEY_LEN: usize = 64;
/// Maximum coordinate value accepted on either axis.
pub(crate) const MAX_COORD: i64 = 16_384;
/// Maximum absolute scroll delta accepted on either axis.
pub(crate) const MAX_SCROLL_DELTA: i64 = 10_000;
/// Maximum concurrent in-flight host-action requests.
const MAX_PENDING_HOST_ACTIONS: usize = 16;
/// Maximum time to wait for the native host bridge to finish one action.
const HOST_ACTION_TIMEOUT: Duration = Duration::from_mins(1);
/// Maximum base64 screenshot bytes kept transiently for the next turn (`2 MiB`).
pub(crate) const MAX_TRANSIENT_SCREENSHOT_B64_BYTES: usize = 2 * 1024 * 1024;

/// Strictly validated `computer_use` action parsed from tool arguments.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub(crate) enum ComputerUseAction {
    Screenshot,
    Click {
        x: i64,
        y: i64,
    },
    DoubleClick {
        x: i64,
        y: i64,
    },
    RightClick {
        x: i64,
        y: i64,
    },
    Move {
        x: i64,
        y: i64,
    },
    Type {
        text: String,
    },
    Key {
        key: String,
    },
    Scroll {
        x: i64,
        y: i64,
        delta_x: i64,
        delta_y: i64,
    },
}

bistre_protocol::impl_tagged_deserialize!(
    ComputerUseAction,
    tag = "action",
    variants = {
        Screenshot => "screenshot",
        Click => "click" { x: i64, y: i64 },
        DoubleClick => "double_click" { x: i64, y: i64 },
        RightClick => "right_click" { x: i64, y: i64 },
        Move => "move" { x: i64, y: i64 },
        Type => "type" { text: String },
        Key => "key" { key: String },
        Scroll => "scroll" { x: i64, y: i64, #[default] delta_x: i64, #[default] delta_y: i64 },
    }
);

impl ComputerUseAction {
    fn validate(mut self) -> BistreResult<Self> {
        let check_xy = |x: i64, y: i64| -> BistreResult<()> {
            if !(0..=MAX_COORD).contains(&x) || !(0..=MAX_COORD).contains(&y) {
                return Err(crate::tool_spill::err_invalid("coord_out_of_bounds"));
            }
            Ok(())
        };
        match &mut self {
            Self::Screenshot => {}
            Self::Click { x, y }
            | Self::DoubleClick { x, y }
            | Self::RightClick { x, y }
            | Self::Move { x, y } => check_xy(*x, *y)?,
            Self::Type { text } => {
                if text.is_empty() || text.chars().count() > MAX_TYPE_CHARS {
                    return Err(crate::tool_spill::err_invalid("text_out_of_bounds"));
                }
                if text
                    .chars()
                    .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
                {
                    return Err(crate::tool_spill::err_invalid("control_chars_forbidden"));
                }
            }
            Self::Key { key } => {
                let trimmed = key.trim();
                if trimmed.is_empty() {
                    return Err(crate::tool_spill::err_invalid("missing_key"));
                }
                if trimmed.len() > MAX_KEY_LEN || !trimmed.bytes().all(|b| b.is_ascii_graphic()) {
                    return Err(crate::tool_spill::err_invalid("key_out_of_bounds"));
                }
                if trimmed.len() != key.len() {
                    *key = trimmed.to_owned();
                }
            }
            Self::Scroll {
                x,
                y,
                delta_x,
                delta_y,
            } => {
                check_xy(*x, *y)?;
                if !(-MAX_SCROLL_DELTA..=MAX_SCROLL_DELTA).contains(delta_x)
                    || !(-MAX_SCROLL_DELTA..=MAX_SCROLL_DELTA).contains(delta_y)
                {
                    return Err(crate::tool_spill::err_invalid("scroll_out_of_bounds"));
                }
            }
        }
        Ok(self)
    }
}

/// Parses and validates untrusted JSON tool arguments into a [`ComputerUseAction`].
pub(crate) fn parse_action(args: &Value) -> BistreResult<ComputerUseAction> {
    ComputerUseAction::deserialize(args)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_computer_action"))?
        .validate()
}

/// Returns `true` only when `kv_meta["settings.ui_prefs"]` explicitly enables `computerUseEnabled`.
/// Fails closed (`false`) on missing or unreadable preferences.
pub(crate) fn is_computer_use_enabled(storage: &StorageHandle) -> bool {
    crate::catalog::settings_import_guard::read_ui_pref_bool(
        storage,
        crate::catalog::settings_import_guard::UI_PREF_COMPUTER_USE_ENABLED,
    )
}

fn build_computer_use_def(description: &str) -> crate::agent_tools::WireFunctionDef {
    let schema = format!(
        r#"{{"type":"object","properties":{{"action":{{"type":"string","enum":["screenshot","click","double_click","right_click","move","type","key","scroll"]}},"x":{{"type":"integer","minimum":0,"maximum":{MAX_COORD}}},"y":{{"type":"integer","minimum":0,"maximum":{MAX_COORD}}},"text":{{"type":"string","maxLength":{MAX_TYPE_CHARS}}},"key":{{"type":"string","maxLength":{MAX_KEY_LEN}}},"delta_x":{{"type":"integer","minimum":-{MAX_SCROLL_DELTA},"maximum":{MAX_SCROLL_DELTA}}},"delta_y":{{"type":"integer","minimum":-{MAX_SCROLL_DELTA},"maximum":{MAX_SCROLL_DELTA}}}}},"required":["action"]}}"#
    );
    crate::tools::dispatch::parse_tool_def("computer_use", description, &schema)
}

static COMPUTER_USE_DESKTOP_SCHEMA: std::sync::LazyLock<crate::agent_tools::WireFunctionDef> =
    std::sync::LazyLock::new(|| {
        build_computer_use_def(
            "Computer use: inspect or interact with the desktop screen (screenshot, click, double_click, right_click, move, type, key chords, scroll). Every call requires explicit user approval.",
        )
    });

static COMPUTER_USE_ANDROID_SCHEMA: std::sync::LazyLock<crate::agent_tools::WireFunctionDef> =
    std::sync::LazyLock::new(|| {
        build_computer_use_def(
            "Phone use: inspect or interact with the Android screen via Accessibility (screenshot, click, double_click, right_click, move, type, key including back/home/recents/notifications, scroll). Every call requires explicit user approval.",
        )
    });

/// Canonical tool definition for `computer_use` (adapts wording for Android Phone use).
pub(crate) fn computer_use_schema(is_android: bool) -> crate::agent_tools::WireFunctionDef {
    if is_android {
        COMPUTER_USE_ANDROID_SCHEMA.clone()
    } else {
        COMPUTER_USE_DESKTOP_SCHEMA.clone()
    }
}

/// Result returned by the native platform host bridge over FFI (`respond_host_action`).
#[derive(Debug, Clone)]
pub(crate) struct HostActionResponse {
    pub ok: bool,
    pub output_text: String,
    /// Optional transient PNG screenshot (base64, never stored to SQLite or disk).
    pub image_base64: Option<String>,
}

#[derive(Serialize)]
struct TermuxShellAction<'a> {
    action: &'static str,
    command: &'a str,
    work_dir: Option<Cow<'a, str>>,
    timeout_secs: u64,
}

/// Ensures a pending host-action slot is removed from `HostActionBroker::pending` on every exit
/// path, including when an outer `tokio::select!` drops `send_host_action` on run cancellation.
struct PendingHostActionGuard<'a> {
    pending: &'a Mutex<HashMap<String, oneshot::Sender<HostActionResponse>>>,
    request_id: String,
}

impl Drop for PendingHostActionGuard<'_> {
    fn drop(&mut self) {
        lock_or_recover(self.pending, "host_actions").remove(&self.request_id);
    }
}

/// Coordinates pending host-bridge requests and ephemeral per-run screenshots.
#[derive(Debug, Default)]
pub(crate) struct HostActionBroker {
    pending: Mutex<HashMap<String, oneshot::Sender<HostActionResponse>>>,
    transient_screenshots: Mutex<HashMap<String, Vec<String>>>,
}

impl HostActionBroker {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Delivers the native host response for `request_id`. Returns `false` if no waiter exists.
    pub(crate) fn deliver(&self, request_id: &str, response: HostActionResponse) -> bool {
        let tx = lock_or_recover(&self.pending, "host_actions").remove(request_id);
        tx.is_some_and(|sender| sender.send(response).is_ok())
    }

    /// Consumes any transient screenshots queued for `run_id` so they appear only on the next turn.
    pub(crate) fn take_transient_screenshots(&self, run_id: &str) -> Vec<String> {
        lock_or_recover(&self.transient_screenshots, "transient_screenshots")
            .remove(run_id)
            .unwrap_or_default()
    }

    /// Drops any transient screenshots left behind when `run_id` finishes or cancels.
    pub(crate) fn clear_run(&self, run_id: &str) {
        lock_or_recover(&self.transient_screenshots, "transient_screenshots").remove(run_id);
    }

    /// Sends one host-bridge action JSON payload and waits for its response, racing run
    /// cancellation and `timeout`.
    async fn send_host_action(
        &self,
        events_tx: &broadcast::Sender<EngineEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        action_json: String,
        timeout: Duration,
    ) -> BistreResult<HostActionResponse> {
        let request_id = format!("host_{}", Uuid::now_v7());
        let (tx, rx) = oneshot::channel();
        {
            let mut map = lock_or_recover(&self.pending, "host_actions");
            map.retain(|_, sender| !sender.is_closed());
            if map.len() >= MAX_PENDING_HOST_ACTIONS {
                return Err(crate::tool_spill::err_internal("too_many_host_actions"));
            }
            map.insert(request_id.clone(), tx);
        }
        let _pending_guard = PendingHostActionGuard {
            pending: &self.pending,
            request_id: request_id.clone(),
        };

        emit(
            events_tx,
            EngineEvent::HostActionRequested {
                request_id,
                thread_id: thread_id.to_owned(),
                run_id: run_id.to_owned(),
                action_json,
            },
        );

        let waited = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                return Err(crate::tool_spill::err_stream("cancelled"));
            }
            res = tokio::time::timeout(timeout, rx) => res,
        };

        let response = match waited {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => {
                return Err(crate::tool_spill::err_internal("host_bridge_disconnected"));
            }
            Err(_) => {
                return Err(crate::tool_spill::err_internal("host_action_timeout"));
            }
        };

        if cancel_flag.is_stopped() {
            return Err(crate::tool_spill::err_stream("cancelled"));
        }

        Ok(response)
    }

    /// Emits `EngineEvent::HostActionRequested` for an Android Termux shell command and returns
    /// bounded output (Spec 04 / Spec 06).
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit run context and command bounds keep Android Termux shell dispatch testable."
    )]
    pub(crate) async fn execute_termux_shell(
        &self,
        events_tx: &broadcast::Sender<EngineEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        command: &str,
        work_dir: Option<&std::path::Path>,
        timeout_secs: u64,
    ) -> BistreResult<ToolExecutionOutput> {
        let cmd = command.trim();
        if cmd.is_empty() || cmd.chars().count() > 16_384 {
            return Err(crate::tool_spill::err_invalid("invalid_shell_command"));
        }
        let clamped_secs = timeout_secs.clamp(1, 300);
        let wd = work_dir.map(std::path::Path::to_string_lossy);
        let action_json = serde_json::to_string(&TermuxShellAction {
            action: "termux_shell",
            command: cmd,
            work_dir: wd,
            timeout_secs: clamped_secs,
        })
        .map_err(|_| BistreError::new(DiagnosticKey::InvalidInput))?;
        let response = self
            .send_host_action(
                events_tx,
                cancel_flag,
                thread_id,
                run_id,
                action_json,
                Duration::from_secs(clamped_secs.saturating_add(5)),
            )
            .await?;
        Ok(ToolExecutionOutput::simple(
            "shell",
            ToolRiskTier::Tier2ExternalSideEffect,
            response.ok,
            format!("termux shell ({} chars)", cmd.chars().count()),
            response.output_text,
        )
        .untrusted_source("termux_shell", None))
    }

    /// Emits `EngineEvent::HostActionRequested` and waits for the native host result, racing
    /// run cancellation and `HOST_ACTION_TIMEOUT`.
    pub(crate) async fn execute(
        &self,
        events_tx: &broadcast::Sender<EngineEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        args: &Value,
    ) -> BistreResult<ToolExecutionOutput> {
        let action = parse_action(args)?;
        let action_json = serde_json::to_string(&action)
            .map_err(|_| BistreError::new(DiagnosticKey::InvalidInput))?;
        let response = self
            .send_host_action(
                events_tx,
                cancel_flag,
                thread_id,
                run_id,
                action_json,
                HOST_ACTION_TIMEOUT,
            )
            .await?;

        let mut note = response.output_text;
        if let Some(b64) = response.image_base64
            && !b64.is_empty()
            && b64.len() <= MAX_TRANSIENT_SCREENSHOT_B64_BYTES
        {
            let mut shots = lock_or_recover(&self.transient_screenshots, "transient_screenshots");
            shots.entry(run_id.to_owned()).or_default().push(b64);
            if note.trim().is_empty() {
                "Captured transient screenshot (attached to next turn only; never stored)."
                    .clone_into(&mut note);
            }
        }

        Ok(ToolExecutionOutput::simple(
            "computer_use",
            ToolRiskTier::Tier2ExternalSideEffect,
            response.ok,
            format!(
                "computer_use {:?}",
                args.get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("action")
            ),
            note,
        )
        .untrusted_source("computer_use", None))
    }
}

pub(crate) const TRANSIENT_SCREENSHOT_LABEL: &str =
    "Transient screen capture from the previous computer_use action:";

/// Appends ephemeral `computer_use` PNG screenshots (never stored to disk or SQLite) to the
/// outbound request turns for the next model step only.
#[cfg(test)]
pub(crate) fn append_transient_images(
    dialect: bistre_protocol::ProviderDialect,
    items: &mut Vec<Value>,
    shots: &[String],
) {
    if shots.is_empty() {
        return;
    }
    match dialect {
        bistre_protocol::ProviderDialect::OpenAi => {
            let mut parts =
                vec![json!({ "type": "input_text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "input_image", "image_url": format!("data:image/png;base64,{b64}") }));
            }
            items.push(json!({ "role": "user", "content": parts }));
        }
        bistre_protocol::ProviderDialect::CustomOpenAi => {
            let mut parts = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "image_url", "image_url": { "url": format!("data:image/png;base64,{b64}") } }));
            }
            items.push(json!({ "role": "user", "content": parts }));
        }
        bistre_protocol::ProviderDialect::Anthropic => {
            let mut blocks = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                blocks.push(json!({ "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": b64 } }));
            }
            if let Some(last) = items.last_mut()
                && last.get("role").and_then(Value::as_str) == Some("user")
                && let Some(arr) = last.get_mut("content").and_then(Value::as_array_mut)
            {
                arr.extend(blocks);
            } else {
                items.push(json!({ "role": "user", "content": blocks }));
            }
        }
        bistre_protocol::ProviderDialect::GoogleGemini => {
            let mut parts = vec![json!({ "type": "text", "text": TRANSIENT_SCREENSHOT_LABEL })];
            for b64 in shots {
                parts.push(json!({ "type": "image", "data": b64, "mime_type": "image/png" }));
            }
            if let Some(last) = items.last_mut()
                && last.get("type").and_then(Value::as_str) == Some("user_input")
                && let Some(arr) = last.get_mut("content").and_then(Value::as_array_mut)
            {
                arr.extend(parts);
            } else if items
                .iter()
                .any(|item| item.get("role").is_some() && item.get("type").is_none())
            {
                items.push(json!({ "role": "user", "content": parts }));
            } else {
                items.push(json!({ "type": "user_input", "content": parts }));
            }
        }
        bistre_protocol::ProviderDialect::Unknown => {}
    }
}

/// Appends ephemeral `computer_use` PNG screenshots to a Gemini `generateContent` `contents` array.
#[cfg(test)]
pub(crate) fn append_transient_images_gemini_gc(contents: &mut Vec<Value>, shots: &[String]) {
    if shots.is_empty() {
        return;
    }
    let mut parts = vec![json!({ "text": TRANSIENT_SCREENSHOT_LABEL })];
    for b64 in shots {
        parts.push(json!({ "inlineData": { "mimeType": "image/png", "data": b64 } }));
    }
    if let Some(last) = contents.last_mut()
        && last.get("role").and_then(Value::as_str) == Some("user")
        && let Some(arr) = last.get_mut("parts").and_then(Value::as_array_mut)
    {
        arr.extend(parts);
    } else {
        contents.push(json!({ "role": "user", "parts": parts }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn parse_action_enforces_strict_bounds() -> TestResult {
        assert_eq!(
            parse_action(&json!({"action": "screenshot"}))?,
            ComputerUseAction::Screenshot
        );
        assert_eq!(
            parse_action(&json!({"action": "click", "x": 120, "y": 340}))?,
            ComputerUseAction::Click { x: 120, y: 340 }
        );
        assert!(parse_action(&json!({"action": "click", "x": -1, "y": 10})).is_err());
        assert!(parse_action(&json!({"action": "click", "x": 20_000, "y": 10})).is_err());
        assert!(
            parse_action(&json!({"action": "type", "text": "a".repeat(MAX_TYPE_CHARS + 1)}))
                .is_err()
        );
        assert!(parse_action(&json!({"action": "type", "text": "hi\x07"})).is_err());
        assert_eq!(
            parse_action(&json!({"action": "key", "key": " Ctrl+C "}))?,
            ComputerUseAction::Key {
                key: "Ctrl+C".to_owned()
            }
        );
        assert!(parse_action(&json!({"action": "key", "key": "   "})).is_err());
        assert!(
            parse_action(&json!({"action": "key", "key": "a".repeat(MAX_KEY_LEN + 1)})).is_err()
        );
        assert!(parse_action(&json!({"action": "key", "key": "Ctrl C"})).is_err());
        assert_eq!(
            parse_action(&json!({"action": "scroll", "x": 10, "y": 10, "delta_y": -120}))?,
            ComputerUseAction::Scroll {
                x: 10,
                y: 10,
                delta_x: 0,
                delta_y: -120,
            }
        );
        assert!(
            parse_action(&json!({"action": "scroll", "x": 10, "y": 10, "delta_y": 99_999}))
                .is_err()
        );
        assert!(parse_action(&json!({"action": "drop_db"})).is_err());
        Ok(())
    }

    #[test]
    fn computer_use_is_off_by_default_and_fails_closed() -> TestResult {
        let dir = tempdir()?;
        let storage = StorageHandle::open(dir.path().join("cu.sqlite"))?;
        assert!(!is_computer_use_enabled(&storage));

        storage.set_kv_meta("settings.ui_prefs".to_owned(), "not-json".to_owned())?;
        assert!(!is_computer_use_enabled(&storage));

        storage.set_kv_meta(
            "settings.ui_prefs".to_owned(),
            r#"{"computerUseEnabled":false}"#.to_owned(),
        )?;
        assert!(!is_computer_use_enabled(&storage));

        storage.set_kv_meta(
            "settings.ui_prefs".to_owned(),
            r#"{"computerUseEnabled":true}"#.to_owned(),
        )?;
        assert!(is_computer_use_enabled(&storage));
        Ok(())
    }

    #[tokio::test]
    async fn host_action_broker_delivers_response_and_keeps_screenshots_transient() -> TestResult {
        let broker = Arc::new(HostActionBroker::new());
        let (tx, mut rx) = broadcast::channel(16);
        let cancel = Arc::new(AtomicStopSignal::new());

        let b2 = Arc::clone(&broker);
        let responder = crate::task_spawn::spawn_erased(async move {
            if let Ok(EngineEvent::HostActionRequested { request_id, .. }) = rx.recv().await {
                let delivered = b2.deliver(
                    &request_id,
                    HostActionResponse {
                        ok: true,
                        output_text: String::new(),
                        image_base64: Some("iVBORw0KGgo=".to_owned()),
                    },
                );
                assert!(delivered);
            }
        });

        let out = broker
            .execute(&tx, &cancel, "t1", "run1", &json!({"action": "screenshot"}))
            .await?;
        responder.await?;
        assert!(out.ok);
        assert!(
            out.media_attachments.is_empty(),
            "screenshots must never persist as attachments"
        );

        let shots = broker.take_transient_screenshots("run1");
        assert_eq!(shots, vec!["iVBORw0KGgo=".to_owned()]);
        assert!(
            broker.take_transient_screenshots("run1").is_empty(),
            "transient screenshot must be cleared after single consumption"
        );
        Ok(())
    }

    #[tokio::test]
    async fn send_host_action_drop_cleans_pending_slots_after_repeated_cancellations() -> TestResult
    {
        let broker = Arc::new(HostActionBroker::new());
        let (events_tx, _) = broadcast::channel(32);
        let mut last_cancelled_id = String::new();

        for i in 0..20 {
            let cancel = Arc::new(AtomicStopSignal::new());
            let cancel_trigger = Arc::clone(&cancel);
            let mut rx = events_tx.subscribe();
            let (id_tx, id_rx) = oneshot::channel();
            let trigger = crate::task_spawn::spawn_erased(async move {
                if let Ok(EngineEvent::HostActionRequested { request_id, .. }) = rx.recv().await {
                    cancel_trigger.request_user_cancel();
                    assert!(id_tx.send(request_id).is_ok());
                }
            });

            let run_id = format!("run_{i}");
            let cancelled = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(&cancel) => true,
                _ = broker.send_host_action(
                    &events_tx,
                    &cancel,
                    "t1",
                    &run_id,
                    r#"{"action":"screenshot"}"#.to_owned(),
                    Duration::from_secs(30),
                ) => false,
            };
            assert!(cancelled, "iteration {i} must cancel via biased select");
            trigger.await?;
            last_cancelled_id = id_rx.await?;
        }

        assert!(
            lock_or_recover(&broker.pending, "host_actions").is_empty(),
            "pending map must be empty after dropped host-action futures"
        );
        assert!(
            !broker.deliver(
                &last_cancelled_id,
                HostActionResponse {
                    ok: true,
                    output_text: "late".to_owned(),
                    image_base64: None,
                },
            ),
            "late delivery for a cancelled request must return false"
        );

        let cancel = Arc::new(AtomicStopSignal::new());
        let mut rx = events_tx.subscribe();
        let b2 = Arc::clone(&broker);
        let responder = crate::task_spawn::spawn_erased(async move {
            if let Ok(EngineEvent::HostActionRequested { request_id, .. }) = rx.recv().await {
                let delivered = b2.deliver(
                    &request_id,
                    HostActionResponse {
                        ok: true,
                        output_text: "ok-after-cancels".to_owned(),
                        image_base64: None,
                    },
                );
                assert!(delivered);
            }
        });

        let response = broker
            .send_host_action(
                &events_tx,
                &cancel,
                "t1",
                "run_after",
                r#"{"action":"screenshot"}"#.to_owned(),
                Duration::from_secs(5),
            )
            .await?;
        responder.await?;
        assert!(response.ok);
        assert_eq!(response.output_text, "ok-after-cancels");
        assert!(lock_or_recover(&broker.pending, "host_actions").is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn send_host_action_prunes_closed_senders_before_limit_check() -> TestResult {
        let broker = Arc::new(HostActionBroker::new());
        {
            let mut map = lock_or_recover(&broker.pending, "host_actions");
            for i in 0..MAX_PENDING_HOST_ACTIONS {
                let (tx, rx) = oneshot::channel();
                drop(rx);
                map.insert(format!("stale_{i}"), tx);
            }
        }

        let (events_tx, mut events_rx) = broadcast::channel(16);
        let cancel = Arc::new(AtomicStopSignal::new());
        let b2 = Arc::clone(&broker);
        let responder = crate::task_spawn::spawn_erased(async move {
            if let Ok(EngineEvent::HostActionRequested { request_id, .. }) = events_rx.recv().await
            {
                let delivered = b2.deliver(
                    &request_id,
                    HostActionResponse {
                        ok: true,
                        output_text: "pruned".to_owned(),
                        image_base64: None,
                    },
                );
                assert!(delivered);
            }
        });

        let response = broker
            .send_host_action(
                &events_tx,
                &cancel,
                "t1",
                "run_prune",
                r#"{"action":"screenshot"}"#.to_owned(),
                Duration::from_secs(5),
            )
            .await?;
        responder.await?;
        assert!(response.ok);
        assert_eq!(response.output_text, "pruned");
        assert!(lock_or_recover(&broker.pending, "host_actions").is_empty());
        Ok(())
    }

    #[test]
    fn termux_shell_action_serializes_exact_wire_shape() -> TestResult {
        let with_dir = serde_json::to_string(&TermuxShellAction {
            action: "termux_shell",
            command: "ls -la",
            work_dir: Some(Cow::Borrowed("/tmp")),
            timeout_secs: 30,
        })?;
        assert_eq!(
            serde_json::from_str::<Value>(&with_dir)?,
            json!({
                "action": "termux_shell",
                "command": "ls -la",
                "work_dir": "/tmp",
                "timeout_secs": 30,
            })
        );
        let without_dir = serde_json::to_string(&TermuxShellAction {
            action: "termux_shell",
            command: "pwd",
            work_dir: None,
            timeout_secs: 10,
        })?;
        assert_eq!(
            serde_json::from_str::<Value>(&without_dir)?,
            json!({
                "action": "termux_shell",
                "command": "pwd",
                "work_dir": null,
                "timeout_secs": 10,
            })
        );
        Ok(())
    }
}
