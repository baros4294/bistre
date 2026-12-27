//! Shared binary RPC record dispatch for both desktop daemon IPC (`daemon_serve`) and
//! in-process FFI (`bistre-ffi` `dispatch_in_process_rpc_bin`).

use bistre_protocol::{
    AppSettings, AssistantPatch, AttachmentInput, BinaryRpcPayload, BistreResult,
    DefaultModelsPrefs, NodeRecord, NodeRole, ProviderDialect, ProviderPatch, ResolvedContextItem,
    SteeringLane, ThreadMode, ThreadPatch, ThreadSummary, encode_assistant, encode_assistants,
    encode_background_tasks, encode_checkpoints, encode_default_models, encode_health,
    encode_opt_background_task, encode_opt_goal, encode_opt_steering_message,
    encode_projected_node, encode_projected_provider, encode_projected_providers, encode_settings,
    encode_steering_message, encode_steering_messages, encode_thread_node_summary,
    encode_thread_summary, encode_todos,
};

use crate::EngineClient;
use crate::tool_spill::err_invalid;

fn parse_params<T: serde::de::DeserializeOwned>(params_json: &str) -> BistreResult<T> {
    serde_json::from_str(params_json).map_err(|_| err_invalid("rpc_params"))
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

/// Dispatches single-record and list RPCs for binary-backed bridge DTOs.
/// Returns `None` when `method` is not a binary-backed record RPC.
pub async fn try_dispatch_binary_record_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    if let Some(res) = dispatch_workspace_records(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_thread_and_node_records(engine, method, params_json).await {
        return Some(res);
    }
    dispatch_harness_records(engine, method, params_json).await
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
            let (settings,): (AppSettings,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .save_settings(settings)
                    .await
                    .and_then(|s| encode_settings(&s))
                    .map(BinaryRpcPayload::SettingsBytes),
            )
        }
        "import_settings_json" => {
            let (raw, allow): (String, bool) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
                    let prefs = DefaultModelsPrefs::from_json(raw.as_deref());
                    encode_default_models(&prefs)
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
            let (name, dialect, base_url, default_model, icon_slug, custom_icon_path, api_key): (
                String,
                ProviderDialect,
                String,
                String,
                String,
                String,
                Option<String>,
            ) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
            let (id, patch): (String, ProviderPatch) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .update_provider(id, patch)
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "set_provider_api_key" => {
            let (id, key): (String, String) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .set_provider_api_key(id, key)
                    .await
                    .and_then(|p| encode_projected_provider(&p))
                    .map(BinaryRpcPayload::ProviderBytes),
            )
        }
        "clear_provider_api_key" => {
            let (id,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
            let (name, sub, prompt, mode, badge): (String, String, String, ThreadMode, String) =
                match parse_params(params_json) {
                    Ok(v) => v,
                    Err(e) => return Some(Err(e)),
                };
            Some(
                engine
                    .create_assistant(name, sub, prompt, mode, badge)
                    .await
                    .and_then(|a| encode_assistant(&a))
                    .map(BinaryRpcPayload::AssistantBytes),
            )
        }
        "update_assistant" => {
            let (id, patch): (String, AssistantPatch) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
            let (ws, title, mode, topic, asst): (
                Option<String>,
                String,
                ThreadMode,
                Option<String>,
                Option<String>,
            ) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .create_thread(ws, title, mode, topic, asst)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "update_thread" => {
            let (id, patch): (String, ThreadPatch) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .update_thread(id, patch)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "fork_thread" => {
            let (tid, nid): (String, String) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .fork_thread(tid, nid)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "generate_thread_title" => {
            let (tid,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .generate_thread_title(tid)
                    .await
                    .and_then(|t| encode_one_thread(&t)),
            )
        }
        "list_thread_summary" => {
            let (tid,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
            let (tid, pid, role, content, meta): (
                String,
                Option<String>,
                NodeRole,
                String,
                Option<String>,
            ) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .append_node(tid, pid, role, content, meta)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply" => {
            let (tid, pid, content): (String, Option<String>, String) =
                match parse_params(params_json) {
                    Ok(v) => v,
                    Err(e) => return Some(Err(e)),
                };
            Some(
                engine
                    .send_and_stream_reply(tid, pid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply_with_attachments" => {
            let (tid, pid, content, atts): (String, Option<String>, String, Vec<AttachmentInput>) =
                match parse_params(params_json) {
                    Ok(v) => v,
                    Err(e) => return Some(Err(e)),
                };
            Some(
                engine
                    .send_and_stream_reply_with_attachments(tid, pid, content, atts)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "send_and_stream_reply_with_context" => {
            let (tid, pid, content, atts, ctx): (
                String,
                Option<String>,
                String,
                Vec<AttachmentInput>,
                Vec<ResolvedContextItem>,
            ) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .send_and_stream_reply_with_context(tid, pid, content, atts, ctx)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "edit_user_node_and_stream" => {
            let (tid, nid, content): (String, String, String) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .edit_user_node_and_stream(tid, nid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "edit_reply" => {
            let (tid, nid, content): (String, String, String) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .edit_reply(tid, nid, content)
                    .await
                    .and_then(|n| encode_one_node(&n)),
            )
        }
        "translate_node" => {
            let (tid, nid, lang): (String, String, Option<String>) = match parse_params(params_json)
            {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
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
            let (tid, content, lane, atts, ctx): (
                String,
                String,
                SteeringLane,
                Vec<AttachmentInput>,
                Vec<ResolvedContextItem>,
            ) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .enqueue_steering(tid, content, lane, atts, ctx)
                    .await
                    .and_then(|s| encode_steering_message(&s))
                    .map(BinaryRpcPayload::SteeringMessageBytes),
            )
        }
        "list_pending_steering" => {
            let (tid,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .list_pending_steering(tid)
                    .await
                    .and_then(|s| encode_steering_messages(&s))
                    .map(BinaryRpcPayload::SteeringMessagesBytes),
            )
        }
        "promote_steering" => {
            let (sid,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .promote_steering(sid)
                    .await
                    .and_then(|s| encode_opt_steering_message(s.as_ref()))
                    .map(BinaryRpcPayload::OptSteeringMessageBytes),
            )
        }
        "take_steering_message" => {
            let (tid, sid): (String, Option<String>) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .take_steering_message(tid, sid)
                    .await
                    .and_then(|s| encode_opt_steering_message(s.as_ref()))
                    .map(BinaryRpcPayload::OptSteeringMessageBytes),
            )
        }
        "list_checkpoints" => {
            let (tid, limit): (String, u32) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .list_checkpoints(tid, limit)
                    .await
                    .and_then(|c| encode_checkpoints(&c))
                    .map(BinaryRpcPayload::CheckpointsBytes),
            )
        }
        "list_todos_for_branch" => {
            let (tid, head): (String, Option<String>) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .list_todos_for_branch(tid, head)
                    .await
                    .and_then(|t| encode_todos(&t))
                    .map(BinaryRpcPayload::TodosBytes),
            )
        }
        "list_background_tasks" => {
            let (tid, limit): (Option<String>, u32) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .list_background_tasks(tid, limit)
                    .await
                    .and_then(|b| encode_background_tasks(&b))
                    .map(BinaryRpcPayload::BackgroundTasksBytes),
            )
        }
        "get_background_task_output" => {
            let (task_id,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .get_background_task_output(task_id)
                    .await
                    .and_then(|b| encode_opt_background_task(b.as_ref()))
                    .map(BinaryRpcPayload::OptBackgroundTaskBytes),
            )
        }
        "get_thread_goal" => {
            let (tid,): (String,) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .get_thread_goal(tid)
                    .await
                    .and_then(|g| encode_opt_goal(g.as_ref()))
                    .map(BinaryRpcPayload::OptGoalBytes),
            )
        }
        "set_thread_goal" => {
            let (tid, objective): (String, String) = match parse_params(params_json) {
                Ok(v) => v,
                Err(e) => return Some(Err(e)),
            };
            Some(
                engine
                    .set_thread_goal(tid, objective)
                    .await
                    .and_then(|g| encode_opt_goal(g.as_ref()))
                    .map(BinaryRpcPayload::OptGoalBytes),
            )
        }
        _ => None,
    }
}
