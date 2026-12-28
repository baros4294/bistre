//! Pre-parsed and cached typed tool definitions for built-in workspace and control tools.

use std::sync::LazyLock;

use crate::agent_tools::{WireFunctionDef, WireSchema};

#[cfg(feature = "desktop-host")]
const READONLY_SCHEMAS: [(&str, &str, &str); 5] = [
    (
        "glob",
        "Find workspace files matching a glob pattern.",
        r#"{"type":"object","properties":{"pattern":{"type":"string"}},"required":["pattern"]}"#,
    ),
    (
        "grep",
        "Search workspace text files with regex.",
        r#"{"type":"object","properties":{"pattern":{"type":"string"},"subpath":{"type":"string"}},"required":["pattern"]}"#,
    ),
    (
        "read",
        "Read a workspace file (numbered lines), list a folder, or open a thread spill `blob:<name>`.",
        r#"{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}"#,
    ),
    (
        "web_fetch",
        "Fetch a public HTTP/HTTPS URL as clean Markdown or text.",
        r#"{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}"#,
    ),
    (
        "web_search",
        "Search the public web and return ranked results.",
        r#"{"type":"object","properties":{"query":{"type":"string"},"max_results":{"type":"integer"}},"required":["query"]}"#,
    ),
];

#[cfg(not(feature = "desktop-host"))]
const READONLY_SCHEMAS: [(&str, &str, &str); 2] = [
    (
        "web_fetch",
        "Fetch a public HTTP/HTTPS URL as clean Markdown or text.",
        r#"{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}"#,
    ),
    (
        "web_search",
        "Search the public web and return ranked results.",
        r#"{"type":"object","properties":{"query":{"type":"string"},"max_results":{"type":"integer"}},"required":["query"]}"#,
    ),
];

#[cfg(feature = "desktop-host")]
const WRITE_SCHEMAS: [(&str, &str, &str); 2] = [
    (
        "edit",
        "Replace text in a workspace file (single or batch `edits`) with automatic rewind checkpoint.",
        r#"{"type":"object","properties":{"path":{"type":"string"},"target":{"type":"string"},"replacement":{"type":"string"},"replace_all":{"type":"boolean"},"edits":{"type":"array","items":{"type":"object","properties":{"target":{"type":"string"},"replacement":{"type":"string"}},"required":["target","replacement"]}}},"required":["path"]}"#,
    ),
    (
        "shell",
        "Run a shell command in the workspace. Pass `timeout_secs` (1-3600) to wait synchronously, or `background: true` for async wakeup.",
        r#"{"type":"object","properties":{"command":{"type":"string"},"timeout_secs":{"type":"integer"},"background":{"type":"boolean"},"is_daemon":{"type":"boolean"}},"required":["command"]}"#,
    ),
];

#[cfg(not(feature = "desktop-host"))]
const WRITE_SCHEMAS: [(&str, &str, &str); 1] = [(
    "shell",
    "Run a shell command in the workspace. Pass `timeout_secs` (1-3600) to wait synchronously, or `background: true` for async wakeup.",
    r#"{"type":"object","properties":{"command":{"type":"string"},"timeout_secs":{"type":"integer"},"background":{"type":"boolean"},"is_daemon":{"type":"boolean"}},"required":["command"]}"#,
)];

#[cfg(feature = "desktop-host")]
const TASK_CONTROL_PARAMS_JSON: &str = r#"{"type":"object","properties":{"action":{"type":"string","enum":["list","status","send_input","kill"]},"task_id":{"type":"string"},"input":{"type":"string"}},"required":["action"]}"#;

static READONLY_BUILTIN_SCHEMAS: LazyLock<Vec<WireFunctionDef>> =
    LazyLock::new(|| build_builtin_schemas(false));
static WRITE_BUILTIN_SCHEMAS: LazyLock<Vec<WireFunctionDef>> =
    LazyLock::new(|| build_builtin_schemas(true));
#[cfg(feature = "desktop-host")]
static TASK_CONTROL_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    parse_tool_def(
        "task_control",
        "List, inspect, send stdin to, or kill background shell tasks in this chat.",
        TASK_CONTROL_PARAMS_JSON,
    )
});

/// Parses and canonicalizes a static parameter schema JSON string into a shared [`WireSchema`].
pub(crate) fn parse_wire_schema(raw: &str) -> WireSchema {
    match WireSchema::from_json_str(raw) {
        Ok(schema) => schema,
        Err(err) => {
            tracing::warn!(%err, "failed to parse static tool parameter schema");
            WireSchema::default_object()
        }
    }
}

/// Builds a canonical [`WireFunctionDef`] from static metadata and a parameter schema JSON string.
pub(crate) fn parse_tool_def(name: &str, description: &str, params_json: &str) -> WireFunctionDef {
    WireFunctionDef::new(name, description, parse_wire_schema(params_json))
}

fn build_builtin_schemas(include_write_tools: bool) -> Vec<WireFunctionDef> {
    let mut tools: Vec<WireFunctionDef> = READONLY_SCHEMAS
        .into_iter()
        .map(|(name, desc, params)| parse_tool_def(name, desc, params))
        .collect();
    if include_write_tools {
        tools.extend(
            WRITE_SCHEMAS
                .into_iter()
                .map(|(name, desc, params)| parse_tool_def(name, desc, params)),
        );
    }
    #[cfg(feature = "desktop-host")]
    tools.extend(crate::fs_tools::schemas(include_write_tools));
    bistre_protocol::sort_by_thin(&mut tools, &mut |a, b| a.name.cmp(&b.name));
    tools
}

/// Deterministically sorted tool definitions (alphabetical by name) for LLM prompt-cache stability.
pub(crate) fn builtin_tool_schemas(include_write_tools: bool) -> Vec<WireFunctionDef> {
    if include_write_tools {
        WRITE_BUILTIN_SCHEMAS.clone()
    } else {
        READONLY_BUILTIN_SCHEMAS.clone()
    }
}

/// Conditional `task_control` definition offered only when the chat has background tasks.
#[cfg(feature = "desktop-host")]
pub(crate) fn task_control_schema() -> WireFunctionDef {
    TASK_CONTROL_SCHEMA.clone()
}
