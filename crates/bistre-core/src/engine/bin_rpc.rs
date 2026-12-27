//! Shared binary RPC dispatch for both desktop daemon IPC (`daemon_serve`) and
//! in-process FFI (`bistre-ffi` `dispatch_in_process_rpc_bin`).

use bistre_protocol::{
    AppSettings, AssistantPatch, AttachmentInput, BinaryRpcPayload, BistreResult,
    DefaultModelsPrefs, NodeRecord, NodeRole, ProviderDialect, ProviderPatch,
    RenderProjectionRequest, ResolvedContextItem, SettingMutation, SteeringLane, ThreadMode,
    ThreadPatch, ThreadSnapshotRequest, ThreadSummary, UnfoldBranchRequest, encode_assistant,
    encode_assistants, encode_background_tasks, encode_boot_snapshot_ui, encode_checkpoints,
    encode_default_models, encode_health, encode_opt_background_task, encode_opt_goal,
    encode_opt_raw_bytes, encode_opt_steering_message, encode_projected_agent_run,
    encode_projected_agent_runs, encode_projected_node, encode_projected_nodes,
    encode_projected_provider, encode_projected_providers, encode_render_projection,
    encode_setting_mutation_result, encode_settings, encode_settings_projection,
    encode_steering_message, encode_steering_messages, encode_thread_node_summary,
    encode_thread_snapshot_ui, encode_thread_summaries, encode_thread_summary, encode_todos,
    encode_tree_outline, encode_unfold_branch_response,
};

use crate::EngineClient;
use crate::tool_spill::err_invalid;

fn parse_params<T: serde::de::DeserializeOwned>(params_json: &str) -> BistreResult<T> {
    serde_json::from_str(params_json).map_err(|_| err_invalid("rpc_params"))
}

macro_rules! parse_or_ret {
    ($params:expr, $ty:ty) => {
        match parse_params::<$ty>($params) {
            Ok(v) => v,
            Err(e) => return Some(Err(e)),
        }
    };
}

fn encode_bin_slice<T>(
    items: &[T],
    encode: fn(&[T], &mut Vec<u8>) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    encode(items, &mut out)?;
    Ok(out)
}

fn encode_one_thread(t: &ThreadSummary) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::new();
    encode_thread_summary(t, &mut out)?;
    Ok(BinaryRpcPayload::ThreadBytes(out))
}

fn encode_one_node(n: &NodeRecord) -> BistreResult<BinaryRpcPayload> {
    let mut out = Vec::new();
    encode_projected_node(n, &mut out)?;
    Ok(BinaryRpcPayload::ProjectedNodeBytes(out))
}

/// Dispatches all binary-backed projection, snapshot, list, and record RPCs.
/// Returns `None` when `method` is not a binary-backed RPC.
pub async fn try_dispatch_binary_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    if let Some(res) = dispatch_list_and_projection_rpcs(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_workspace_records(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_thread_and_node_records(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_harness_records(engine, method, params_json).await {
        return Some(res);
    }
    super::bin_rpc_extra::dispatch_extra_binary_rpcs(engine, method, params_json).await
}

async fn dispatch_list_and_projection_rpcs(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "list_threads" => {
            let (workspace_id,) = parse_or_ret!(params_json, (Option<String>,));
            Some(
                engine
                    .list_threads(workspace_id)
                    .await
                    .and_then(|t| encode_bin_slice(&t, encode_thread_summaries))
                    .map(BinaryRpcPayload::ThreadsBytes),
            )
        }
        "list_threads_page" => {
            let (workspace_id, limit, offset) =
                parse_or_ret!(params_json, (Option<String>, usize, usize));
            Some(
                engine
                    .list_threads_page(workspace_id, limit, offset)
                    .await
                    .and_then(|t| encode_bin_slice(&t, encode_thread_summaries))
                    .map(BinaryRpcPayload::ThreadsBytes),
            )
        }
        "list_nodes" => {
            let (thread_id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_nodes(thread_id)
                    .await
                    .and_then(|n| encode_bin_slice(&n, encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_nodes_window" => {
            let (thread_id, before_node_id, limit) =
                parse_or_ret!(params_json, (String, Option<String>, usize));
            Some(
                engine
                    .list_nodes_window(thread_id, before_node_id, limit)
                    .await
                    .and_then(|n| encode_bin_slice(&n, encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_nodes_window_around" => {
            let (thread_id, anchor_node_id, before, after) =
                parse_or_ret!(params_json, (String, String, u32, u32));
            Some(
                engine
                    .list_nodes_window_around(thread_id, anchor_node_id, before, after)
                    .await
                    .and_then(|n| encode_bin_slice(&n, encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_pinned_nodes" => {
            let (thread_id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_pinned_nodes(thread_id)
                    .await
                    .and_then(|n| encode_bin_slice(&n, encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_tree_outline" => {
            let (thread_id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_tree_outline(thread_id)
                    .await
                    .and_then(|o| encode_bin_slice(&o, encode_tree_outline))
                    .map(BinaryRpcPayload::TreeOutlineBytes),
            )
        }
        _ => dispatch_projection_and_snapshot_rpcs(engine, method, params_json).await,
    }
}

async fn dispatch_projection_and_snapshot_rpcs(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "get_thread_render_projection" => {
            let (req,) = parse_or_ret!(params_json, (RenderProjectionRequest,));
            Some(
                engine
                    .get_thread_render_projection(req)
                    .await
                    .and_then(|proj| encode_render_projection(&proj))
                    .map(BinaryRpcPayload::RenderProjectionBytes),
            )
        }
        "get_settings_projection" => Some(
            engine
                .get_settings_projection()
                .await
                .and_then(|proj| encode_settings_projection(&proj))
                .map(BinaryRpcPayload::SettingsProjectionBytes),
        ),
        "apply_setting_mutation" => {
            let (mutation,) = parse_or_ret!(params_json, (SettingMutation,));
            Some(
                engine
                    .apply_setting_mutation(mutation)
                    .await
                    .and_then(|res| encode_setting_mutation_result(&res))
                    .map(BinaryRpcPayload::SettingMutationResultBytes),
            )
        }
        "boot_snapshot" => {
            let (node_window_limit,) = parse_or_ret!(params_json, (usize,));
            Some(
                engine
                    .boot_snapshot(node_window_limit)
                    .await
                    .and_then(|snap| encode_boot_snapshot_ui(&snap))
                    .map(BinaryRpcPayload::BootSnapshotBytes),
            )
        }
        "load_thread_snapshot" => {
            let (req,) = parse_or_ret!(params_json, (ThreadSnapshotRequest,));
            Some(
                engine
                    .load_thread_snapshot(req)
                    .await
                    .and_then(|snap| encode_thread_snapshot_ui(&snap))
                    .map(BinaryRpcPayload::ThreadSnapshotBytes),
            )
        }
        "unfold_branch" => {
            let (req,) = parse_or_ret!(params_json, (UnfoldBranchRequest,));
            Some(
                engine
                    .unfold_branch(req)
                    .await
                    .and_then(|res| encode_unfold_branch_response(&res))
                    .map(BinaryRpcPayload::UnfoldBranchBytes),
            )
        }
        _ => None,
    }
}

async fn dispatch_workspace_records(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "health" => Some(
            engine
                .health()
                .await
                .and_then(|h| encode_health(&h))
                .map(BinaryRpcPayload::HealthBytes),
        ),
        "load_settings" => Some(
            engine
                .load_settings()
                .await
                .and_then(|s| encode_settings(&s))
                .map(BinaryRpcPayload::SettingsBytes),
        ),
        "save_settings" => {
            let (settings,) = parse_or_ret!(params_json, (AppSettings,));
            Some(
                engine
                    .save_settings(settings)
                    .await
                    .and_then(|s| encode_settings(&s))
                    .map(BinaryRpcPayload::SettingsBytes),
            )
        }
        "import_settings_json" => {
            let (raw, allow) = parse_or_ret!(params_json, (String, bool));
            Some(
                engine
                    .import_settings_json(raw, allow)
                    .await
                    .and_then(|s| encode_settings(&s))
                    .map(BinaryRpcPayload::SettingsBytes),
            )
        }
        "reset_user_settings" => Some(
            engine
                .reset_user_settings()
                .await
                .and_then(|s| encode_settings(&s))
                .map(BinaryRpcPayload::SettingsBytes),
        ),
        "get_default_models" => Some(
            engine
                .get_kv_meta("settings.default_models".to_owned())
                .await
                .and_then(|raw| {
                    encode_default_models(&DefaultModelsPrefs::from_json(raw.as_deref()))
                })
                .map(BinaryRpcPayload::DefaultModelsBytes),
        ),
        _ => dispatch_provider_and_assistant_records(engine, method, params_json).await,
    }
}

async fn dispatch_provider_and_assistant_records(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "list_providers" => Some(
            engine
                .list_providers()
                .await
                .and_then(|p| encode_projected_providers(&p))
                .map(BinaryRpcPayload::ProvidersBytes),
        ),
        "create_provider" => {
            let (name, dialect, base_url, default_model, icon_slug, custom_icon_path, api_key) = parse_or_ret!(
                params_json,
                (
                    String,
                    ProviderDialect,
                    String,
                    String,
                    String,
                    String,
                    Option<String>,
                )
            );
            Some(
                engine
                    .create_provider(
                        name,
                        dialect,
                        base_url,
                        default_model,
                        icon_slug,
                        custom_icon_path,
                        api_key,
                    )
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "update_provider" => {
            let (id, patch) = parse_or_ret!(params_json, (String, ProviderPatch));
            Some(
                engine
                    .update_provider(id, patch)
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "set_provider_api_key" => {
            let (id, key) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .set_provider_api_key(id, key)
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "clear_provider_api_key" => {
            let (id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .clear_provider_api_key(id)
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "list_assistants" => Some(
            engine
                .list_assistants()
                .await
                .and_then(|a| encode_assistants(&a))
                .map(BinaryRpcPayload::AssistantsBytes),
        ),
        "create_assistant" => {
            let (name, sub, prompt, mode, badge) =
                parse_or_ret!(params_json, (String, String, String, ThreadMode, String));
            Some(
                engine
                    .create_assistant(name, sub, prompt, mode, badge)
                    .await
                    .and_then(|a| encode_assistant(&a))
                    .map(BinaryRpcPayload::AssistantBytes),
            )
        }
        "update_assistant" => {
            let (id, patch) = parse_or_ret!(params_json, (String, AssistantPatch));
            Some(
                engine
                    .update_assistant(id, patch)
                    .await
                    .and_then(|a| encode_assistant(&a))
                    .map(BinaryRpcPayload::AssistantBytes),
            )
        }
        _ => None,
    }
}

async fn dispatch_thread_and_node_records(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "create_thread" => {
            let (ws, title, mode, topic, asst) = parse_or_ret!(
                params_json,
                (
                    Option<String>,
                    String,
                    ThreadMode,
                    Option<String>,
                    Option<String>,
                )
            );
            Some(
                engine
                    .create_thread(ws, title, mode, topic, asst)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "update_thread" => {
            let (id, patch) = parse_or_ret!(params_json, (String, ThreadPatch));
            Some(
                engine
                    .update_thread(id, patch)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "fork_thread" => {
            let (tid, nid) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .fork_thread(tid, nid)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "generate_thread_title" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .generate_thread_title(tid)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "list_thread_summary" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_thread_summary(tid)
                    .await
                    .and_then(|s| encode_thread_node_summary(&s))
                    .map(BinaryRpcPayload::ThreadNodeSummaryBytes),
            )
        }
        _ => dispatch_node_records(engine, method, params_json).await,
    }
}

async fn dispatch_node_records(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "append_node" => {
            let (tid, pid, role, content, meta) = parse_or_ret!(
                params_json,
                (String, Option<String>, NodeRole, String, Option<String>)
            );
            Some(
                engine
                    .append_node(tid, pid, role, content, meta)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply" => {
            let (tid, pid, content) = parse_or_ret!(params_json, (String, Option<String>, String));
            Some(
                engine
                    .send_and_stream_reply(tid, pid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply_with_attachments" => {
            let (tid, pid, content, atts) = parse_or_ret!(
                params_json,
                (String, Option<String>, String, Vec<AttachmentInput>)
            );
            Some(
                engine
                    .send_and_stream_reply_with_attachments(tid, pid, content, atts)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply_with_context" => {
            let (tid, pid, content, atts, ctx) = parse_or_ret!(
                params_json,
                (
                    String,
                    Option<String>,
                    String,
                    Vec<AttachmentInput>,
                    Vec<ResolvedContextItem>,
                )
            );
            Some(
                engine
                    .send_and_stream_reply_with_context(tid, pid, content, atts, ctx)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "edit_user_node_and_stream" => {
            let (tid, nid, content) = parse_or_ret!(params_json, (String, String, String));
            Some(
                engine
                    .edit_user_node_and_stream(tid, nid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "edit_reply" => {
            let (tid, nid, content) = parse_or_ret!(params_json, (String, String, String));
            Some(
                engine
                    .edit_reply(tid, nid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "translate_node" => {
            let (tid, nid, lang) = parse_or_ret!(params_json, (String, String, Option<String>));
            Some(
                engine
                    .translate_node(tid, nid, lang)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        _ => None,
    }
}

async fn dispatch_harness_records(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "enqueue_steering" => {
            let (tid, content, lane, atts, ctx) = parse_or_ret!(
                params_json,
                (
                    String,
                    String,
                    SteeringLane,
                    Vec<AttachmentInput>,
                    Vec<ResolvedContextItem>,
                )
            );
            Some(
                engine
                    .enqueue_steering(tid, content, lane, atts, ctx)
                    .await
                    .and_then(|s| encode_steering_message(&s))
                    .map(BinaryRpcPayload::SteeringMessageBytes),
            )
        }
        "list_pending_steering" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_pending_steering(tid)
                    .await
                    .and_then(|s| encode_steering_messages(&s))
                    .map(BinaryRpcPayload::SteeringMessagesBytes),
            )
        }
        "promote_steering" => {
            let (sid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .promote_steering(sid)
                    .await
                    .and_then(|s| encode_opt_steering_message(s.as_ref()))
                    .map(BinaryRpcPayload::OptSteeringMessageBytes),
            )
        }
        "take_steering_message" => {
            let (tid, sid) = parse_or_ret!(params_json, (String, Option<String>));
            Some(
                engine
                    .take_steering_message(tid, sid)
                    .await
                    .and_then(|s| encode_opt_steering_message(s.as_ref()))
                    .map(BinaryRpcPayload::OptSteeringMessageBytes),
            )
        }
        "list_checkpoints" => {
            let (tid, limit) = parse_or_ret!(params_json, (String, u32));
            Some(
                engine
                    .list_checkpoints(tid, limit)
                    .await
                    .and_then(|c| encode_checkpoints(&c))
                    .map(BinaryRpcPayload::CheckpointsBytes),
            )
        }
        "list_todos_for_branch" => {
            let (tid, head) = parse_or_ret!(params_json, (String, Option<String>));
            Some(
                engine
                    .list_todos_for_branch(tid, head)
                    .await
                    .and_then(|t| encode_todos(&t))
                    .map(BinaryRpcPayload::TodosBytes),
            )
        }
        "list_background_tasks" => {
            let (tid, limit) = parse_or_ret!(params_json, (Option<String>, u32));
            Some(
                engine
                    .list_background_tasks(tid, limit)
                    .await
                    .and_then(|b| encode_background_tasks(&b))
                    .map(BinaryRpcPayload::BackgroundTasksBytes),
            )
        }
        "get_background_task_output" => {
            let (task_id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .get_background_task_output(task_id)
                    .await
                    .and_then(|b| encode_opt_background_task(b.as_ref()))
                    .map(BinaryRpcPayload::OptBackgroundTaskBytes),
            )
        }
        "get_thread_goal" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .get_thread_goal(tid)
                    .await
                    .and_then(|g| encode_opt_goal(g.as_ref()))
                    .map(BinaryRpcPayload::OptGoalBytes),
            )
        }
        "set_thread_goal" => {
            let (tid, objective) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .set_thread_goal(tid, objective)
                    .await
                    .and_then(|g| encode_opt_goal(g.as_ref()))
                    .map(BinaryRpcPayload::OptGoalBytes),
            )
        }
        "list_agent_runs" => {
            let (tid, only_active, limit) = parse_or_ret!(params_json, (Option<String>, bool, u32));
            Some(
                engine
                    .list_agent_runs(tid, only_active, limit)
                    .await
                    .and_then(|runs| encode_projected_agent_runs(&runs))
                    .map(BinaryRpcPayload::AgentRunsBytes),
            )
        }
        "resolve_indeterminate_run" => {
            let (run_id, confirm_completed) = parse_or_ret!(params_json, (String, bool));
            Some(
                engine
                    .resolve_indeterminate_run(run_id, confirm_completed)
                    .await
                    .and_then(|run| encode_projected_agent_run(&run))
                    .map(BinaryRpcPayload::AgentRunBytes),
            )
        }
        "synthesize_speech" => {
            let (p, m, t, v) = parse_or_ret!(params_json, (String, String, String, Option<String>));
            Some(
                engine
                    .synthesize_speech(p, m, t, v)
                    .await
                    .map(BinaryRpcPayload::RawBytes),
            )
        }
        "get_checkpoint_blob" => {
            let (id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .get_checkpoint_blob(id)
                    .await
                    .and_then(|b| encode_opt_raw_bytes(b.as_deref()))
                    .map(BinaryRpcPayload::OptRawBytes),
            )
        }
        _ => None,
    }
}
