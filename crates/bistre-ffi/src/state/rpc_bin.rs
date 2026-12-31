//! Binary RPC payload extraction and in-process delegation.

#[cfg(feature = "in-process-engine")]
use bistre_core::EngineClient;
use bistre_protocol::{BinaryRpcPayload, BistreError, BistreResult, DiagnosticKey};

#[derive(Clone, Copy, PartialEq, Eq)]
enum ExpectedPayload {
    RenderProjection,
    UnfoldBranch,
    SettingsProjection,
    SettingMutationResult,
    BootSnapshot,
    ThreadSnapshot,
    Threads,
    TreeOutline,
    AgentRuns,
    ProjectedNodes,
    Health,
    Settings,
    DefaultModels,
    Providers,
    Provider,
    Assistants,
    Assistant,
    Thread,
    ThreadNodeSummary,
    ProjectedNode,
    SteeringMessage,
    SteeringMessages,
    OptSteeringMessage,
    Checkpoints,
    Todos,
    BackgroundTasks,
    OptBackgroundTask,
    OptGoal,
    AgentRun,
    RpcBytes,
}

/// Sorted `(method, expected_payload)` table for binary RPC validation and extraction.
/// Must remain strictly sorted by method name for `binary_search_by_key`.
const RPC_BIN_METHODS: &[(&str, ExpectedPayload)] = &[
    ("append_node", ExpectedPayload::ProjectedNode),
    (
        "apply_setting_mutation",
        ExpectedPayload::SettingMutationResult,
    ),
    ("boot_snapshot", ExpectedPayload::BootSnapshot),
    ("check_for_updates", ExpectedPayload::RpcBytes),
    ("clear_provider_api_key", ExpectedPayload::Provider),
    ("context_breakdown", ExpectedPayload::RpcBytes),
    ("control_subagent", ExpectedPayload::RpcBytes),
    ("create_assistant", ExpectedPayload::Assistant),
    ("create_provider", ExpectedPayload::Provider),
    ("create_thread", ExpectedPayload::Thread),
    ("discover_mcp_server", ExpectedPayload::RpcBytes),
    ("discover_skills", ExpectedPayload::RpcBytes),
    ("edit_reply", ExpectedPayload::ProjectedNode),
    ("edit_user_node_and_stream", ExpectedPayload::ProjectedNode),
    ("enqueue_steering", ExpectedPayload::SteeringMessage),
    ("execute_rewind", ExpectedPayload::RpcBytes),
    ("fetch_provider_models", ExpectedPayload::RpcBytes),
    ("fork_thread", ExpectedPayload::Thread),
    ("generate_thread_title", ExpectedPayload::Thread),
    (
        "get_background_task_output",
        ExpectedPayload::OptBackgroundTask,
    ),
    ("get_default_models", ExpectedPayload::DefaultModels),
    (
        "get_settings_projection",
        ExpectedPayload::SettingsProjection,
    ),
    ("get_thread_goal", ExpectedPayload::OptGoal),
    (
        "get_thread_render_projection",
        ExpectedPayload::RenderProjection,
    ),
    ("health", ExpectedPayload::Health),
    ("import_provider_share_code", ExpectedPayload::Provider),
    ("import_settings_json", ExpectedPayload::Settings),
    ("inspect_next_request", ExpectedPayload::RpcBytes),
    ("install_skill", ExpectedPayload::RpcBytes),
    ("install_staged_update", ExpectedPayload::RpcBytes),
    ("list_agent_runs", ExpectedPayload::AgentRuns),
    ("list_app_skills", ExpectedPayload::RpcBytes),
    ("list_assistants", ExpectedPayload::Assistants),
    ("list_background_tasks", ExpectedPayload::BackgroundTasks),
    ("list_chat_files", ExpectedPayload::RpcBytes),
    ("list_checkpoints", ExpectedPayload::Checkpoints),
    ("list_cron_jobs", ExpectedPayload::RpcBytes),
    ("list_memory_entries", ExpectedPayload::RpcBytes),
    ("list_nodes", ExpectedPayload::ProjectedNodes),
    ("list_nodes_window", ExpectedPayload::ProjectedNodes),
    ("list_nodes_window_around", ExpectedPayload::ProjectedNodes),
    ("list_pending_steering", ExpectedPayload::SteeringMessages),
    ("list_pinned_nodes", ExpectedPayload::ProjectedNodes),
    ("list_providers", ExpectedPayload::Providers),
    ("list_skills_state", ExpectedPayload::RpcBytes),
    ("list_storage_files", ExpectedPayload::RpcBytes),
    ("list_subagent_transcript", ExpectedPayload::RpcBytes),
    ("list_thread_grounding", ExpectedPayload::RpcBytes),
    ("list_thread_summary", ExpectedPayload::ThreadNodeSummary),
    ("list_threads", ExpectedPayload::Threads),
    ("list_threads_page", ExpectedPayload::Threads),
    ("list_todos_for_branch", ExpectedPayload::Todos),
    ("list_tree_outline", ExpectedPayload::TreeOutline),
    ("list_unread_done_summary", ExpectedPayload::RpcBytes),
    ("load_draft", ExpectedPayload::RpcBytes),
    ("load_settings", ExpectedPayload::Settings),
    ("load_thread_snapshot", ExpectedPayload::ThreadSnapshot),
    ("local_stt_cancel_download", ExpectedPayload::RpcBytes),
    ("local_stt_download_model", ExpectedPayload::RpcBytes),
    ("local_stt_remove_model", ExpectedPayload::RpcBytes),
    ("local_stt_select_model", ExpectedPayload::RpcBytes),
    ("local_stt_status", ExpectedPayload::RpcBytes),
    ("local_stt_unload", ExpectedPayload::RpcBytes),
    ("lookup_model_catalog_info", ExpectedPayload::RpcBytes),
    ("pending_tool_approvals", ExpectedPayload::RpcBytes),
    ("power_guard_status", ExpectedPayload::RpcBytes),
    ("preview_rewind", ExpectedPayload::RpcBytes),
    ("promote_steering", ExpectedPayload::OptSteeringMessage),
    ("prune_thread_context", ExpectedPayload::RpcBytes),
    ("raw_exchange", ExpectedPayload::RpcBytes),
    ("reset_user_settings", ExpectedPayload::Settings),
    ("resolve_context_mentions", ExpectedPayload::RpcBytes),
    ("resolve_indeterminate_run", ExpectedPayload::AgentRun),
    ("resolve_provider_model_catalog", ExpectedPayload::RpcBytes),
    ("restore_database", ExpectedPayload::RpcBytes),
    ("save_reply_as_skill", ExpectedPayload::RpcBytes),
    ("save_settings", ExpectedPayload::Settings),
    ("search_mcp_registry", ExpectedPayload::RpcBytes),
    ("search_nodes", ExpectedPayload::RpcBytes),
    ("search_nodes_filtered", ExpectedPayload::RpcBytes),
    ("send_and_stream_reply", ExpectedPayload::ProjectedNode),
    (
        "send_and_stream_reply_with_attachments",
        ExpectedPayload::ProjectedNode,
    ),
    (
        "send_and_stream_reply_with_context",
        ExpectedPayload::ProjectedNode,
    ),
    ("set_android_power_state", ExpectedPayload::RpcBytes),
    ("set_provider_api_key", ExpectedPayload::Provider),
    ("set_skill_enabled", ExpectedPayload::RpcBytes),
    ("set_thread_goal", ExpectedPayload::OptGoal),
    ("storage_stats", ExpectedPayload::RpcBytes),
    ("take_steering_message", ExpectedPayload::OptSteeringMessage),
    ("translate_node", ExpectedPayload::ProjectedNode),
    ("unfold_branch", ExpectedPayload::UnfoldBranch),
    ("update_assistant", ExpectedPayload::Assistant),
    ("update_provider", ExpectedPayload::Provider),
    ("update_thread", ExpectedPayload::Thread),
    ("upsert_cron_job", ExpectedPayload::RpcBytes),
    ("upsert_memory_entry", ExpectedPayload::RpcBytes),
    ("workspace_hooks_status", ExpectedPayload::RpcBytes),
];

#[cfg(test)]
pub(super) fn rpc_bin_method_names() -> impl Iterator<Item = &'static str> {
    RPC_BIN_METHODS.iter().map(|&(m, _)| m)
}

fn lookup_expected_payload(method: &str) -> Option<ExpectedPayload> {
    let Ok(idx) = RPC_BIN_METHODS.binary_search_by_key(&method, |&(name, _)| name) else {
        return None;
    };
    RPC_BIN_METHODS.get(idx).map(|&(_, expected)| expected)
}

#[cfg(any(windows, target_os = "linux", test))]
pub(super) fn is_rpc_bin_method(method: &str) -> bool {
    lookup_expected_payload(method).is_some()
}

fn take_matching_payload(expected: ExpectedPayload, payload: BinaryRpcPayload) -> Option<Vec<u8>> {
    use BinaryRpcPayload as P;
    use ExpectedPayload as E;
    match (expected, payload) {
        (E::RenderProjection, P::RenderProjectionBytes(b))
        | (E::UnfoldBranch, P::UnfoldBranchBytes(b))
        | (E::SettingsProjection, P::SettingsProjectionBytes(b))
        | (E::SettingMutationResult, P::SettingMutationResultBytes(b))
        | (E::BootSnapshot, P::BootSnapshotBytes(b))
        | (E::ThreadSnapshot, P::ThreadSnapshotBytes(b))
        | (E::Threads, P::ThreadsBytes(b))
        | (E::TreeOutline, P::TreeOutlineBytes(b))
        | (E::AgentRuns, P::AgentRunsBytes(b))
        | (E::ProjectedNodes, P::ProjectedNodesBytes(b))
        | (E::Health, P::HealthBytes(b))
        | (E::Settings, P::SettingsBytes(b))
        | (E::DefaultModels, P::DefaultModelsBytes(b))
        | (E::Providers, P::ProvidersBytes(b))
        | (E::Provider, P::ProviderBytes(b))
        | (E::Assistants, P::AssistantsBytes(b))
        | (E::Assistant, P::AssistantBytes(b))
        | (E::Thread, P::ThreadBytes(b))
        | (E::ThreadNodeSummary, P::ThreadNodeSummaryBytes(b))
        | (E::ProjectedNode, P::ProjectedNodeBytes(b))
        | (E::SteeringMessage, P::SteeringMessageBytes(b))
        | (E::SteeringMessages, P::SteeringMessagesBytes(b))
        | (E::OptSteeringMessage, P::OptSteeringMessageBytes(b))
        | (E::Checkpoints, P::CheckpointsBytes(b))
        | (E::Todos, P::TodosBytes(b))
        | (E::BackgroundTasks, P::BackgroundTasksBytes(b))
        | (E::OptBackgroundTask, P::OptBackgroundTaskBytes(b))
        | (E::OptGoal, P::OptGoalBytes(b))
        | (E::AgentRun, P::AgentRunBytes(b))
        | (_, P::RpcBytes(b)) => Some(b),
        _ => None,
    }
}

pub(super) fn extract_rpc_bin_payload(
    method: &str,
    payload: Option<BinaryRpcPayload>,
) -> BistreResult<Vec<u8>> {
    let Some(expected) = lookup_expected_payload(method) else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_bin_method",
        ));
    };
    payload
        .and_then(|p| take_matching_payload(expected, p))
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InternalError, "rpc_bin_payload_mismatch")
        })
}

#[cfg(feature = "in-process-engine")]
pub(super) async fn dispatch_in_process_rpc_bin(
    client: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> BistreResult<Vec<u8>> {
    let payload = match bistre_core::try_dispatch_binary_rpc(client, method, params_json).await {
        Some(res) => res?,
        None => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "rpc_bin_method",
            ));
        }
    };
    extract_rpc_bin_payload(method, Some(payload))
}
