//! Flat table-driven binary RPC dispatch for the 47 secondary engine DTO RPCs
//! returning `BinaryRpcPayload::RpcBytes`.
//!
//! Each handler is a non-generic [`BinRpcHandler`] function pointer reusing
//! `bin_rpc` future wrappers (`finish_bin`, `finish_bin_slice`, `finish_bin_opt`)
//! and `engine_rpc` per-argument deserializers (`split_param_array_str`,
//! `parse_param_at`).

use bistre_protocol::{
    ContextMentionRequest, CreateTodoInput, CronJobRecord, RewindMode, RewindTarget,
    SearchNodesFilter, UpdateTodoPatch, write_search_hits, write_todo_item,
};

use super::bin_rpc::{BinRpcHandler, finish_bin, finish_bin_opt, finish_bin_slice, parse_bin_args};
use super::bin_rpc_codecs::{
    encode_rpc_bytes, encode_rpc_opt_bytes, write_chat_files, write_context_breakdown,
    write_draft_record, write_inspected_request, write_model_catalog_map,
    write_opt_model_catalog_info, write_opt_raw_exchange, write_provider_models,
    write_prune_result, write_resolve_context_response, write_restore_database_result,
    write_rewind_execution_result, write_rewind_preview, write_storage_files, write_storage_stats,
    write_unread_done_entries, write_update_check, write_wallet_spend_breakdown,
};
use super::bin_rpc_codecs_harness::{
    write_cron_job, write_cron_jobs, write_local_stt_status, write_mcp_discovery_report,
    write_mcp_registry_page, write_memory_entries, write_memory_entry,
    write_opt_workspace_hooks_status, write_pending_tool_approvals, write_power_guard_status,
    write_run_steps, write_skill_index_entries, write_skill_index_entry, write_skill_state_entries,
    write_skill_state_entry, write_staged_install, write_thread_grounding,
};
use crate::mcp::McpServerConfig;

macro_rules! extra_bin_entry {
    ($method:ident ($($arg:ident : $ty:ty),* $(,)?) => $write:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin(engine.$method($($arg),*), |v| {
                    encode_rpc_bytes(v, $write)
                }))
            }) as BinRpcHandler,
        )
    };
    (slice $method:ident ($($arg:ident : $ty:ty),* $(,)?) => $write:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin_slice(engine.$method($($arg),*), |v| {
                    encode_rpc_bytes(v, $write)
                }))
            }) as BinRpcHandler,
        )
    };
    (opt $method:ident ($($arg:ident : $ty:ty),* $(,)?) => $write:ident) => {
        (
            stringify!($method),
            (|engine, params| {
                parse_bin_args!(params; $($arg : $ty),*);
                Ok(finish_bin_opt(engine.$method($($arg),*), |v| {
                    encode_rpc_opt_bytes(v, $write)
                }))
            }) as BinRpcHandler,
        )
    };
}

pub(super) const EXTRA_BINARY_RPC_HANDLERS: &[(&str, BinRpcHandler)] = &[
    // Storage, wallet & catalog (9)
    extra_bin_entry!(storage_stats() => write_storage_stats),
    extra_bin_entry!(wallet_spend_breakdown(since: i64) => write_wallet_spend_breakdown),
    extra_bin_entry!(restore_database(src: String) => write_restore_database_result),
    extra_bin_entry!(slice list_storage_files() => write_storage_files),
    extra_bin_entry!(check_for_updates(feed_url: Option<String>) => write_update_check),
    extra_bin_entry!(install_staged_update() => write_staged_install),
    extra_bin_entry!(opt lookup_model_catalog_info(pid: String, mid: String) => write_opt_model_catalog_info),
    extra_bin_entry!(resolve_provider_model_catalog(pid: String, mids: Vec<String>) => write_model_catalog_map),
    extra_bin_entry!(slice fetch_provider_models(pid: String) => write_provider_models),
    // Thread, drafts, todos & context (13)
    extra_bin_entry!(opt raw_exchange(req_id: String) => write_opt_raw_exchange),
    extra_bin_entry!(slice list_chat_files(tid: String) => write_chat_files),
    extra_bin_entry!(save_draft(tid: String, text: String) => write_draft_record),
    extra_bin_entry!(create_todo(input: CreateTodoInput) => write_todo_item),
    extra_bin_entry!(update_todo(id: String, patch: UpdateTodoPatch) => write_todo_item),
    extra_bin_entry!(context_breakdown(tid: String, leaf: String, draft: String) => write_context_breakdown),
    extra_bin_entry!(prune_thread_context(tid: String, keep: u32, target: Option<u64>) => write_prune_result),
    extra_bin_entry!(inspect_next_request(tid: String, draft: String) => write_inspected_request),
    extra_bin_entry!(slice list_unread_done_summary() => write_unread_done_entries),
    extra_bin_entry!(resolve_context_mentions(tid: String, mentions: Vec<ContextMentionRequest>) => write_resolve_context_response),
    extra_bin_entry!(slice search_nodes(q: String, tid: Option<String>, lim: u32) => write_search_hits),
    extra_bin_entry!(slice search_nodes_filtered(q: String, tid: Option<String>, lim: u32, filter: SearchNodesFilter) => write_search_hits),
    extra_bin_entry!(slice list_thread_grounding(tid: String) => write_thread_grounding),
    // Rewind & skill state (4)
    extra_bin_entry!(preview_rewind(tid: String, root: String, target: RewindTarget) => write_rewind_preview),
    extra_bin_entry!(execute_rewind(tid: String, root: String, target: RewindTarget, mode: RewindMode, ov: Vec<String>, sk: Vec<String>) => write_rewind_execution_result),
    extra_bin_entry!(slice list_skills_state(tid: Option<String>) => write_skill_state_entries),
    extra_bin_entry!(set_skill_enabled(slug: String, enabled: bool, tid: Option<String>) => write_skill_state_entry),
    // Harness, run steps, power, hooks & MCP (7)
    extra_bin_entry!(slice list_run_steps(run_id: String) => write_run_steps),
    extra_bin_entry!(power_guard_status() => write_power_guard_status),
    extra_bin_entry!(set_android_power_state(fgs: bool, unres: bool) => write_power_guard_status),
    extra_bin_entry!(opt workspace_hooks_status(root: String) => write_opt_workspace_hooks_status),
    extra_bin_entry!(slice pending_tool_approvals() => write_pending_tool_approvals),
    extra_bin_entry!(discover_mcp_server(server: McpServerConfig) => write_mcp_discovery_report),
    extra_bin_entry!(search_mcp_registry(query: String, cursor: Option<String>) => write_mcp_registry_page),
    // Memory, skills & cron (7)
    extra_bin_entry!(slice list_memory_entries(scope: Option<String>) => write_memory_entries),
    extra_bin_entry!(upsert_memory_entry(id: Option<String>, scope: String, scope_id: String, key: String, content: String, pinned: bool) => write_memory_entry),
    extra_bin_entry!(slice list_app_skills() => write_skill_index_entries),
    extra_bin_entry!(install_skill(source: String) => write_skill_index_entry),
    extra_bin_entry!(save_reply_as_skill(tid: String, nid: String) => write_skill_index_entry),
    extra_bin_entry!(slice discover_skills(tid: Option<String>) => write_skill_index_entries),
    extra_bin_entry!(slice list_cron_jobs() => write_cron_jobs),
    extra_bin_entry!(upsert_cron_job(job: CronJobRecord) => write_cron_job),
    // Local STT (6)
    extra_bin_entry!(local_stt_status() => write_local_stt_status),
    extra_bin_entry!(local_stt_download_model(model_id: String) => write_local_stt_status),
    extra_bin_entry!(local_stt_cancel_download(model_id: String) => write_local_stt_status),
    extra_bin_entry!(local_stt_select_model(model_id: String) => write_local_stt_status),
    extra_bin_entry!(local_stt_remove_model(model_id: String) => write_local_stt_status),
    extra_bin_entry!(local_stt_unload() => write_local_stt_status),
];

#[cfg(any(test, feature = "desktop-ipc"))]
pub(crate) fn extra_binary_rpc_handler_names() -> Vec<&'static str> {
    EXTRA_BINARY_RPC_HANDLERS
        .iter()
        .map(|&(name, _)| name)
        .collect()
}
