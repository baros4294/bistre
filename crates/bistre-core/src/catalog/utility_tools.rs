//! Built-in tool schema collector and `ask_user` dispatch (Spec 04, ADR-0022).

use std::collections::HashMap;
use std::sync::LazyLock;

use bistre_protocol::{BistreResult, ThreadMode};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_context::agent_memory_schema;
#[cfg(feature = "desktop-host")]
use crate::agent_context::{req_str, skill_load_schema, workspace_has_any_skills};
use crate::agent_tools::{ToolPermission as Perm, permission_key};
use crate::computer_use::{computer_use_schema, is_computer_use_enabled};
use crate::tool_spill::err_invalid;
#[cfg(feature = "desktop-host")]
use crate::tools::compute_unified_diff;
use crate::tools::{ToolExecutionOutput as Out, builtin_tool_schemas, parse_schema};

const MAX_OPTION_CHARS: usize = 120;

static ASK_USER_SCHEMA: LazyLock<Value> = LazyLock::new(|| {
    parse_schema(
        r#"{"name":"ask_user","description":"Ask the user one blocking question (up to 4 short options) and wait for their reply.","parameters":{"type":"object","properties":{"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}}},"required":["question"]}}"#,
    )
});

static EXIT_PLAN_MODE_SCHEMA: LazyLock<Value> = LazyLock::new(|| {
    parse_schema(
        r#"{"name":"exit_plan_mode","description":"Present the completed plan summary to the user for approval before switching to Act mode.","parameters":{"type":"object","properties":{"title":{"type":"string"},"summary":{"type":"string"}},"required":["summary"]}}"#,
    )
});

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
    let tool_name: fn(&Value) -> Option<&str> = |v| v.get("name").and_then(Value::as_str);

    let mut schemas = builtin_tool_schemas(include_write_tools);
    schemas.retain(|tool| {
        tool_name(tool).is_some_and(|name| {
            allow_perm(permission_key(name))
                && match name {
                    "web_search" => web_search_on,
                    "web_fetch" => web_search_on || explicit_perm("web_fetch"),
                    "shell" if is_android => termux_shell_on,
                    _ => has_workspace,
                }
        })
    });
    // On platforms without shell (or when explicitly enabled), offer `fs_move` / `fs_delete`.
    #[cfg(feature = "desktop-host")]
    if include_write_tools && has_workspace {
        let no_shell = is_android && !termux_shell_on;
        let mut extra = crate::fs_tools::extra_manage_schemas();
        extra.retain(|t| {
            tool_name(t)
                .is_some_and(|n| (no_shell || explicit_perm(n)) && allow_perm(permission_key(n)))
        });
        schemas.extend(extra);
        if !is_android
            && explicit_perm("speculative_edit")
            && allow_perm("edit")
            && allow_perm("shell")
        {
            schemas.push(crate::tools::speculative_edit::speculative_edit_schema());
        }
    }
    #[cfg(feature = "desktop-host")]
    if allow_perm("skill_load")
        && ((has_workspace && workspace_has_any_skills(storage))
            || crate::skills::user_global_has_any_skills(storage))
    {
        schemas.push(skill_load_schema());
    }
    if has_workspace && allow_perm("ask_user") {
        schemas.push(ASK_USER_SCHEMA.clone());
    }
    if thread_mode == ThreadMode::Plan && allow_perm("exit_plan_mode") {
        schemas.push(EXIT_PLAN_MODE_SCHEMA.clone());
    }
    if has_workspace && allow_perm("spawn_subagent") {
        schemas.push(crate::agent::spawn_subagent::spawn_subagent_schema());
    }
    if allow_perm("todo") {
        schemas.push(crate::tools::todo_tools::todo_tool_schema());
    }
    if allow_perm("agent_memory")
        && (explicit_perm("agent_memory")
            || storage
                .list_memory_entries(None)
                .is_ok_and(|e| !e.is_empty()))
    {
        schemas.push(agent_memory_schema());
    }
    if can_mutate && allow_perm("computer_use") && is_computer_use_enabled(storage) {
        schemas.push(computer_use_schema(is_android));
    }
    schemas
}

/// Dispatches `diff`, `ask_user`, and Plan-Mode-only `exit_plan_mode`.
pub(crate) fn dispatch(tool_name: &str, args: &Value, read_only: bool) -> BistreResult<Out> {
    match tool_name {
        #[cfg(feature = "desktop-host")]
        "diff" => {
            let diff = compute_unified_diff(req_str(args, "before")?, req_str(args, "after")?);
            Ok(Out {
                diff_text: Some(diff.clone()),
                ..Out::readonly("diff", "computed diff", &diff)
            })
        }
        #[cfg(not(feature = "desktop-host"))]
        "diff" => Err(err_invalid("workspace_tools_unsupported")),
        "ask_user" => ask_user(args),
        "exit_plan_mode" if read_only => exit_plan_mode(args),
        _ => Err(err_invalid("unknown_tool")),
    }
}

fn trim_bounded(val: Option<&Value>, max: usize) -> Option<&str> {
    val.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.chars().count() <= max)
}

/// Validates the plan summary; the feed shows the approval card and the run pauses.
fn exit_plan_mode(args: &Value) -> BistreResult<Out> {
    let summary = trim_bounded(args.get("summary"), 8_000).ok_or_else(|| err_invalid("summary"))?;
    let title = match args.get("title") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.trim().is_empty() => None,
        v => Some(trim_bounded(v, 160).ok_or_else(|| err_invalid("title"))?),
    };
    let label = title.map_or_else(
        || summary.chars().take(MAX_OPTION_CHARS).collect(),
        str::to_owned,
    );
    Ok(Out::readonly(
        "exit_plan_mode",
        label,
        EXIT_PLAN_MODE_RESULT,
    ))
}

/// Checks the question; the feed shows it and the run waits for the user's answer.
fn ask_user(args: &Value) -> BistreResult<Out> {
    let question =
        trim_bounded(args.get("question"), 2_000).ok_or_else(|| err_invalid("question"))?;
    let valid = |v: &Value| trim_bounded(Some(v), MAX_OPTION_CHARS).is_some();
    let ok = match args.get("options") {
        None | Some(Value::Null) => true,
        Some(Value::Array(items)) => items.len() <= 4 && items.iter().all(valid),
        Some(_) => false,
    };
    ok.then_some(()).ok_or_else(|| err_invalid("options"))?;
    let label: String = question.chars().take(MAX_OPTION_CHARS).collect();
    Ok(Out::readonly("ask_user", label, ASK_USER_RESULT))
}
