//! Binary RPC dispatch for the 34 secondary engine DTO RPCs returning `BinaryRpcPayload::RpcBytes`.

use bistre_protocol::{
    BinaryRpcPayload, BistreResult, ContextMentionRequest, CronJobRecord, RewindMode, RewindTarget,
    SearchNodesFilter, SubagentControlRequest, SubagentInspectMode,
};

use super::bin_rpc_codecs::{
    encode_rpc_bytes, encode_rpc_opt_bytes, write_chat_files, write_context_breakdown,
    write_inspected_request, write_model_catalog_map, write_opt_model_catalog_info,
    write_opt_raw_exchange, write_provider_models, write_prune_result,
    write_resolve_context_response, write_restore_database_result, write_rewind_execution_result,
    write_rewind_preview, write_search_hits, write_storage_files, write_storage_stats,
    write_unread_done_entries, write_update_check,
};
use super::bin_rpc_codecs_harness::{
    write_cron_job, write_cron_jobs, write_mcp_discovery_report, write_mcp_registry_page,
    write_memory_entries, write_memory_entry, write_opt_draft_text,
    write_opt_workspace_hooks_status, write_pending_tool_approvals, write_power_guard_status,
    write_skill_index_entries, write_skill_index_entry, write_skill_state_entries,
    write_skill_state_entry, write_staged_install, write_subagent_control_result,
    write_subagent_transcript_slice, write_thread_grounding,
};
use crate::EngineClient;
use crate::mcp::McpServerConfig;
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

pub(super) async fn dispatch_extra_binary_rpcs(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    if let Some(res) = dispatch_storage_and_catalog(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_thread_and_context(engine, method, params_json).await {
        return Some(res);
    }
    if let Some(res) = dispatch_subagent_and_rewind(engine, method, params_json).await {
        return Some(res);
    }
    dispatch_harness_extra(engine, method, params_json).await
}

async fn dispatch_storage_and_catalog(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "storage_stats" => Some(
            engine
                .storage_stats()
                .await
                .and_then(|v| encode_rpc_bytes(&v, write_storage_stats)),
        ),
        "restore_database" => {
            let (src,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .restore_database(src)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_restore_database_result)),
            )
        }
        "list_storage_files" => Some(
            engine
                .list_storage_files()
                .await
                .and_then(|v| encode_rpc_bytes(v.as_slice(), write_storage_files)),
        ),
        "check_for_updates" => {
            let (feed_url,) = parse_or_ret!(params_json, (Option<String>,));
            Some(
                engine
                    .check_for_updates(feed_url)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_update_check)),
            )
        }
        "install_staged_update" => Some(
            engine
                .install_staged_update()
                .await
                .and_then(|v| encode_rpc_bytes(&v, write_staged_install)),
        ),
        "lookup_model_catalog_info" => {
            let (pid, mid) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .lookup_model_catalog_info(pid, mid)
                    .await
                    .and_then(|v| encode_rpc_opt_bytes(v.as_ref(), write_opt_model_catalog_info)),
            )
        }
        "resolve_provider_model_catalog" => {
            let (pid, mids) = parse_or_ret!(params_json, (String, Vec<String>));
            Some(
                engine
                    .resolve_provider_model_catalog(pid, mids)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_model_catalog_map)),
            )
        }
        "fetch_provider_models" => {
            let (pid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .fetch_provider_models(pid)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_provider_models)),
            )
        }
        _ => None,
    }
}

async fn dispatch_thread_and_context(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "raw_exchange" => {
            let (req_id,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .raw_exchange(req_id)
                    .await
                    .and_then(|v| encode_rpc_opt_bytes(v.as_ref(), write_opt_raw_exchange)),
            )
        }
        "list_chat_files" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_chat_files(tid)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_chat_files)),
            )
        }
        "context_breakdown" => {
            let (tid, leaf, draft) = parse_or_ret!(params_json, (String, String, String));
            Some(
                engine
                    .context_breakdown(tid, leaf, draft)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_context_breakdown)),
            )
        }
        "prune_thread_context" => {
            let (tid, keep, target) = parse_or_ret!(params_json, (String, u32, Option<u64>));
            Some(
                engine
                    .prune_thread_context(tid, keep, target)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_prune_result)),
            )
        }
        "inspect_next_request" => {
            let (tid, draft) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .inspect_next_request(tid, draft)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_inspected_request)),
            )
        }
        "list_unread_done_summary" => Some(
            engine
                .list_unread_done_summary()
                .await
                .and_then(|v| encode_rpc_bytes(v.as_slice(), write_unread_done_entries)),
        ),
        "resolve_context_mentions" => {
            let (tid, mentions) = parse_or_ret!(params_json, (String, Vec<ContextMentionRequest>));
            Some(
                engine
                    .resolve_context_mentions(tid, mentions)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_resolve_context_response)),
            )
        }
        "search_nodes" => {
            let (q, tid, lim) = parse_or_ret!(params_json, (String, Option<String>, u32));
            Some(
                engine
                    .search_nodes(q, tid, lim)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_search_hits)),
            )
        }
        "search_nodes_filtered" => {
            let (q, tid, lim, filter) = parse_or_ret!(
                params_json,
                (String, Option<String>, u32, SearchNodesFilter)
            );
            Some(
                engine
                    .search_nodes_filtered(q, tid, lim, filter)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_search_hits)),
            )
        }
        "load_draft" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .load_draft(tid)
                    .await
                    .and_then(|v| encode_rpc_opt_bytes(v.as_ref(), write_opt_draft_text)),
            )
        }
        "list_thread_grounding" => {
            let (tid,) = parse_or_ret!(params_json, (String,));
            Some(
                engine
                    .list_thread_grounding(tid)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_thread_grounding)),
            )
        }
        _ => None,
    }
}

async fn dispatch_subagent_and_rewind(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "preview_rewind" => {
            let (tid, root, target) = parse_or_ret!(params_json, (String, String, RewindTarget));
            Some(
                engine
                    .preview_rewind(tid, root, target)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_rewind_preview)),
            )
        }
        "execute_rewind" => {
            let (tid, root, target, mode, ov, sk) = parse_or_ret!(
                params_json,
                (
                    String,
                    String,
                    RewindTarget,
                    RewindMode,
                    Vec<String>,
                    Vec<String>,
                )
            );
            Some(
                engine
                    .execute_rewind(tid, root, target, mode, ov, sk)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_rewind_execution_result)),
            )
        }
        "list_subagent_transcript" => {
            let (id, cursor, mode, range, max_chars) = parse_or_ret!(
                params_json,
                (
                    String,
                    Option<u32>,
                    SubagentInspectMode,
                    Option<(u32, u32)>,
                    Option<u32>,
                )
            );
            Some(
                engine
                    .list_subagent_transcript(id, cursor, mode, range, max_chars)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_subagent_transcript_slice)),
            )
        }
        "control_subagent" => {
            let (req,) = parse_or_ret!(params_json, (SubagentControlRequest,));
            Some(
                engine
                    .control_subagent(req)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_subagent_control_result)),
            )
        }
        "list_skills_state" => {
            let (tid,) = parse_or_ret!(params_json, (Option<String>,));
            Some(
                engine
                    .list_skills_state(tid)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_skill_state_entries)),
            )
        }
        "set_skill_enabled" => {
            let (slug, enabled, tid) = parse_or_ret!(params_json, (String, bool, Option<String>));
            Some(
                engine
                    .set_skill_enabled(slug, enabled, tid)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_skill_state_entry)),
            )
        }
        _ => None,
    }
}

async fn dispatch_harness_extra(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "power_guard_status" => Some(
            engine
                .power_guard_status()
                .await
                .and_then(|v| encode_rpc_bytes(&v, write_power_guard_status)),
        ),
        "set_android_power_state" => {
            let (fgs, unres) = parse_or_ret!(params_json, (bool, bool));
            Some(
                engine
                    .set_android_power_state(fgs, unres)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_power_guard_status)),
            )
        }
        "workspace_hooks_status" => {
            let (root,) = parse_or_ret!(params_json, (String,));
            Some(
                engine.workspace_hooks_status(root).await.and_then(|v| {
                    encode_rpc_opt_bytes(v.as_ref(), write_opt_workspace_hooks_status)
                }),
            )
        }
        "pending_tool_approvals" => Some(
            engine
                .pending_tool_approvals()
                .await
                .and_then(|v| encode_rpc_bytes(v.as_slice(), write_pending_tool_approvals)),
        ),
        "discover_mcp_server" => {
            let (server,) = parse_or_ret!(params_json, (McpServerConfig,));
            Some(
                engine
                    .discover_mcp_server(server)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_mcp_discovery_report)),
            )
        }
        "search_mcp_registry" => {
            let (query, cursor) = parse_or_ret!(params_json, (String, Option<String>));
            Some(
                engine
                    .search_mcp_registry(query, cursor)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_mcp_registry_page)),
            )
        }
        _ => dispatch_memory_skill_cron(engine, method, params_json).await,
    }
}

async fn dispatch_memory_skill_cron(
    engine: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> Option<BistreResult<BinaryRpcPayload>> {
    match method {
        "list_memory_entries" => {
            let (scope,) = parse_or_ret!(params_json, (Option<String>,));
            Some(
                engine
                    .list_memory_entries(scope)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_memory_entries)),
            )
        }
        "upsert_memory_entry" => {
            let (id, scope, scope_id, key, content, pinned) = parse_or_ret!(
                params_json,
                (Option<String>, String, String, String, String, bool)
            );
            Some(
                engine
                    .upsert_memory_entry(id, scope, scope_id, key, content, pinned)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_memory_entry)),
            )
        }
        "list_app_skills" => Some(
            engine
                .list_app_skills()
                .await
                .and_then(|v| encode_rpc_bytes(v.as_slice(), write_skill_index_entries)),
        ),
        "save_reply_as_skill" => {
            let (tid, nid) = parse_or_ret!(params_json, (String, String));
            Some(
                engine
                    .save_reply_as_skill(tid, nid)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_skill_index_entry)),
            )
        }
        "discover_skills" => {
            let (tid,) = parse_or_ret!(params_json, (Option<String>,));
            Some(
                engine
                    .discover_skills(tid)
                    .await
                    .and_then(|v| encode_rpc_bytes(v.as_slice(), write_skill_index_entries)),
            )
        }
        "list_cron_jobs" => Some(
            engine
                .list_cron_jobs()
                .await
                .and_then(|v| encode_rpc_bytes(v.as_slice(), write_cron_jobs)),
        ),
        "upsert_cron_job" => {
            let (job,) = parse_or_ret!(params_json, (CronJobRecord,));
            Some(
                engine
                    .upsert_cron_job(job)
                    .await
                    .and_then(|v| encode_rpc_bytes(&v, write_cron_job)),
            )
        }
        _ => None,
    }
}
