//! Built-in tool schema collector and `ask_user` dispatch (Spec 04, ADR-0022).

use std::collections::HashMap;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ThreadMode, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::agent_tools::ToolPermission;
use crate::tools::{ToolExecutionOutput, compute_unified_diff};

const MAX_QUESTION_CHARS: usize = 2_000;
const MAX_ASK_OPTIONS: usize = 4;
const MAX_OPTION_CHARS: usize = 120;

/// What the model reads back after `ask_user`; the run then ends until the user writes.
pub(crate) const ASK_USER_RESULT: &str =
    "The user sees your question. Their answer arrives as their next message.";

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
    let web_fetch_explicit = matches!(
        permissions.get("web_fetch"),
        Some(ToolPermission::Allow | ToolPermission::Ask)
    );
    for tool in crate::tools::builtin_tool_schemas(include_write_tools) {
        let Some(name) = tool.get("name").and_then(Value::as_str) else {
            continue;
        };
        if permissions.get(crate::agent_tools::permission_key(name)) == Some(&ToolPermission::Off) {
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
            let Some(name) = tool.get("name").and_then(Value::as_str) else {
                continue;
            };
            let explicit = matches!(
                permissions.get(name),
                Some(ToolPermission::Allow | ToolPermission::Ask)
            );
            if (shell_unavailable || explicit)
                && permissions.get(crate::agent_tools::permission_key(name))
                    != Some(&ToolPermission::Off)
            {
                schemas.push(tool);
            }
        }
    }
    let has_skills = crate::skill_install::has_app_skills(storage)
        || (has_workspace && crate::agent_context::workspace_has_any_skills(storage));
    if has_skills && permissions.get("skill_load") != Some(&ToolPermission::Off) {
        schemas.push(crate::agent_context::skill_load_schema());
    }
    if has_workspace && permissions.get("ask_user") != Some(&ToolPermission::Off) {
        schemas.push(ask_user_schema());
    }
    if has_workspace
        && matches!(
            permissions.get("agent_delegate"),
            Some(ToolPermission::Allow | ToolPermission::Ask)
        )
    {
        schemas.push(crate::delegate::schema());
    }
    let memory_active = matches!(
        permissions.get("agent_memory"),
        Some(ToolPermission::Allow | ToolPermission::Ask)
    ) || storage
        .list_memory_entries(None)
        .is_ok_and(|entries| !entries.is_empty());
    if memory_active && permissions.get("agent_memory") != Some(&ToolPermission::Off) {
        schemas.push(crate::agent_context::agent_memory_schema());
    }
    if thread_mode != ThreadMode::Plan
        && !policy_unreadable
        && crate::computer_use::is_computer_use_enabled(storage)
        && permissions.get("computer_use") != Some(&ToolPermission::Off)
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
        "parameters": {
            "type": "object",
            "properties": {
                "question": { "type": "string" },
                "options": { "type": "array", "items": { "type": "string" } }
            },
            "required": ["question"]
        }
    })
}

/// Dispatches `ask_user` and `diff`.
pub(crate) fn dispatch(tool_name: &str, args: &Value) -> BistreResult<ToolExecutionOutput> {
    match tool_name {
        "ask_user" => ask_user(args),
        "diff" => diff_texts(args),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "unknown_tool",
        )),
    }
}

fn diff_texts(args: &Value) -> BistreResult<ToolExecutionOutput> {
    let before = args
        .get("before")
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let after = args
        .get("after")
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let unified = compute_unified_diff(before, after);
    Ok(ToolExecutionOutput {
        tool_name: "diff".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: "computed diff".to_owned(),
        output_text: unified.clone(),
        diff_text: Some(unified),
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// Reads an optional non-negative integer JSON argument as `usize`, logging overflow.
pub(crate) fn opt_usize(args: &Value, key: &str) -> Option<usize> {
    let raw = args.get(key).and_then(Value::as_u64)?;
    match usize::try_from(raw) {
        Ok(n) => Some(n),
        Err(err) => {
            tracing::debug!(key, %err, "integer argument out of usize range");
            None
        }
    }
}

/// Checks the question; the feed shows it and the run waits for the user's answer.
fn ask_user(args: &Value) -> BistreResult<ToolExecutionOutput> {
    let question = args
        .get("question")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|q| !q.is_empty() && q.chars().count() <= MAX_QUESTION_CHARS)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "question"))?;
    check_ask_options(args.get("options"))?;
    Ok(ToolExecutionOutput {
        tool_name: "ask_user".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: question.chars().take(MAX_OPTION_CHARS).collect(),
        output_text: ASK_USER_RESULT.to_owned(),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// `ask_user` options: absent, or up to [`MAX_ASK_OPTIONS`] short non-empty strings.
fn check_ask_options(options: Option<&Value>) -> BistreResult<()> {
    let ok = match options {
        None | Some(Value::Null) => true,
        Some(Value::Array(items)) => {
            items.len() <= MAX_ASK_OPTIONS
                && items.iter().all(|item| {
                    item.as_str().is_some_and(|t| {
                        !t.trim().is_empty() && t.chars().count() <= MAX_OPTION_CHARS
                    })
                })
        }
        Some(_) => false,
    };
    if ok {
        Ok(())
    } else {
        Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "options",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ask_user_validates_question_and_options() -> Result<(), Box<dyn std::error::Error>> {
        let out = dispatch(
            "ask_user",
            &json!({ "question": "Proceed?", "options": ["Yes", "No"] }),
        )?;
        assert!(out.ok);
        assert_eq!(out.output_text, ASK_USER_RESULT);
        assert!(dispatch("ask_user", &json!({ "question": "   " })).is_err());
        assert!(
            dispatch(
                "ask_user",
                &json!({ "question": "Pick", "options": ["1", "2", "3", "4", "5"] })
            )
            .is_err()
        );
        assert!(dispatch("calc_eval", &json!({ "expression": "1+1" })).is_err());
        assert!(dispatch("dice_roll", &json!({ "notation": "2d6" })).is_err());
        assert!(dispatch("todo_write", &json!({ "items": [] })).is_err());
        Ok(())
    }
}
