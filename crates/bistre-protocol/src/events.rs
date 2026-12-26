//! Streamed engine events, daemon RPC envelopes, and live tool-approval decisions.

mod stream_cursor;

use serde::{Deserialize, Serialize};

use crate::{
    AgentRunRecord, BistreError, DiagnosticKey, NodeRecord, PowerGuardStatus, StreamChunk,
    ToolRiskTier,
};

/// User's response to a live tool-approval request paused inside an agent run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolApprovalDecision {
    /// Run this exact call once.
    ApproveOnce,
    /// Run this exact call, and allow the same call again in this chat (any arguments only for
    /// Tier-0 read tools).
    ApproveForThread,
    /// Refuse this call and stop the whole run.
    Stop,
    /// Refuse this call; the same call is refused again without asking for the rest of the run.
    #[serde(other)]
    Deny,
}

impl ToolApprovalDecision {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "approve_once" | "once" | "allow" => Self::ApproveOnce,
            "approve_for_thread" | "thread" | "chat" | "allow_chat" => Self::ApproveForThread,
            "stop" => Self::Stop,
            _ => Self::Deny,
        }
    }
}

/// Complete user response to a live tool-approval prompt: decision, optional steering feedback,
/// and whether to persist the verified shell command prefix in the workspace allowlist.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolApprovalResponse {
    pub decision: ToolApprovalDecision,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub feedback: Option<String>,
    #[serde(default)]
    pub save_allowlist: bool,
}

impl ToolApprovalResponse {
    #[must_use]
    pub fn new(
        decision: ToolApprovalDecision,
        feedback: Option<String>,
        save_allowlist: bool,
    ) -> Self {
        let cleaned = feedback
            .map(|raw| raw.trim().to_owned())
            .filter(|s| !s.is_empty());
        Self {
            decision,
            feedback: cleaned,
            save_allowlist,
        }
    }
}

impl From<ToolApprovalDecision> for ToolApprovalResponse {
    fn from(decision: ToolApprovalDecision) -> Self {
        Self {
            decision,
            feedback: None,
            save_allowlist: false,
        }
    }
}

/// Lifecycle state of a chat's `/goal` objective (distinct from `todo_write` checklists).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalStatus {
    WaitingTasks,
    Checking,
    Completed,
    Stopped,
    #[default]
    #[serde(other)]
    Active,
}

impl GoalStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::WaitingTasks => "waiting_tasks",
            Self::Checking => "checking",
            Self::Completed => "completed",
            Self::Stopped => "stopped",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw {
            "waiting_tasks" => Self::WaitingTasks,
            "checking" => Self::Checking,
            "completed" => Self::Completed,
            "stopped" => Self::Stopped,
            _ => Self::Active,
        }
    }
}

/// Lifecycle state of a background shell or async task (`background_tasks` table).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BackgroundTaskStatus {
    #[default]
    Running,
    Completed,
    Killed,
    Interrupted,
    #[serde(other)]
    Failed,
}

impl BackgroundTaskStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Killed => "killed",
            Self::Interrupted => "interrupted",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw {
            "running" => Self::Running,
            "completed" => Self::Completed,
            "killed" => Self::Killed,
            "interrupted" => Self::Interrupted,
            _ => Self::Failed,
        }
    }
}

/// Persisted background shell or async task linked to a chat thread (`background_tasks` table).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackgroundTaskRecord {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub label: String,
    pub command: String,
    pub status: BackgroundTaskStatus,
    pub is_daemon: bool,
    pub exit_code: Option<i32>,
    pub output_tail: String,
    pub output_overflow_path: Option<String>,
    pub started_at_ms: i64,
    pub finished_at_ms: Option<i64>,
}

/// Monotonically ordered persisted event envelope enabling lossless IPC / FGS resume (`resume_after_cursor`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CursorEventRecord {
    pub cursor: u64,
    pub thread_id: Option<String>,
    pub event: Box<serde_json::value::RawValue>,
    pub created_at_ms: i64,
}

impl PartialEq for CursorEventRecord {
    fn eq(&self, other: &Self) -> bool {
        self.cursor == other.cursor
            && self.thread_id == other.thread_id
            && self.event.get() == other.event.get()
            && self.created_at_ms == other.created_at_ms
    }
}

impl Eq for CursorEventRecord {}

#[derive(Deserialize)]
struct EventKindTag<'a> {
    #[serde(default, borrow)]
    kind: Option<std::borrow::Cow<'a, str>>,
}

impl CursorEventRecord {
    /// Serializes `event` into a raw JSON envelope without deserializing it back.
    pub fn from_event(
        cursor: u64,
        thread_id: Option<String>,
        event: &EngineEvent,
        created_at_ms: i64,
    ) -> crate::BistreResult<Self> {
        let raw = serde_json::value::to_raw_value(event).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "event_serialize")
        })?;
        Ok(Self {
            cursor,
            thread_id,
            event: raw,
            created_at_ms,
        })
    }

    /// Extracts the top-level `"kind"` discriminator from the raw JSON event payload.
    #[must_use]
    pub fn event_kind(&self) -> Option<std::borrow::Cow<'_, str>> {
        match serde_json::from_str::<EventKindTag<'_>>(self.event.get()) {
            Ok(tag) => tag.kind,
            Err(_) => None,
        }
    }

    /// Parses the top-level `"kind"` discriminator from a JSON string, validating JSON syntax.
    pub fn parse_event_kind(
        raw_json: &str,
    ) -> Result<Option<std::borrow::Cow<'_, str>>, serde_json::Error> {
        serde_json::from_str::<EventKindTag<'_>>(raw_json).map(|tag| tag.kind)
    }
}

/// Event-stream cursor paired with a monotonic epoch (`daemon_epoch + storage_epoch`).
/// Whenever the epoch changes (database swap or daemon restart/wipe), cursors from the prior
/// epoch are reset rather than taking `max`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct EventStreamCursor {
    #[serde(default)]
    pub epoch: u64,
    pub cursor: u64,
}

/// Current local IPC wire protocol version exchanged in every daemon RPC and event frame.
/// Version 3 uses compact binary wire framing (`bistre_protocol::binary_ipc`).
/// Older daemons fail closed with immediate protocol mismatch handling.
pub const IPC_PROTOCOL_VERSION: u32 = 3;

/// One call from `LocalIpcEngine` to `bistre-daemon`: an `EngineClient` method by name, with its
/// arguments as a JSON array in parameter order.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonRpcRequest {
    #[serde(default)]
    pub protocol_version: u32,
    pub request_id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Box<serde_json::value::RawValue>,
}

impl PartialEq for DaemonRpcRequest {
    fn eq(&self, other: &Self) -> bool {
        self.protocol_version == other.protocol_version
            && self.request_id == other.request_id
            && self.method == other.method
            && self.params.get() == other.params.get()
    }
}

impl Eq for DaemonRpcRequest {}

/// The daemon's answer to one [`DaemonRpcRequest`]: the method's value, compact binary payload,
/// or its error.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonRpcResponse {
    #[serde(default)]
    pub protocol_version: u32,
    pub request_id: u64,
    #[serde(default)]
    pub payload: Box<serde_json::value::RawValue>,
    pub error: Option<BistreError>,
    #[serde(skip)]
    pub binary_payload: Option<crate::BinaryRpcPayload>,
}

impl DaemonRpcResponse {
    /// Constructs a successful response carrying a raw JSON payload.
    #[must_use]
    pub const fn ok_json(request_id: u64, payload: Box<serde_json::value::RawValue>) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload,
            error: None,
            binary_payload: None,
        }
    }

    /// Constructs a successful response carrying a typed compact binary payload.
    #[must_use]
    pub fn ok_binary(request_id: u64, binary_payload: crate::BinaryRpcPayload) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload: Box::default(),
            error: None,
            binary_payload: Some(binary_payload),
        }
    }

    /// Constructs an error response carrying a typed [`BistreError`].
    #[must_use]
    pub fn from_error(request_id: u64, error: BistreError) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload: Box::default(),
            error: Some(error),
            binary_payload: None,
        }
    }

    /// Returns the raw JSON payload string, serializing binary payloads on demand and propagating
    /// any RPC error.
    pub fn into_payload_json(self) -> crate::BistreResult<String> {
        if let Some(err) = self.error {
            return Err(err);
        }
        if let Some(bin) = self.binary_payload {
            return bin.to_json_string();
        }
        Ok(self.payload.get().to_owned())
    }
}

impl PartialEq for DaemonRpcResponse {
    fn eq(&self, other: &Self) -> bool {
        self.protocol_version == other.protocol_version
            && self.request_id == other.request_id
            && self.payload.get() == other.payload.get()
            && self.error == other.error
            && self.binary_payload == other.binary_payload
    }
}

impl Eq for DaemonRpcResponse {}

/// One frame of the daemon's event stream. `daemon_epoch` identifies the daemon process instance
/// monotonically across restarts; `cursor` is the durable event log position the app has seen
/// through (a reconnect replays what was logged after it); `event` is `None` for the initial
/// stream-ready handshake and periodic liveness heartbeats.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonEventFrame {
    #[serde(default)]
    pub protocol_version: u32,
    #[serde(default)]
    pub daemon_epoch: u64,
    pub cursor: u64,
    pub event: Option<EngineEvent>,
}

/// Engine event paired with its optional daemon envelope metadata (`daemon_epoch`, `event_seq`).
/// Preserves monotonic daemon cursor ordering separately from payload fields like
/// `SubagentMailboxUpdated.seq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SequencedEngineEvent {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub daemon_epoch: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_seq: Option<u64>,
    pub event: EngineEvent,
}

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
