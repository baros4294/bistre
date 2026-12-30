//! RPC wait-budget and replay-safety classification shared between `bistre-core` and
//! `bistre-ipc-client` so IPC-only desktop builds enforce identical `D5-6` non-replay
//! semantics without linking `bistre-core`.

/// How long a local IPC call may wait for the daemon's reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RpcWaitKind {
    /// Quick read or write (`IPC_REPLY_TIMEOUT`).
    Reply,
    /// Long-running daemon work: run, download, picker, or tool call (`IPC_WORK_REPLY_TIMEOUT`).
    Work,
}

/// Replay safety classification for every local IPC RPC (`D5-6`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RpcMutabilityKind {
    /// Pure read / query / export with zero side effects.
    Idempotent,
    /// State mutation, turn submission, tool execution, or wallet spend (NEVER auto-replayed).
    Mutating,
}

/// Classifies an IPC method name into its wait tier and replay-safety class.
///
/// Fails closed to `(RpcWaitKind::Reply, RpcMutabilityKind::Mutating)` for any unknown method.
#[must_use]
pub fn classify_rpc_method(method: &str) -> (RpcWaitKind, RpcMutabilityKind) {
    let method = method.strip_prefix("bin:").unwrap_or(method);
    let wait = if is_work_rpc(method) {
        RpcWaitKind::Work
    } else {
        RpcWaitKind::Reply
    };
    let mutability = if is_idempotent_rpc(method) {
        RpcMutabilityKind::Idempotent
    } else {
        RpcMutabilityKind::Mutating
    };
    (wait, mutability)
}

fn is_work_rpc(method: &str) -> bool {
    matches!(
        method,
        "lookup_model_catalog_info"
            | "resolve_provider_model_catalog"
            | "fetch_provider_models"
            | "send_and_stream_reply"
            | "send_and_stream_reply_with_attachments"
            | "send_and_stream_reply_with_context"
            | "import_threads_json"
            | "clean_unused_storage_files"
            | "start_live_voice_session"
            | "regenerate_reply"
            | "edit_user_node_and_stream"
            | "fork_thread"
            | "delete_from_node"
            | "clear_thread_messages"
            | "edit_reply"
            | "ask_side_question"
            | "regenerate_reply_guided"
            | "continue_turn"
            | "draft_next_message"
            | "install_skill"
            | "save_reply_as_skill"
            | "export_chats_zip"
            | "import_chats_zip"
            | "request_data_wipe"
            | "cancel_data_wipe"
            | "unlock_vault"
            | "reset_vault"
            | "export_thread"
            | "export_wallet_ledger"
            | "backup_database"
            | "restore_database"
            | "search_mcp_registry"
            | "check_for_updates"
            | "stage_update"
            | "reinstall_update"
            | "install_staged_update"
            | "context_breakdown"
            | "prune_thread_context"
            | "resolve_context_mentions"
            | "refresh_prices"
            | "rewind_checkpoint"
            | "preview_rewind"
            | "execute_rewind"
            | "discover_mcp_server"
            | "set_mcp_token"
            | "has_mcp_token"
            | "discover_skills"
            | "start_scheduled_run"
            | "inspect_next_request"
            | "transcribe_dictation_audio"
            | "local_stt_download_model"
            | "local_stt_remove_model"
            | "generate_thread_title"
            | "translate_node"
            | "synthesize_speech"
            | "_host_linux_call"
    )
}

const IDEMPOTENT_RPCS: &[&str] = &[
    "health",
    "reclaim_idle_memory",
    "daemon_version_probe",
    "boot_snapshot",
    "load_thread_snapshot",
    "list_providers",
    "get_provider_api_keys",
    "lookup_model_catalog_info",
    "resolve_provider_model_catalog",
    "fetch_provider_models",
    "list_assistants",
    "list_threads",
    "list_threads_page",
    "export_settings_json",
    "list_storage_files",
    "list_excluded_nodes",
    "get_thread_goal",
    "raw_exchange",
    "diagnostic_log",
    "list_chat_files",
    "list_app_skills",
    "data_wipe_pending",
    "export_thread",
    "storage_stats",
    "wallet_daily_spend_micros",
    "search_mcp_registry",
    "thread_spend_micros",
    "wallet_usage_by_purpose",
    "wallet_spend_breakdown",
    "export_wallet_ledger",
    "check_for_updates",
    "pending_update_version",
    "list_nodes",
    "load_draft",
    "load_settings",
    "get_settings_projection",
    "get_thread_render_projection",
    "unfold_branch",
    "wallet_spend_micros",
    "search_nodes",
    "search_nodes_filtered",
    "list_agent_runs",
    "list_background_tasks",
    "get_background_task_output",
    "list_run_steps",
    "list_pending_steering",
    "power_guard_status",
    "replay_events_after",
    "latest_event_cursor",
    "model_context_tokens",
    "context_breakdown",
    "pending_tool_approvals",
    "list_checkpoints",
    "preview_rewind",
    "get_checkpoint_diff",
    "get_checkpoint_blob",
    "get_context_start_pin",
    "discover_mcp_server",
    "has_mcp_token",
    "get_kv_meta",
    "list_memory_entries",
    "discover_skills",
    "load_skill_body",
    "list_thread_grounding",
    "workspace_hooks_status",
    "list_cron_jobs",
    "inspect_next_request",
    "export_provider_share_code",
    "list_nodes_window",
    "list_nodes_window_around",
    "list_thread_summary",
    "list_pinned_nodes",
    "list_tree_outline",
    "list_unread_done_summary",
    "thread_history_rev",
    "list_subagent_transcript",
    "list_skills_state",
    "resolve_context_mentions",
    "list_todos_for_branch",
    "local_stt_status",
    "_host_linux_clipboard",
];

fn is_idempotent_rpc(method: &str) -> bool {
    IDEMPOTENT_RPCS.contains(&method)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_methods_fail_closed_to_mutating_reply() {
        assert_eq!(
            classify_rpc_method("unknown_future_rpc"),
            (RpcWaitKind::Reply, RpcMutabilityKind::Mutating)
        );
        assert_eq!(
            classify_rpc_method("list_unread_done_summary"),
            (RpcWaitKind::Reply, RpcMutabilityKind::Idempotent)
        );
        assert_eq!(
            classify_rpc_method("send_and_stream_reply"),
            (RpcWaitKind::Work, RpcMutabilityKind::Mutating)
        );
        assert_eq!(
            classify_rpc_method("boot_snapshot"),
            (RpcWaitKind::Reply, RpcMutabilityKind::Idempotent)
        );
        assert_eq!(
            classify_rpc_method("get_checkpoint_blob"),
            (RpcWaitKind::Reply, RpcMutabilityKind::Idempotent)
        );
        assert_eq!(
            classify_rpc_method("get_checkpoint_diff"),
            (RpcWaitKind::Reply, RpcMutabilityKind::Idempotent)
        );
        assert_eq!(
            classify_rpc_method("resolve_context_mentions"),
            (RpcWaitKind::Work, RpcMutabilityKind::Idempotent)
        );
        assert_eq!(
            classify_rpc_method("bin:restore_database"),
            classify_rpc_method("restore_database")
        );
        assert_eq!(
            classify_rpc_method("bin:list_cron_jobs"),
            classify_rpc_method("list_cron_jobs")
        );
        assert_eq!(
            crate::RunStatus::try_parse(crate::RunStatus::ReviewPending.as_str()),
            Some(crate::RunStatus::ReviewPending)
        );
    }
}
