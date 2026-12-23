//! Built-in tool schema collector and `ask_user` dispatch (Spec 04, ADR-0022).

use std::collections::HashMap;

use bistre_protocol::{BistreResult, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ToolPermission as Perm, permission_key};
use crate::tool_spill::err_invalid;
use crate::tools::ToolExecutionOutput as Out;

const MAX_OPTION_CHARS: usize = 120;

/// What the model reads back after `ask_user`; the run then ends until the user writes.
pub(crate) const ASK_USER_RESULT: &str =
    "The user sees your question. Their answer arrives as their next message.";

/// What the model reads back after `exit_plan_mode`; the run pauses until the user approves or revises.
pub(crate) const EXIT_PLAN_MODE_RESULT: &str =
    "Plan presented to the user for approval. Await their confirmation before making edits.";

/// Collects all active built-in, workspace, skill, memory, and computer-use schemas
/// for one run step (split out of `agent_tools.rs`).
pub(crate) fn collect_builtin_schemas<S: std::hash::BuildHasher>(
    storage: &StorageHandle,
    thread_mode: ThreadMode,
    has_workspace: bool,
    web_search_on: bool,
    policy_unreadable: bool,
    permissions: &HashMap<String, Perm, S>,
) -> Vec<Value> {
    let mut schemas = Vec::new();
    let is_android = cfg!(target_os = "android");
    let can_mutate = thread_mode != ThreadMode::Plan && !policy_unreadable;
    let termux_shell_on = is_android
        && can_mutate
        && storage
            .load_settings()
            .is_ok_and(|s| s.termux_bridge_enabled);
    let include_write_tools = (has_workspace || termux_shell_on) && can_mutate;
    let allow_perm = |k: &str| permissions.get(k) != Some(&Perm::Off);
    let explicit_perm = |k: &str| matches!(permissions.get(k), Some(Perm::Allow | Perm::Ask));
    let web_fetch_explicit = explicit_perm("web_fetch");
    for tool in crate::tools::builtin_tool_schemas(include_write_tools) {
        let Some(name) = tool.get("name").and_then(Value::as_str) else {
            continue;
        };
        let allow = allow_perm(permission_key(name))
            && match name {
                "web_search" => web_search_on,
                "web_fetch" => web_search_on || web_fetch_explicit,
                "shell" if is_android => termux_shell_on,
                _ => has_workspace,
            };
        if allow {
            schemas.push(tool);
        }
    }
    // On platforms without shell (or when explicitly enabled), offer `fs_move` / `fs_delete`.
    let shell_unavailable = is_android && !termux_shell_on;
    if include_write_tools && has_workspace {
        for tool in crate::fs_tools::extra_manage_schemas() {
            if let Some(name) = tool.get("name").and_then(Value::as_str)
                && (shell_unavailable || explicit_perm(name))
                && allow_perm(permission_key(name))
            {
                schemas.push(tool);
            }
        }
    }
    let has_skills = crate::skill_install::has_app_skills(storage)
        || (has_workspace && crate::agent_context::workspace_has_any_skills(storage))
        || crate::skills::user_global_has_any_skills(storage);
    if has_skills && allow_perm("skill_load") {
        schemas.push(crate::agent_context::skill_load_schema());
    }
    if has_workspace && allow_perm("ask_user") {
        schemas.push(crate::tools::parse_schema(
            r#"{"name":"ask_user","description":"Ask the user one blocking question (up to 4 short options) and wait for their reply.","parameters":{"type":"object","properties":{"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}}},"required":["question"]}}"#,
        ));
    }
    if thread_mode == ThreadMode::Plan && allow_perm("exit_plan_mode") {
        schemas.push(crate::tools::parse_schema(
            r#"{"name":"exit_plan_mode","description":"Present the completed plan summary to the user for approval before switching to Act mode.","parameters":{"type":"object","properties":{"title":{"type":"string"},"summary":{"type":"string"}},"required":["summary"]}}"#,
        ));
    }
    if has_workspace && explicit_perm("agent_delegate") {
        schemas.push(crate::delegate::schema());
    }
    let memory_active = explicit_perm("agent_memory")
        || storage
            .list_memory_entries(None)
            .is_ok_and(|e| !e.is_empty());
    if memory_active && allow_perm("agent_memory") {
        schemas.push(crate::agent_context::agent_memory_schema());
    }
    if can_mutate
        && allow_perm("computer_use")
        && crate::computer_use::is_computer_use_enabled(storage)
    {
        schemas.push(crate::computer_use::computer_use_schema(is_android));
    }
    schemas
}

/// Dispatches `diff`, `ask_user`, and Plan-Mode-only `exit_plan_mode`.
pub(crate) fn dispatch(tool_name: &str, args: &Value, read_only: bool) -> BistreResult<Out> {
    match tool_name {
        "diff" => {
            let unified = crate::tools::compute_unified_diff(
                crate::agent_context::req_str(args, "before")?,
                crate::agent_context::req_str(args, "after")?,
            );
            Ok(Out {
                diff_text: Some(unified.clone()),
                ..Out::readonly("diff", "computed diff", &unified)
            })
        }
        "ask_user" => ask_user(args),
        "exit_plan_mode" if read_only => exit_plan_mode(args),
        _ => Err(err_invalid("unknown_tool")),
    }
}

fn req_bounded_str<'a>(args: &'a Value, key: &str, max_chars: usize) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.chars().count() <= max_chars)
        .ok_or_else(|| err_invalid(key))
}

/// Validates the plan summary; the feed shows the approval card and the run pauses.
fn exit_plan_mode(args: &Value) -> BistreResult<Out> {
    let summary = req_bounded_str(args, "summary", 8_000)?;
    let title = match args.get("title") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.trim().chars().count() <= 160 => {
            (!s.trim().is_empty()).then(|| s.trim().to_owned())
        }
        _ => return Err(err_invalid("title")),
    };
    let label = title.unwrap_or_else(|| summary.chars().take(MAX_OPTION_CHARS).collect());
    Ok(Out::readonly(
        "exit_plan_mode",
        label,
        EXIT_PLAN_MODE_RESULT,
    ))
}

/// Checks the question; the feed shows it and the run waits for the user's answer.
fn ask_user(args: &Value) -> BistreResult<Out> {
    let question = req_bounded_str(args, "question", 2_000)?;
    check_ask_options(args.get("options"))?;
    let label: String = question.chars().take(MAX_OPTION_CHARS).collect();
    Ok(Out::readonly("ask_user", label, ASK_USER_RESULT))
}

/// `ask_user` options: absent, or up to 4 short non-empty strings.
fn check_ask_options(options: Option<&Value>) -> BistreResult<()> {
    let valid = |v: &Value| {
        v.as_str()
            .is_some_and(|t| !t.trim().is_empty() && t.chars().count() <= MAX_OPTION_CHARS)
    };
    let ok = match options {
        None | Some(Value::Null) => true,
        Some(Value::Array(items)) => items.len() <= 4 && items.iter().all(valid),
        Some(_) => false,
    };
    ok.then_some(()).ok_or_else(|| err_invalid("options"))
}
