//! Pre-parsed and cached JSON schemas for built-in workspace and control tools.

use std::sync::LazyLock;

use serde_json::Value;

#[cfg(feature = "desktop-host")]
const READONLY_SCHEMA_JSON: [&str; 5] = [
    r#"{"name":"glob","description":"Find workspace files matching a glob pattern.","parameters":{"type":"object","properties":{"pattern":{"type":"string"}},"required":["pattern"]}}"#,
    r#"{"name":"grep","description":"Search workspace text files with regex.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"subpath":{"type":"string"}},"required":["pattern"]}}"#,
    r#"{"name":"read","description":"Read a workspace file (numbered lines), list a folder, or open a thread spill `blob:<name>`.","parameters":{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}}"#,
    r#"{"name":"web_fetch","description":"Fetch a public HTTP/HTTPS URL as clean Markdown or text.","parameters":{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}}"#,
    r#"{"name":"web_search","description":"Search the public web and return ranked results.","parameters":{"type":"object","properties":{"query":{"type":"string"},"max_results":{"type":"integer"}},"required":["query"]}}"#,
];

#[cfg(not(feature = "desktop-host"))]
const READONLY_SCHEMA_JSON: [&str; 2] = [
    r#"{"name":"web_fetch","description":"Fetch a public HTTP/HTTPS URL as clean Markdown or text.","parameters":{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}}"#,
    r#"{"name":"web_search","description":"Search the public web and return ranked results.","parameters":{"type":"object","properties":{"query":{"type":"string"},"max_results":{"type":"integer"}},"required":["query"]}}"#,
];

#[cfg(feature = "desktop-host")]
const WRITE_SCHEMA_JSON: [&str; 2] = [
    r#"{"name":"edit","description":"Replace text in a workspace file (single or batch `edits`) with automatic rewind checkpoint.","parameters":{"type":"object","properties":{"path":{"type":"string"},"target":{"type":"string"},"replacement":{"type":"string"},"replace_all":{"type":"boolean"},"edits":{"type":"array","items":{"type":"object","properties":{"target":{"type":"string"},"replacement":{"type":"string"}},"required":["target","replacement"]}}},"required":["path"]}}"#,
    r#"{"name":"shell","description":"Run a shell command in the workspace. Pass `timeout_secs` (1-3600) to wait synchronously, or `background: true` for async wakeup.","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout_secs":{"type":"integer"},"background":{"type":"boolean"},"is_daemon":{"type":"boolean"}},"required":["command"]}}"#,
];

#[cfg(not(feature = "desktop-host"))]
const WRITE_SCHEMA_JSON: [&str; 1] = [
    r#"{"name":"shell","description":"Run a shell command in the workspace. Pass `timeout_secs` (1-3600) to wait synchronously, or `background: true` for async wakeup.","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout_secs":{"type":"integer"},"background":{"type":"boolean"},"is_daemon":{"type":"boolean"}},"required":["command"]}}"#,
];

#[cfg(feature = "desktop-host")]
const TASK_CONTROL_SCHEMA_JSON: &str = r#"{"name":"task_control","description":"List, inspect, send stdin to, or kill background shell tasks in this chat.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["list","status","send_input","kill"]},"task_id":{"type":"string"},"input":{"type":"string"}},"required":["action"]}}"#;

static READONLY_BUILTIN_SCHEMAS: LazyLock<Vec<Value>> =
    LazyLock::new(|| build_builtin_schemas(false));
static WRITE_BUILTIN_SCHEMAS: LazyLock<Vec<Value>> = LazyLock::new(|| build_builtin_schemas(true));
#[cfg(feature = "desktop-host")]
static TASK_CONTROL_SCHEMA: LazyLock<Value> =
    LazyLock::new(|| parse_schema(TASK_CONTROL_SCHEMA_JSON));

pub(crate) fn parse_schema(raw: &str) -> Value {
    serde_json::from_str(raw).unwrap_or(Value::Null)
}

fn build_builtin_schemas(include_write_tools: bool) -> Vec<Value> {
    let mut tools: Vec<Value> = READONLY_SCHEMA_JSON.into_iter().map(parse_schema).collect();
    if include_write_tools {
        tools.extend(WRITE_SCHEMA_JSON.into_iter().map(parse_schema));
    }
    #[cfg(feature = "desktop-host")]
    tools.extend(crate::fs_tools::schemas(include_write_tools));
    bistre_protocol::sort_by_thin(&mut tools, &mut |a, b| {
        let an = a.get("name").and_then(Value::as_str).unwrap_or("");
        let bn = b.get("name").and_then(Value::as_str).unwrap_or("");
        an.cmp(bn)
    });
    tools
}

/// Deterministically sorted JSON tool schemas (alphabetical by name) for LLM prompt-cache stability.
pub(crate) fn builtin_tool_schemas(include_write_tools: bool) -> Vec<Value> {
    if include_write_tools {
        WRITE_BUILTIN_SCHEMAS.clone()
    } else {
        READONLY_BUILTIN_SCHEMAS.clone()
    }
}

/// Conditional `task_control` schema offered only when the chat has background tasks.
#[cfg(feature = "desktop-host")]
pub(crate) fn task_control_schema() -> Value {
    TASK_CONTROL_SCHEMA.clone()
}
