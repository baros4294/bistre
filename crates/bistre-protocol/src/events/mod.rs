//! Streamed engine events, daemon RPC envelopes, and live tool-approval decisions.

mod approval;
mod rpc;
mod stream_cursor;

pub use approval::{
    BackgroundTaskRecord, BackgroundTaskStatus, GoalStatus, ToolApprovalDecision,
    ToolApprovalResponse,
};
pub use rpc::{
    CursorEventRecord, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse, EventStreamCursor,
    IPC_PROTOCOL_VERSION, SequencedEngineEvent,
};

use serde::Serialize;

use crate::{
    AgentRunRecord, DiagnosticKey, NodeRecord, PowerGuardStatus, StreamChunk, ToolRiskTier,
};

/// Batched event union streamed from Rust core to UI / IPC subscribers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum EngineEvent {
    RunStarted {
        thread_id: String,
        node_id: String,
    },
    DeltaBatch {
        thread_id: String,
        chunks: Vec<StreamChunk>,
    },
    ThinkingDelta {
        thread_id: String,
        node_id: String,
        delta: String,
    },
    RunFinished {
        thread_id: String,
        node_id: String,
        cancelled: bool,
        #[serde(default)]
        failed: bool,
    },
    RunStateChanged {
        run: AgentRunRecord,
    },
    ToolApprovalRequested {
        thread_id: String,
        run_id: String,
        call_id: String,
        tool_name: String,
        arguments_json: String,
        risk_tier: ToolRiskTier,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        allowlist_prefix: Option<String>,
    },
    ToolExecutionUpdated {
        thread_id: String,
        run_id: String,
        call_id: String,
        tool_name: String,
        #[serde(default)]
        arguments_json: String,
        risk_tier: ToolRiskTier,
        status: String,
        summary: String,
        output_text: String,
        diff_text: Option<String>,
        checkpoint_id: Option<String>,
        duration_ms: i64,
    },
    SteeringQueueChanged {
        thread_id: String,
        pending_count: u32,
    },
    PowerStatusChanged {
        status: PowerGuardStatus,
    },
    NodeCommitted {
        node: NodeRecord,
    },
    DraftSaved {
        thread_id: String,
        updated_at_ms: i64,
    },
    DiagnosticRaised {
        key: DiagnosticKey,
        detail_code: Option<String>,
    },
    LiveVoiceState {
        session_id: String,
        state: String,
        detail: Option<String>,
    },
    LiveVoiceTranscript {
        session_id: String,
        role: String,
        text: String,
        is_final: bool,
    },
    LiveVoiceAudio {
        session_id: String,
        wav_base64: String,
    },
    /// Requests the native platform host bridge to execute one approved `computer_use` action.
    HostActionRequested {
        request_id: String,
        thread_id: String,
        run_id: String,
        action_json: String,
    },
    /// Live progress while downloading and verifying a staged OTA update payload.
    UpdateDownloadProgress {
        version: String,
        downloaded_bytes: u64,
        total_bytes: u64,
        phase: String,
    },
    /// Lifecycle or output-tail update for one background shell task.
    BackgroundTaskUpdated {
        task: BackgroundTaskRecord,
    },
    /// Live state transition of a chat's `/goal` objective.
    GoalUpdated {
        thread_id: String,
        objective: String,
        status: GoalStatus,
        completed: bool,
        summary: String,
        verification: String,
        check_count: u32,
        max_checks: u32,
    },
    /// Desktop daemon tray action (`focus` or `quit`) forwarded to attached UI windows.
    WindowActionRequested {
        action: String,
        activation_token: Option<String>,
    },
    /// Emitted by the IPC event-stream supervisor after re-attaching to `bistre-daemon`.
    EventStreamRestored,
    /// Live isolated child subagent transcript update streamed without polluting parent `nodes`.
    SubagentTranscriptUpdated {
        thread_id: String,
        parent_run_id: String,
        sub_run_id: String,
        role: crate::NodeRole,
        content: String,
        step_index: u32,
    },
    /// Durable FIFO subagent mailbox enqueue or consumption update.
    SubagentMailboxUpdated {
        thread_id: String,
        sub_run_id: String,
        seq: i64,
        sender: String,
        delivery_mode: String,
        consumed: bool,
    },
    /// Invalidation hint when skills, memory, or compaction state changes for a thread.
    ContextStateInvalidated {
        thread_id: Option<String>,
        domain: String,
    },
    /// Forward-compatible fallback for unrecognized event variants from a newer release.
    Unknown,
}

crate::impl_tagged_deserialize!(
    EngineEvent,
    tag = "kind",
    unknown = Unknown,
    variants = {
        RunStarted => "run_started" { thread_id: String, node_id: String },
        DeltaBatch => "delta_batch" { thread_id: String, chunks: Vec<StreamChunk> },
        ThinkingDelta => "thinking_delta" { thread_id: String, node_id: String, delta: String },
        RunFinished => "run_finished" {
            thread_id: String,
            node_id: String,
            cancelled: bool,
            #[default]
            failed: bool,
        },
        RunStateChanged => "run_state_changed" { run: AgentRunRecord },
        ToolApprovalRequested => "tool_approval_requested" {
            thread_id: String,
            run_id: String,
            call_id: String,
            tool_name: String,
            arguments_json: String,
            risk_tier: ToolRiskTier,
            #[default]
            allowlist_prefix: Option<String>,
        },
        ToolExecutionUpdated => "tool_execution_updated" {
            thread_id: String,
            run_id: String,
            call_id: String,
            tool_name: String,
            #[default]
            arguments_json: String,
            risk_tier: ToolRiskTier,
            status: String,
            summary: String,
            output_text: String,
            #[default]
            diff_text: Option<String>,
            #[default]
            checkpoint_id: Option<String>,
            duration_ms: i64,
        },
        SteeringQueueChanged => "steering_queue_changed" { thread_id: String, pending_count: u32 },
        PowerStatusChanged => "power_status_changed" { status: PowerGuardStatus },
        NodeCommitted => "node_committed" { node: NodeRecord },
        DraftSaved => "draft_saved" { thread_id: String, updated_at_ms: i64 },
        DiagnosticRaised => "diagnostic_raised" {
            key: DiagnosticKey,
            #[default]
            detail_code: Option<String>,
        },
        LiveVoiceState => "live_voice_state" {
            session_id: String,
            state: String,
            #[default]
            detail: Option<String>,
        },
        LiveVoiceTranscript => "live_voice_transcript" {
            session_id: String,
            role: String,
            text: String,
            is_final: bool,
        },
        LiveVoiceAudio => "live_voice_audio" { session_id: String, wav_base64: String },
        HostActionRequested => "host_action_requested" {
            request_id: String,
            thread_id: String,
            run_id: String,
            action_json: String,
        },
        UpdateDownloadProgress => "update_download_progress" {
            version: String,
            downloaded_bytes: u64,
            total_bytes: u64,
            phase: String,
        },
        BackgroundTaskUpdated => "background_task_updated" { task: BackgroundTaskRecord },
        GoalUpdated => "goal_updated" {
            thread_id: String,
            objective: String,
            status: GoalStatus,
            completed: bool,
            summary: String,
            verification: String,
            check_count: u32,
            max_checks: u32,
        },
        WindowActionRequested => "window_action_requested" {
            action: String,
            #[default]
            activation_token: Option<String>,
        },
        EventStreamRestored => "event_stream_restored",
        SubagentTranscriptUpdated => "subagent_transcript_updated" {
            thread_id: String,
            parent_run_id: String,
            sub_run_id: String,
            role: crate::NodeRole,
            content: String,
            step_index: u32,
        },
        SubagentMailboxUpdated => "subagent_mailbox_updated" {
            thread_id: String,
            sub_run_id: String,
            seq: i64,
            sender: String,
            delivery_mode: String,
            consumed: bool,
        },
        ContextStateInvalidated => "context_state_invalidated" {
            #[default]
            thread_id: Option<String>,
            domain: String,
        },
    }
);

impl EngineEvent {
    /// Returns `true` for every recognized `snake_case` wire `"kind"` tag (excluding `Unknown`).
    #[must_use]
    pub fn is_known_kind(kind: &str) -> bool {
        matches!(
            kind,
            "run_started"
                | "delta_batch"
                | "thinking_delta"
                | "run_finished"
                | "run_state_changed"
                | "tool_approval_requested"
                | "tool_execution_updated"
                | "steering_queue_changed"
                | "power_status_changed"
                | "node_committed"
                | "draft_saved"
                | "diagnostic_raised"
                | "live_voice_state"
                | "live_voice_transcript"
                | "live_voice_audio"
                | "host_action_requested"
                | "update_download_progress"
                | "background_task_updated"
                | "goal_updated"
                | "window_action_requested"
                | "event_stream_restored"
                | "subagent_transcript_updated"
                | "subagent_mailbox_updated"
                | "context_state_invalidated"
        )
    }

    /// Events whose stream is the content itself and that are never logged to `engine_events_log`:
    /// they never advance the durable cursor.
    #[must_use]
    pub const fn is_streamed_only(&self) -> bool {
        matches!(
            self,
            Self::DeltaBatch { .. }
                | Self::ThinkingDelta { .. }
                | Self::ToolExecutionUpdated { .. }
                | Self::LiveVoiceAudio { .. }
                | Self::LiveVoiceTranscript { .. }
        )
    }

    /// The form kept in the durable event log: ids, states, and counts only. Message
    /// text, thinking, tool arguments and outputs, run buffers, and audio live in their own
    /// tables (or nowhere), so deleting a chat deletes its content; a replay re-reads bodies
    /// by id.
    #[must_use]
    pub fn without_content(&self) -> Self {
        let mut ev = self.clone();
        match &mut ev {
            Self::DeltaBatch { chunks, .. } => {
                for chunk in chunks {
                    chunk.text_delta.clear();
                }
            }
            Self::ThinkingDelta { delta, .. } => delta.clear(),
            Self::RunStateChanged { run } => {
                run.partial_text_buffer.clear();
                run.partial_thinking_buffer.clear();
            }
            Self::ToolApprovalRequested {
                arguments_json,
                allowlist_prefix,
                ..
            } => {
                arguments_json.clear();
                *allowlist_prefix = None;
            }
            Self::ToolExecutionUpdated {
                arguments_json,
                summary,
                output_text,
                diff_text,
                ..
            } => {
                arguments_json.clear();
                summary.clear();
                output_text.clear();
                *diff_text = None;
            }
            Self::NodeCommitted { node } => {
                node.content.clear();
                node.provider_meta_json = None;
            }
            Self::LiveVoiceTranscript { text, .. } => text.clear(),
            Self::LiveVoiceAudio { wav_base64, .. } => wav_base64.clear(),
            Self::HostActionRequested { action_json, .. } => action_json.clear(),
            Self::BackgroundTaskUpdated { task } => {
                task.command.clear();
                task.output_tail.clear();
            }
            Self::GoalUpdated {
                objective,
                summary,
                verification,
                ..
            } => {
                objective.clear();
                summary.clear();
                verification.clear();
            }
            Self::WindowActionRequested {
                activation_token, ..
            } => {
                *activation_token = None;
            }
            Self::SubagentTranscriptUpdated { content, .. } => content.clear(),
            Self::RunStarted { .. }
            | Self::RunFinished { .. }
            | Self::SteeringQueueChanged { .. }
            | Self::PowerStatusChanged { .. }
            | Self::DraftSaved { .. }
            | Self::DiagnosticRaised { .. }
            | Self::LiveVoiceState { .. }
            | Self::UpdateDownloadProgress { .. }
            | Self::EventStreamRestored
            | Self::SubagentMailboxUpdated { .. }
            | Self::ContextStateInvalidated { .. }
            | Self::Unknown => {}
        }
        ev
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn run_finished_failed_round_trips_default() -> Result<(), serde_json::Error> {
        let failed = EngineEvent::RunFinished {
            thread_id: "t1".into(),
            node_id: "n1".into(),
            cancelled: false,
            failed: true,
        };
        let encoded = serde_json::to_string(&failed)?;
        let decoded: EngineEvent = serde_json::from_str(&encoded)?;
        assert_eq!(decoded, failed);

        let legacy: EngineEvent = serde_json::from_str(
            r#"{"kind":"run_finished","thread_id":"t1","node_id":"n1","cancelled":false}"#,
        )?;
        assert_eq!(
            legacy,
            EngineEvent::RunFinished {
                thread_id: "t1".into(),
                node_id: "n1".into(),
                cancelled: false,
                failed: false,
            }
        );
        Ok(())
    }
}
