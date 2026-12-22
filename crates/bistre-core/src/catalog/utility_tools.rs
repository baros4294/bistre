//! Built-in tool schema collector and `ask_user` dispatch (Spec 04, ADR-0022).

use std::collections::HashMap;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ThreadMode, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::agent_tools::ToolPermission;
use crate::tools::ToolExecutionOutput;

const MAX_QUESTION_CHARS: usize = 2_000;
const MAX_ASK_OPTIONS: usize = 4;
const MAX_OPTION_CHARS: usize = 120;
const MAX_PLAN_SUMMARY_CHARS: usize = 8_000;
const MAX_PLAN_TITLE_CHARS: usize = 160;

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
    permissions: &HashMap<String, ToolPermission, S>,
) -> Vec<Value> {
    let mut schemas = Vec::new();
    let termux_shell_on = cfg!(target_os = "android")
        && thread_mode != ThreadMode::Plan
        && !policy_unreadable
        && storage
            .load_settings()
            .is_ok_and(|s| s.termux_bridge_enabled);
    let include_write_tools =
        (has_workspace || termux_shell_on) && thread_mode != ThreadMode::Plan && !policy_unreadable;
    let allow_perm = |k: &str| permissions.get(k) != Some(&ToolPermission::Off);
    let explicit_perm = |k: &str| {
        matches!(
            permissions.get(k),
            Some(ToolPermission::Allow | ToolPermission::Ask)
        )
    };
    let web_fetch_explicit = explicit_perm("web_fetch");
    for tool in crate::tools::builtin_tool_schemas(include_write_tools) {
        let Some(name) = tool.get("name").and_then(Value::as_str) else {
            continue;
        };
        if !allow_perm(crate::agent_tools::permission_key(name)) {
            continue;
        }
        let allow = match name {
            "web_search" => web_search_on,
            "web_fetch" => web_search_on || web_fetch_explicit,
            "shell" if cfg!(target_os = "android") => termux_shell_on,
            _ => has_workspace,
        };
        if allow {
            schemas.push(tool);
        }
    }
    // On platforms without shell (or when explicitly enabled), offer `fs_move` / `fs_delete`.
    let shell_unavailable = cfg!(target_os = "android") && !termux_shell_on;
    if include_write_tools && has_workspace {
        for tool in crate::fs_tools::extra_manage_schemas() {
            if let Some(name) = tool.get("name").and_then(Value::as_str)
                && (shell_unavailable || explicit_perm(name))
                && allow_perm(crate::agent_tools::permission_key(name))
            {
                schemas.push(tool);
            }
        }
    }
    let has_skills = crate::skill_install::has_app_skills(storage)
        || (has_workspace && crate::agent_context::workspace_has_any_skills(storage));
    if has_skills && allow_perm("skill_load") {
        schemas.push(crate::agent_context::skill_load_schema());
    }
    if has_workspace && allow_perm("ask_user") {
        schemas.push(ask_user_schema());
    }
    if thread_mode == ThreadMode::Plan && allow_perm("exit_plan_mode") {
        schemas.push(exit_plan_mode_schema());
    }
    if has_workspace && explicit_perm("agent_delegate") {
        schemas.push(crate::delegate::schema());
    }
    let memory_active = explicit_perm("agent_memory")
        || storage
            .list_memory_entries(None)
            .is_ok_and(|entries| !entries.is_empty());
    if memory_active && allow_perm("agent_memory") {
        schemas.push(crate::agent_context::agent_memory_schema());
    }
    if thread_mode != ThreadMode::Plan
        && !policy_unreadable
        && crate::computer_use::is_computer_use_enabled(storage)
        && allow_perm("computer_use")
    {
        schemas.push(crate::computer_use::computer_use_schema(cfg!(
            target_os = "android"
        )));
    }
    schemas
}

fn ask_user_schema() -> Value {
    json!({
        "name": "ask_user",
        "description": format!("Ask the user one blocking question (up to {MAX_ASK_OPTIONS} short options) and wait for their reply."),
        "parameters": { "type": "object", "properties": {
            "question": { "type": "string" },
            "options": { "type": "array", "items": { "type": "string" } }
        }, "required": ["question"] }
    })
}

fn exit_plan_mode_schema() -> Value {
    json!({
        "name": "exit_plan_mode",
        "description": "Present the completed plan summary to the user for approval before switching to Act mode.",
        "parameters": { "type": "object", "properties": {
            "title": { "type": "string" },
            "summary": { "type": "string" }
        }, "required": ["summary"] }
    })
}

fn invalid_input(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

/// Dispatches `diff`, `ask_user`, and Plan-Mode-only `exit_plan_mode`.
pub(crate) fn dispatch(
    tool_name: &str,
    args: &Value,
    read_only: bool,
) -> BistreResult<ToolExecutionOutput> {
    match tool_name {
        "diff" => {
            let unified = crate::tools::compute_unified_diff(
                crate::agent_context::req_str(args, "before")?,
                crate::agent_context::req_str(args, "after")?,
            );
            Ok(ToolExecutionOutput {
                diff_text: Some(unified.clone()),
                ..read_only_output("diff", "computed diff".to_owned(), &unified)
            })
        }
        "ask_user" => ask_user(args),
        "exit_plan_mode" if read_only => exit_plan_mode(args),
        _ => Err(invalid_input("unknown_tool")),
    }
}

fn read_only_output(tool_name: &str, summary: String, output_text: &str) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: tool_name.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary,
        output_text: output_text.to_owned(),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    }
}

fn req_bounded_str<'a>(args: &'a Value, key: &str, max_chars: usize) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.chars().count() <= max_chars)
        .ok_or_else(|| invalid_input(key))
}

/// Validates the plan summary; the feed shows the approval card and the run pauses.
fn exit_plan_mode(args: &Value) -> BistreResult<ToolExecutionOutput> {
    let summary = req_bounded_str(args, "summary", MAX_PLAN_SUMMARY_CHARS)?;
    let title = match args.get("title") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.trim().chars().count() <= MAX_PLAN_TITLE_CHARS => {
            (!s.trim().is_empty()).then(|| s.trim().to_owned())
        }
        _ => return Err(invalid_input("title")),
    };
    let label = title.unwrap_or_else(|| summary.chars().take(MAX_OPTION_CHARS).collect());
    Ok(read_only_output(
        "exit_plan_mode",
        label,
        EXIT_PLAN_MODE_RESULT,
    ))
}

/// Checks the question; the feed shows it and the run waits for the user's answer.
fn ask_user(args: &Value) -> BistreResult<ToolExecutionOutput> {
    let question = req_bounded_str(args, "question", MAX_QUESTION_CHARS)?;
    check_ask_options(args.get("options"))?;
    Ok(read_only_output(
        "ask_user",
        question.chars().take(MAX_OPTION_CHARS).collect(),
        ASK_USER_RESULT,
    ))
}

/// `ask_user` options: absent, or up to [`MAX_ASK_OPTIONS`] short non-empty strings.
fn check_ask_options(options: Option<&Value>) -> BistreResult<()> {
    let valid = |item: &Value| {
        item.as_str()
            .is_some_and(|t| !t.trim().is_empty() && t.chars().count() <= MAX_OPTION_CHARS)
    };
    let ok = match options {
        None | Some(Value::Null) => true,
        Some(Value::Array(items)) => items.len() <= MAX_ASK_OPTIONS && items.iter().all(valid),
        Some(_) => false,
    };
    ok.then_some(()).ok_or_else(|| invalid_input("options"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ask_user_validates_question_and_options() -> Result<(), Box<dyn std::error::Error>> {
        let out = dispatch(
            "ask_user",
            &json!({ "question": "Proceed?", "options": ["Yes", "No"] }),
            false,
        )?;
        assert!(out.ok);
        assert_eq!(out.output_text, ASK_USER_RESULT);
        assert!(dispatch("ask_user", &json!({ "question": "   " }), false).is_err());
        assert!(
            dispatch(
                "ask_user",
                &json!({ "question": "Pick", "options": ["1", "2", "3", "4", "5"] }),
                false,
            )
            .is_err()
        );
        assert!(dispatch("calc_eval", &json!({ "expression": "1+1" }), false).is_err());
        assert!(dispatch("dice_roll", &json!({ "notation": "2d6" }), false).is_err());
        assert!(dispatch("todo_write", &json!({ "items": [] }), false).is_err());
        Ok(())
    }

    #[test]
    fn exit_plan_mode_validates_summary_and_is_plan_mode_only()
    -> Result<(), Box<dyn std::error::Error>> {
        let args = json!({ "title": "Refactor plan", "summary": "1. Read\n2. Edit" });
        assert!(dispatch("exit_plan_mode", &args, false).is_err());
        let out = dispatch("exit_plan_mode", &args, true)?;
        assert!(out.ok);
        assert_eq!(out.risk_tier, ToolRiskTier::Tier0ReadOnly);
        assert_eq!(out.summary, "Refactor plan");
        assert_eq!(out.output_text, EXIT_PLAN_MODE_RESULT);
        assert!(dispatch("exit_plan_mode", &json!({ "summary": "   " }), true).is_err());
        assert!(
            dispatch(
                "exit_plan_mode",
                &json!({ "summary": "ok", "title": 42 }),
                true,
            )
            .is_err()
        );

        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("plan_tools.sqlite"))?;
        let perms = HashMap::new();
        let act = collect_builtin_schemas(&storage, ThreadMode::Act, true, false, false, &perms);
        let plan = collect_builtin_schemas(&storage, ThreadMode::Plan, true, false, false, &perms);
        let has = |list: &[Value], name: &str| {
            list.iter()
                .any(|s| s.get("name").and_then(Value::as_str) == Some(name))
        };
        assert!(!has(&act, "exit_plan_mode"));
        assert!(has(&plan, "exit_plan_mode"));
        assert!(!has(&plan, "edit"));
        Ok(())
    }
}
