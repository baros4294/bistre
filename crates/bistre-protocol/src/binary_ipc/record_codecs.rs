//! Standalone binary record codecs and [`BinaryRpcPayload`] wire dispatch for single-record,
//! optional-record, and list RPC responses backed by `snapshot_fields` and `history` codecs.

use crate::{
    AppHealthSnapshot, AppSettings, AssistantRecord, BackgroundTaskRecord, BistreError,
    BistreResult, CheckpointMetadata, DefaultModelsPrefs, DiagnosticKey, ProviderProfile,
    SteeringMessage, ThreadGoal, ThreadNodeSummary, TodoItemRecord,
};

use super::history::{
    decode_projected_node, decode_projected_nodes, decode_thread_summaries, decode_thread_summary,
    decode_tree_outline,
};
use super::snapshot_fields::{
    ProjectedProviderProfile, read_assistant, read_assistants, read_background_tasks,
    read_checkpoints, read_default_models, read_health, read_opt_background_task, read_opt_goal,
    read_opt_steering_message, read_projected_provider, read_projected_providers, read_settings,
    read_steering_message, read_steering_messages, read_thread_node_summary, read_todos,
    write_assistant, write_assistants, write_background_tasks, write_checkpoints,
    write_default_models, write_health, write_opt_background_task, write_opt_goal,
    write_opt_steering_message, write_projected_provider, write_projected_providers,
    write_settings, write_steering_message, write_steering_messages, write_thread_node_summary,
    write_todos,
};
use super::snapshots::{decode_boot_snapshot_ui, decode_thread_snapshot_ui};
use super::{BinReader, BinWriter, decode_err};

fn encode_with<T: ?Sized>(
    value: &T,
    write: fn(&mut BinWriter<'_>, &T) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    let mut w = BinWriter::new(&mut out);
    write(&mut w, value)?;
    Ok(out)
}

fn decode_with<T>(
    bytes: &[u8],
    read: fn(&mut BinReader<'_>) -> BistreResult<T>,
) -> BistreResult<T> {
    let mut r = BinReader::new(bytes);
    let val = read(&mut r)?;
    r.finish()?;
    Ok(val)
}

pub fn encode_health(h: &AppHealthSnapshot) -> BistreResult<Vec<u8>> {
    encode_with(h, write_health)
}
pub fn decode_health(bytes: &[u8]) -> BistreResult<AppHealthSnapshot> {
    decode_with(bytes, read_health)
}

pub fn encode_settings(s: &AppSettings) -> BistreResult<Vec<u8>> {
    encode_with(s, write_settings)
}
pub fn decode_settings(bytes: &[u8]) -> BistreResult<AppSettings> {
    decode_with(bytes, read_settings)
}

pub fn encode_projected_provider(p: &ProviderProfile) -> BistreResult<Vec<u8>> {
    encode_with(p, write_projected_provider)
}
pub fn decode_projected_provider(bytes: &[u8]) -> BistreResult<ProjectedProviderProfile> {
    decode_with(bytes, read_projected_provider)
}

pub fn encode_projected_providers(items: &[ProviderProfile]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_projected_providers)
}
pub fn decode_projected_providers(bytes: &[u8]) -> BistreResult<Vec<ProjectedProviderProfile>> {
    decode_with(bytes, read_projected_providers)
}

pub fn encode_assistant(a: &AssistantRecord) -> BistreResult<Vec<u8>> {
    encode_with(a, write_assistant)
}
pub fn decode_assistant(bytes: &[u8]) -> BistreResult<AssistantRecord> {
    decode_with(bytes, read_assistant)
}

pub fn encode_assistants(items: &[AssistantRecord]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_assistants)
}
pub fn decode_assistants(bytes: &[u8]) -> BistreResult<Vec<AssistantRecord>> {
    decode_with(bytes, read_assistants)
}

pub fn encode_steering_message(s: &SteeringMessage) -> BistreResult<Vec<u8>> {
    encode_with(s, write_steering_message)
}
pub fn decode_steering_message(bytes: &[u8]) -> BistreResult<SteeringMessage> {
    decode_with(bytes, read_steering_message)
}

pub fn encode_opt_steering_message(opt: Option<&SteeringMessage>) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    let mut w = BinWriter::new(&mut out);
    write_opt_steering_message(&mut w, opt)?;
    Ok(out)
}
pub fn decode_opt_steering_message(bytes: &[u8]) -> BistreResult<Option<SteeringMessage>> {
    decode_with(bytes, read_opt_steering_message)
}

pub fn encode_steering_messages(items: &[SteeringMessage]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_steering_messages)
}
pub fn decode_steering_messages(bytes: &[u8]) -> BistreResult<Vec<SteeringMessage>> {
    decode_with(bytes, read_steering_messages)
}

pub fn encode_checkpoints(items: &[CheckpointMetadata]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_checkpoints)
}
pub fn decode_checkpoints(bytes: &[u8]) -> BistreResult<Vec<CheckpointMetadata>> {
    decode_with(bytes, read_checkpoints)
}

pub fn encode_todos(items: &[TodoItemRecord]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_todos)
}
pub fn decode_todos(bytes: &[u8]) -> BistreResult<Vec<TodoItemRecord>> {
    decode_with(bytes, read_todos)
}

pub fn encode_background_tasks(items: &[BackgroundTaskRecord]) -> BistreResult<Vec<u8>> {
    encode_with(items, write_background_tasks)
}
pub fn decode_background_tasks(bytes: &[u8]) -> BistreResult<Vec<BackgroundTaskRecord>> {
    decode_with(bytes, read_background_tasks)
}

pub fn encode_opt_background_task(opt: Option<&BackgroundTaskRecord>) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    let mut w = BinWriter::new(&mut out);
    write_opt_background_task(&mut w, opt)?;
    Ok(out)
}
pub fn decode_opt_background_task(bytes: &[u8]) -> BistreResult<Option<BackgroundTaskRecord>> {
    decode_with(bytes, read_opt_background_task)
}

pub fn encode_opt_goal(opt: Option<&ThreadGoal>) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    let mut w = BinWriter::new(&mut out);
    write_opt_goal(&mut w, opt)?;
    Ok(out)
}
pub fn decode_opt_goal(bytes: &[u8]) -> BistreResult<Option<ThreadGoal>> {
    decode_with(bytes, read_opt_goal)
}

pub fn encode_default_models(m: &DefaultModelsPrefs) -> BistreResult<Vec<u8>> {
    encode_with(m, write_default_models)
}
pub fn decode_default_models(bytes: &[u8]) -> BistreResult<DefaultModelsPrefs> {
    decode_with(bytes, read_default_models)
}

pub fn encode_thread_node_summary(s: &ThreadNodeSummary) -> BistreResult<Vec<u8>> {
    encode_with(s, write_thread_node_summary)
}
pub fn decode_thread_node_summary(bytes: &[u8]) -> BistreResult<ThreadNodeSummary> {
    decode_with(bytes, read_thread_node_summary)
}

/// Encodes an optional raw byte blob with a 1-byte presence tag (`0` = `None`, `1` + bytes = `Some`).
pub fn encode_opt_raw_bytes(opt: Option<&[u8]>) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(opt.map_or(1, |b| b.len().saturating_add(5)));
    let mut w = BinWriter::new(&mut out);
    w.write_opt(opt, BinWriter::write_bytes)?;
    Ok(out)
}

/// Decodes an optional raw byte blob produced by [`encode_opt_raw_bytes`].
pub fn decode_opt_raw_bytes(bytes: &[u8]) -> BistreResult<Option<Vec<u8>>> {
    let mut r = BinReader::new(bytes);
    let val = r.read_opt(|r| Ok(r.read_bytes()?.to_vec()))?;
    r.finish()?;
    Ok(val)
}

/// Encodes Linux clipboard attachments (`files` paths plus optional raw PNG bytes).
pub fn encode_linux_clipboard(files: &[String], png: Option<&[u8]>) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(png.map_or(16, |b| b.len().saturating_add(32)));
    let mut w = BinWriter::new(&mut out);
    w.write_strings(files)?;
    w.write_opt(png, BinWriter::write_bytes)?;
    Ok(out)
}

/// Decodes Linux clipboard attachments produced by [`encode_linux_clipboard`].
pub fn decode_linux_clipboard(bytes: &[u8]) -> BistreResult<(Vec<String>, Option<Vec<u8>>)> {
    let mut r = BinReader::new(bytes);
    let files = r.read_strings()?;
    let png = r.read_opt(|r| Ok(r.read_bytes()?.to_vec()))?;
    r.finish()?;
    Ok((files, png))
}

/// Typed compact binary payload carried directly inside [`crate::DaemonRpcResponse`] for
/// binary-backed DTO reads, mutations, snapshots, and projections.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryRpcPayload {
    ProjectedNodesBytes(Vec<u8>),
    ThreadsBytes(Vec<u8>),
    TreeOutlineBytes(Vec<u8>),
    RenderProjectionBytes(Vec<u8>),
    SettingsProjectionBytes(Vec<u8>),
    SettingMutationResultBytes(Vec<u8>),
    BootSnapshotBytes(Vec<u8>),
    ThreadSnapshotBytes(Vec<u8>),
    UnfoldBranchBytes(Vec<u8>),
    HealthBytes(Vec<u8>),
    SettingsBytes(Vec<u8>),
    ProvidersBytes(Vec<u8>),
    ProviderBytes(Vec<u8>),
    AssistantsBytes(Vec<u8>),
    AssistantBytes(Vec<u8>),
    ThreadBytes(Vec<u8>),
    ProjectedNodeBytes(Vec<u8>),
    SteeringMessagesBytes(Vec<u8>),
    SteeringMessageBytes(Vec<u8>),
    OptSteeringMessageBytes(Vec<u8>),
    CheckpointsBytes(Vec<u8>),
    TodosBytes(Vec<u8>),
    BackgroundTasksBytes(Vec<u8>),
    OptBackgroundTaskBytes(Vec<u8>),
    OptGoalBytes(Vec<u8>),
    DefaultModelsBytes(Vec<u8>),
    ThreadNodeSummaryBytes(Vec<u8>),
    RawBytes(Vec<u8>),
    OptRawBytes(Vec<u8>),
    LinuxClipboardBytes(Vec<u8>),
}

impl BinaryRpcPayload {
    /// Consumes this payload and returns its raw binary wire bytes.
    #[must_use]
    pub fn into_bytes(self) -> Vec<u8> {
        match self {
            Self::ProjectedNodesBytes(b)
            | Self::ThreadsBytes(b)
            | Self::TreeOutlineBytes(b)
            | Self::RenderProjectionBytes(b)
            | Self::SettingsProjectionBytes(b)
            | Self::SettingMutationResultBytes(b)
            | Self::BootSnapshotBytes(b)
            | Self::ThreadSnapshotBytes(b)
            | Self::UnfoldBranchBytes(b)
            | Self::HealthBytes(b)
            | Self::SettingsBytes(b)
            | Self::ProvidersBytes(b)
            | Self::ProviderBytes(b)
            | Self::AssistantsBytes(b)
            | Self::AssistantBytes(b)
            | Self::ThreadBytes(b)
            | Self::ProjectedNodeBytes(b)
            | Self::SteeringMessagesBytes(b)
            | Self::SteeringMessageBytes(b)
            | Self::OptSteeringMessageBytes(b)
            | Self::CheckpointsBytes(b)
            | Self::TodosBytes(b)
            | Self::BackgroundTasksBytes(b)
            | Self::OptBackgroundTaskBytes(b)
            | Self::OptGoalBytes(b)
            | Self::DefaultModelsBytes(b)
            | Self::ThreadNodeSummaryBytes(b)
            | Self::RawBytes(b)
            | Self::OptRawBytes(b)
            | Self::LinuxClipboardBytes(b) => b,
        }
    }

    pub(crate) fn wire_tag_and_bytes(&self) -> (u8, &[u8]) {
        match self {
            Self::ProjectedNodesBytes(b) => (2, b),
            Self::ThreadsBytes(b) => (3, b),
            Self::TreeOutlineBytes(b) => (4, b),
            Self::RenderProjectionBytes(b) => (5, b),
            Self::SettingsProjectionBytes(b) => (6, b),
            Self::SettingMutationResultBytes(b) => (7, b),
            Self::BootSnapshotBytes(b) => (8, b),
            Self::ThreadSnapshotBytes(b) => (9, b),
            Self::UnfoldBranchBytes(b) => (10, b),
            Self::HealthBytes(b) => (11, b),
            Self::SettingsBytes(b) => (12, b),
            Self::ProvidersBytes(b) => (13, b),
            Self::ProviderBytes(b) => (14, b),
            Self::AssistantsBytes(b) => (15, b),
            Self::AssistantBytes(b) => (16, b),
            Self::ThreadBytes(b) => (17, b),
            Self::ProjectedNodeBytes(b) => (18, b),
            Self::SteeringMessagesBytes(b) => (19, b),
            Self::SteeringMessageBytes(b) => (20, b),
            Self::OptSteeringMessageBytes(b) => (21, b),
            Self::CheckpointsBytes(b) => (22, b),
            Self::TodosBytes(b) => (23, b),
            Self::BackgroundTasksBytes(b) => (24, b),
            Self::OptBackgroundTaskBytes(b) => (25, b),
            Self::OptGoalBytes(b) => (26, b),
            Self::DefaultModelsBytes(b) => (27, b),
            Self::ThreadNodeSummaryBytes(b) => (28, b),
            Self::RawBytes(b) => (29, b),
            Self::OptRawBytes(b) => (30, b),
            Self::LinuxClipboardBytes(b) => (31, b),
        }
    }

    pub(crate) fn from_wire_tag(tag: u8, bytes: Vec<u8>) -> BistreResult<Self> {
        Ok(match tag {
            2 => Self::ProjectedNodesBytes(bytes),
            3 => Self::ThreadsBytes(bytes),
            4 => Self::TreeOutlineBytes(bytes),
            5 => Self::RenderProjectionBytes(bytes),
            6 => Self::SettingsProjectionBytes(bytes),
            7 => Self::SettingMutationResultBytes(bytes),
            8 => Self::BootSnapshotBytes(bytes),
            9 => Self::ThreadSnapshotBytes(bytes),
            10 => Self::UnfoldBranchBytes(bytes),
            11 => Self::HealthBytes(bytes),
            12 => Self::SettingsBytes(bytes),
            13 => Self::ProvidersBytes(bytes),
            14 => Self::ProviderBytes(bytes),
            15 => Self::AssistantsBytes(bytes),
            16 => Self::AssistantBytes(bytes),
            17 => Self::ThreadBytes(bytes),
            18 => Self::ProjectedNodeBytes(bytes),
            19 => Self::SteeringMessagesBytes(bytes),
            20 => Self::SteeringMessageBytes(bytes),
            21 => Self::OptSteeringMessageBytes(bytes),
            22 => Self::CheckpointsBytes(bytes),
            23 => Self::TodosBytes(bytes),
            24 => Self::BackgroundTasksBytes(bytes),
            25 => Self::OptBackgroundTaskBytes(bytes),
            26 => Self::OptGoalBytes(bytes),
            27 => Self::DefaultModelsBytes(bytes),
            28 => Self::ThreadNodeSummaryBytes(bytes),
            29 => Self::RawBytes(bytes),
            30 => Self::OptRawBytes(bytes),
            31 => Self::LinuxClipboardBytes(bytes),
            _ => return Err(decode_err()),
        })
    }

    /// Serializes this binary payload to JSON when a raw-JSON boundary requires JSON output.
    pub fn to_json_string(&self) -> BistreResult<String> {
        let encoded = match self {
            Self::ProjectedNodesBytes(b) => serde_json::to_string(&decode_projected_nodes(b)?),
            Self::ThreadsBytes(b) => serde_json::to_string(&decode_thread_summaries(b)?),
            Self::TreeOutlineBytes(b) => serde_json::to_string(&decode_tree_outline(b)?),
            Self::RenderProjectionBytes(b) => {
                serde_json::to_string(&crate::decode_render_projection(b)?)
            }
            Self::SettingsProjectionBytes(b) => {
                serde_json::to_string(&crate::decode_settings_projection(b)?)
            }
            Self::SettingMutationResultBytes(b) => {
                serde_json::to_string(&crate::decode_setting_mutation_result(b)?)
            }
            Self::BootSnapshotBytes(b) => serde_json::to_string(&decode_boot_snapshot_ui(b)?),
            Self::ThreadSnapshotBytes(b) => serde_json::to_string(&decode_thread_snapshot_ui(b)?),
            Self::UnfoldBranchBytes(b) => {
                serde_json::to_string(&crate::decode_unfold_branch_response(b)?)
            }
            Self::HealthBytes(b) => serde_json::to_string(&decode_health(b)?),
            Self::SettingsBytes(b) => serde_json::to_string(&decode_settings(b)?),
            Self::ProvidersBytes(b) => serde_json::to_string(&decode_projected_providers(b)?),
            Self::ProviderBytes(b) => serde_json::to_string(&decode_projected_provider(b)?),
            Self::AssistantsBytes(b) => serde_json::to_string(&decode_assistants(b)?),
            Self::AssistantBytes(b) => serde_json::to_string(&decode_assistant(b)?),
            Self::ThreadBytes(b) => serde_json::to_string(&decode_thread_summary(b)?),
            Self::ProjectedNodeBytes(b) => serde_json::to_string(&decode_projected_node(b)?),
            Self::SteeringMessagesBytes(b) => serde_json::to_string(&decode_steering_messages(b)?),
            Self::SteeringMessageBytes(b) => serde_json::to_string(&decode_steering_message(b)?),
            Self::OptSteeringMessageBytes(b) => {
                serde_json::to_string(&decode_opt_steering_message(b)?)
            }
            Self::CheckpointsBytes(b) => serde_json::to_string(&decode_checkpoints(b)?),
            Self::TodosBytes(b) => serde_json::to_string(&decode_todos(b)?),
            Self::BackgroundTasksBytes(b) => serde_json::to_string(&decode_background_tasks(b)?),
            Self::OptBackgroundTaskBytes(b) => {
                serde_json::to_string(&decode_opt_background_task(b)?)
            }
            Self::OptGoalBytes(b) => serde_json::to_string(&decode_opt_goal(b)?),
            Self::DefaultModelsBytes(b) => serde_json::to_string(&decode_default_models(b)?),
            Self::ThreadNodeSummaryBytes(b) => {
                serde_json::to_string(&decode_thread_node_summary(b)?)
            }
            Self::RawBytes(_) | Self::OptRawBytes(_) | Self::LinuxClipboardBytes(_) => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InternalError,
                    "binary_payload_no_json",
                ));
            }
        };
        encoded.map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))
    }
}
