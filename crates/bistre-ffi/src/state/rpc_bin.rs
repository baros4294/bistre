//! Binary RPC projection dispatch and IPC payload passthrough helpers.

#[cfg(feature = "in-process-engine")]
use bistre_core::EngineClient;
#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    feature = "in-process-engine"
))]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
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
    )
}

#[cfg(feature = "in-process-engine")]
fn encode_bin_slice<T>(
    items: &[T],
    encode: fn(&[T], &mut Vec<u8>) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    encode(items, &mut out)?;
    Ok(out)
}

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
fn extract_record_payload(
    method: &str,
    payload: bistre_protocol::BinaryRpcPayload,
) -> Option<Vec<u8>> {
    use bistre_protocol::BinaryRpcPayload as P;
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
        | ("get_thread_goal" | "set_thread_goal", P::OptGoalBytes(b)) => Some(b),
        _ => None,
    }
}

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
pub(super) fn extract_rpc_bin_payload(
    method: &str,
    payload: Option<bistre_protocol::BinaryRpcPayload>,
) -> BistreResult<Vec<u8>> {
    use bistre_protocol::BinaryRpcPayload;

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
fn rpc_params_err(_err: serde_json::Error) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params")
}

#[cfg(feature = "in-process-engine")]
pub(super) async fn dispatch_in_process_rpc_bin(
    client: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> BistreResult<Vec<u8>> {
    match method {
        "get_thread_render_projection" => {
            let (req,): (bistre_protocol::RenderProjectionRequest,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let proj = client.get_thread_render_projection(req).await?;
            bistre_protocol::encode_render_projection(&proj)
        }
        "unfold_branch" => {
            let (req,): (bistre_protocol::UnfoldBranchRequest,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let res = client.unfold_branch(req).await?;
            bistre_protocol::encode_unfold_branch_response(&res)
        }
        "get_settings_projection" => {
            let proj = client.get_settings_projection().await?;
            bistre_protocol::encode_settings_projection(&proj)
        }
        "apply_setting_mutation" => {
            let (mutation,): (bistre_protocol::SettingMutation,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let res = client.apply_setting_mutation(mutation).await?;
            crate::api::hydrate_shell_reducers_settings(&res.settings);
            bistre_protocol::encode_setting_mutation_result(&res)
        }
        "boot_snapshot" => {
            let (node_window_limit,): (usize,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let snap = client.boot_snapshot(node_window_limit).await?;
            crate::api::hydrate_shell_reducers_boot(&snap);
            bistre_protocol::encode_boot_snapshot_ui(&snap)
        }
        "load_thread_snapshot" => {
            let (req,): (bistre_protocol::ThreadSnapshotRequest,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let snap = client.load_thread_snapshot(req).await?;
            crate::api::hydrate_shell_reducers_thread(&snap);
            bistre_protocol::encode_thread_snapshot_ui(&snap)
        }
        "list_threads" => {
            let (workspace_id,): (Option<String>,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let threads = client.list_threads(workspace_id).await?;
            crate::api::hydrate_shell_reducers_threads(&threads);
            encode_bin_slice(&threads, bistre_protocol::encode_thread_summaries)
        }
        "list_threads_page" => {
            let (workspace_id, limit, offset): (Option<String>, usize, usize) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let threads = client
                .list_threads_page(workspace_id, limit, offset)
                .await?;
            encode_bin_slice(&threads, bistre_protocol::encode_thread_summaries)
        }
        "list_tree_outline" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let outline = client.list_tree_outline(thread_id).await?;
            encode_bin_slice(&outline, bistre_protocol::encode_tree_outline)
        }
        "list_nodes" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client.list_nodes(thread_id).await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_nodes_window" => {
            let (thread_id, before_node_id, limit): (String, Option<String>, usize) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client
                .list_nodes_window(thread_id, before_node_id, limit)
                .await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_nodes_window_around" => {
            let (thread_id, anchor_node_id, before, after): (String, String, u32, u32) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client
                .list_nodes_window_around(thread_id, anchor_node_id, before, after)
                .await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_pinned_nodes" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client.list_pinned_nodes(thread_id).await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        _ => match bistre_core::try_dispatch_binary_record_rpc(client, method, params_json).await {
            Some(res) => res.map(bistre_protocol::BinaryRpcPayload::into_bytes),
            None => Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "rpc_bin_method",
            )),
        },
    }
}
