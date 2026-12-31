//! Effectful native host-action broker for `computer_use` and Android Termux shell actions.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, ToolRiskTier, lock_or_recover,
};
use serde_json::Value;
use tokio::sync::{broadcast, oneshot};
use uuid::Uuid;

use super::action::{
    MAX_TERMUX_CMD_CHARS, TermuxShellAction, TransientScreenshotB64, parse_action,
};
use crate::{events::emit, providers::AtomicStopSignal, tools::ToolExecutionOutput};

/// Maximum concurrent in-flight host-action requests.
pub(super) const MAX_PENDING_HOST_ACTIONS: usize = 16;
/// Maximum time to wait for the native host bridge to finish one action.
const HOST_ACTION_TIMEOUT: Duration = Duration::from_mins(1);

/// Result returned by the native platform host bridge over FFI (`respond_host_action`).
#[derive(Debug, Clone)]
pub(crate) struct HostActionResponse {
    pub ok: bool,
    pub output_text: String,
    /// Optional transient PNG screenshot (base64, never stored to SQLite or disk).
    pub image_base64: Option<String>,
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
    pub(super) pending: Mutex<HashMap<String, oneshot::Sender<HostActionResponse>>>,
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

    /// Clones any transient screenshots queued for `run_id` without removing them so stream
    /// retries keep the captured screenshot until the turn succeeds or the run terminates.
    pub(crate) fn peek_transient_screenshots(&self, run_id: &str) -> Vec<String> {
        lock_or_recover(&self.transient_screenshots, "transient_screenshots")
            .get(run_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Drops any transient screenshots left behind when `run_id` finishes or cancels.
    pub(crate) fn clear_run(&self, run_id: &str) {
        lock_or_recover(&self.transient_screenshots, "transient_screenshots").remove(run_id);
    }

    #[cfg(test)]
    pub(crate) fn queue_transient_screenshot_for_test(&self, run_id: &str, b64: String) {
        lock_or_recover(&self.transient_screenshots, "transient_screenshots")
            .entry(run_id.to_owned())
            .or_default()
            .push(b64);
    }

    /// Sends one host-bridge action JSON payload and waits for its response, racing run
    /// cancellation and `timeout`.
    pub(super) async fn send_host_action(
        &self,
        events_tx: &broadcast::Sender<crate::BroadcastEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        action_json: String,
        timeout: Duration,
    ) -> BistreResult<HostActionResponse> {
        if cancel_flag.is_stopped() {
            return Err(crate::tool_spill::err_stream("cancelled"));
        }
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
    pub(crate) async fn execute_termux_shell(
        &self,
        events_tx: &broadcast::Sender<crate::BroadcastEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        command: &str,
        work_dir: Option<&std::path::Path>,
        timeout_secs: u64,
    ) -> BistreResult<ToolExecutionOutput> {
        let cmd = command.trim();
        if cmd.is_empty() || cmd.chars().count() > MAX_TERMUX_CMD_CHARS {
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
        events_tx: &broadcast::Sender<crate::BroadcastEvent>,
        cancel_flag: &Arc<AtomicStopSignal>,
        thread_id: &str,
        run_id: &str,
        args: &Value,
    ) -> BistreResult<ToolExecutionOutput> {
        let action = parse_action(args)?;
        let action_name = action.action_name();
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
        if let Some(raw_b64) = response.image_base64
            && !raw_b64.trim().is_empty()
        {
            let validated = TransientScreenshotB64::parse(raw_b64)?;
            let mut shots = lock_or_recover(&self.transient_screenshots, "transient_screenshots");
            shots
                .entry(run_id.to_owned())
                .or_default()
                .push(validated.into_inner());
            if note.trim().is_empty() {
                "Captured transient screenshot (attached to next turn only; never stored)."
                    .clone_into(&mut note);
            }
        }

        Ok(ToolExecutionOutput::simple(
            "computer_use",
            ToolRiskTier::Tier2ExternalSideEffect,
            response.ok,
            format!("computer_use {action_name:?}"),
            note,
        )
        .untrusted_source("computer_use", None))
    }
}
