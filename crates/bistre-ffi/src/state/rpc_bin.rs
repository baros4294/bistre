//! Binary RPC payload extraction, shell-reducer hydration, and in-process delegation.

#[cfg(feature = "in-process-engine")]
use bistre_core::EngineClient;
use bistre_protocol::{BinaryRpcPayload, BistreError, BistreResult, DiagnosticKey};

pub(super) fn is_rpc_bin_method(method: &str) -> bool {
    matches!(
        method,
        "get_thread_render_projection"
            | "unfold_branch"
            | "get_settings_projection"
            | "apply_setting_mutation"
            | "boot_snapshot"
            | "load_thread_snapshot"
            | "list_threads"
            | "list_threads_page"
            | "list_tree_outline"
            | "list_nodes"
            | "list_nodes_window"
            | "list_nodes_window_around"
            | "list_pinned_nodes"
            | "health"
            | "load_settings"
            | "save_settings"
            | "import_settings_json"
            | "reset_user_settings"
            | "get_default_models"
            | "list_providers"
            | "create_provider"
            | "update_provider"
            | "set_provider_api_key"
            | "clear_provider_api_key"
            | "list_assistants"
            | "create_assistant"
            | "update_assistant"
            | "create_thread"
            | "update_thread"
            | "fork_thread"
            | "generate_thread_title"
            | "list_thread_summary"
            | "append_node"
            | "send_and_stream_reply"
            | "send_and_stream_reply_with_attachments"
            | "send_and_stream_reply_with_context"
            | "edit_user_node_and_stream"
            | "edit_reply"
            | "translate_node"
            | "enqueue_steering"
            | "list_pending_steering"
            | "promote_steering"
            | "take_steering_message"
            | "list_checkpoints"
            | "list_todos_for_branch"
            | "list_background_tasks"
            | "get_background_task_output"
            | "get_thread_goal"
            | "set_thread_goal"
            | "list_agent_runs"
            | "resolve_indeterminate_run"
            | "storage_stats"
            | "restore_database"
            | "list_storage_files"
            | "check_for_updates"
            | "lookup_model_catalog_info"
            | "resolve_provider_model_catalog"
            | "fetch_provider_models"
            | "preview_rewind"
            | "execute_rewind"
            | "raw_exchange"
            | "list_chat_files"
            | "context_breakdown"
            | "prune_thread_context"
            | "inspect_next_request"
            | "list_unread_done_summary"
            | "resolve_context_mentions"
            | "search_nodes_filtered"
            | "list_subagent_transcript"
            | "control_subagent"
            | "list_skills_state"
            | "set_skill_enabled"
            | "power_guard_status"
            | "set_android_power_state"
            | "workspace_hooks_status"
            | "pending_tool_approvals"
            | "discover_mcp_server"
            | "search_mcp_registry"
            | "list_memory_entries"
            | "upsert_memory_entry"
            | "list_app_skills"
            | "save_reply_as_skill"
            | "discover_skills"
            | "list_cron_jobs"
            | "upsert_cron_job"
            | "search_nodes"
            | "load_draft"
            | "list_thread_grounding"
            | "install_staged_update"
    )
}

fn extract_record_payload(method: &str, payload: BinaryRpcPayload) -> Option<Vec<u8>> {
    use BinaryRpcPayload as P;
    match (method, payload) {
        ("health", P::HealthBytes(b))
        | (
            "load_settings" | "save_settings" | "import_settings_json" | "reset_user_settings",
            P::SettingsBytes(b),
        )
        | ("get_default_models", P::DefaultModelsBytes(b))
        | ("list_providers", P::ProvidersBytes(b))
        | (
            "create_provider"
            | "update_provider"
            | "set_provider_api_key"
            | "clear_provider_api_key",
            P::ProviderBytes(b),
        )
        | ("list_assistants", P::AssistantsBytes(b))
        | ("create_assistant" | "update_assistant", P::AssistantBytes(b))
        | (
            "create_thread" | "update_thread" | "fork_thread" | "generate_thread_title",
            P::ThreadBytes(b),
        )
        | ("list_thread_summary", P::ThreadNodeSummaryBytes(b))
        | (
            "append_node"
            | "send_and_stream_reply"
            | "send_and_stream_reply_with_attachments"
            | "send_and_stream_reply_with_context"
            | "edit_user_node_and_stream"
            | "edit_reply"
            | "translate_node",
            P::ProjectedNodeBytes(b),
        )
        | ("enqueue_steering", P::SteeringMessageBytes(b))
        | ("list_pending_steering", P::SteeringMessagesBytes(b))
        | ("promote_steering" | "take_steering_message", P::OptSteeringMessageBytes(b))
        | ("list_checkpoints", P::CheckpointsBytes(b))
        | ("list_todos_for_branch", P::TodosBytes(b))
        | ("list_background_tasks", P::BackgroundTasksBytes(b))
        | ("get_background_task_output", P::OptBackgroundTaskBytes(b))
        | ("get_thread_goal" | "set_thread_goal", P::OptGoalBytes(b))
        | ("resolve_indeterminate_run", P::AgentRunBytes(b)) => Some(b),
        (m, P::RpcBytes(b)) if is_rpc_bin_method(m) => Some(b),
        _ => None,
    }
}

pub(super) fn extract_rpc_bin_payload(
    method: &str,
    payload: Option<BinaryRpcPayload>,
) -> BistreResult<Vec<u8>> {
    match (method, payload) {
        ("get_thread_render_projection", Some(BinaryRpcPayload::RenderProjectionBytes(bytes)))
        | ("unfold_branch", Some(BinaryRpcPayload::UnfoldBranchBytes(bytes)))
        | ("get_settings_projection", Some(BinaryRpcPayload::SettingsProjectionBytes(bytes)))
        | ("list_threads_page", Some(BinaryRpcPayload::ThreadsBytes(bytes)))
        | ("list_tree_outline", Some(BinaryRpcPayload::TreeOutlineBytes(bytes)))
        | (
            "list_nodes" | "list_nodes_window" | "list_nodes_window_around" | "list_pinned_nodes",
            Some(BinaryRpcPayload::ProjectedNodesBytes(bytes)),
        ) => Ok(bytes),
        ("apply_setting_mutation", Some(BinaryRpcPayload::SettingMutationResultBytes(bytes))) => {
            if let Ok(res) = bistre_protocol::decode_setting_mutation_result(&bytes) {
                crate::api::hydrate_shell_reducers_settings(&res.settings);
            }
            Ok(bytes)
        }
        ("boot_snapshot", Some(BinaryRpcPayload::BootSnapshotBytes(bytes))) => {
            if let Ok(snap) = bistre_protocol::decode_boot_snapshot_ui(&bytes) {
                crate::api::hydrate_shell_reducers_projected_boot(&snap);
            }
            Ok(bytes)
        }
        ("load_thread_snapshot", Some(BinaryRpcPayload::ThreadSnapshotBytes(bytes))) => {
            if let Ok(snap) = bistre_protocol::decode_thread_snapshot_ui(&bytes) {
                crate::api::hydrate_shell_reducers_projected_thread(&snap);
            }
            Ok(bytes)
        }
        ("list_threads", Some(BinaryRpcPayload::ThreadsBytes(bytes))) => {
            if let Ok(threads) = bistre_protocol::decode_thread_summaries(&bytes) {
                crate::api::hydrate_shell_reducers_threads(&threads);
            }
            Ok(bytes)
        }
        ("list_agent_runs", Some(BinaryRpcPayload::AgentRunsBytes(bytes))) => {
            if let Ok(runs) = bistre_protocol::decode_projected_agent_runs(&bytes) {
                crate::api::hydrate_shell_reducers_runs(&runs);
            }
            Ok(bytes)
        }
        (m, Some(other)) => extract_record_payload(m, other).ok_or_else(|| {
            if is_rpc_bin_method(m) {
                BistreError::with_detail(DiagnosticKey::InternalError, "rpc_bin_payload_mismatch")
            } else {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_bin_method")
            }
        }),
        (m, None) if is_rpc_bin_method(m) => Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "rpc_bin_payload_mismatch",
        )),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_bin_method",
        )),
    }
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
