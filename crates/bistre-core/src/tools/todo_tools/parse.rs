//! Pure command parsing, strict validation, deterministic ordering, and list formatting for `todo`.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, TodoItemRecord, TodoProofKind, TodoProofLink,
    TodoStatus,
};
use serde_json::{Map, Value};

const MAX_TODO_ID_BYTES: usize = 128;

struct TodoToolArgs<'a> {
    action: Option<&'a str>,
    id: Option<&'a str>,
    title: Option<&'a str>,
    details: Option<&'a str>,
    status: Option<&'a str>,
    priority: Option<u64>,
    proof_links: Option<&'a [Value]>,
}

fn opt_str<'a>(obj: &'a Map<String, Value>, key: &str) -> BistreResult<Option<&'a str>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_todo_args",
        )),
    }
}

fn opt_u64(obj: &Map<String, Value>, key: &str) -> BistreResult<Option<u64>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_u64().map(Some).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_args")
        }),
    }
}

fn opt_array<'a>(obj: &'a Map<String, Value>, key: &str) -> BistreResult<Option<&'a [Value]>> {
    match obj.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Array(arr)) => Ok(Some(arr.as_slice())),
        Some(_) => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_todo_args",
        )),
    }
}

fn parse_raw_args(args: &Value) -> BistreResult<TodoToolArgs<'_>> {
    let obj = args.as_object().ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_args")
    })?;
    let parsed = TodoToolArgs {
        action: opt_str(obj, "action")?,
        id: opt_str(obj, "id")?,
        title: opt_str(obj, "title")?,
        details: opt_str(obj, "details")?,
        status: opt_str(obj, "status")?,
        priority: opt_u64(obj, "priority")?,
        proof_links: opt_array(obj, "proof_links")?,
    };
    if let Some(items) = parsed.proof_links {
        for item in items {
            let entry = item.as_object().ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_args")
            })?;
            let _kind = opt_str(entry, "kind")?;
            let _target = opt_str(entry, "target")?;
            let _label = opt_str(entry, "label")?;
        }
    }
    Ok(parsed)
}

/// Validated non-empty todo identifier (bounded length, no control characters).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct TodoId(String);

impl TodoId {
    pub(super) fn parse(raw: Option<&str>) -> BistreResult<Self> {
        let value = required_field(raw, "id")?;
        if value.len() > MAX_TODO_ID_BYTES || value.chars().any(char::is_control) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_todo_id",
            ));
        }
        Ok(Self(value))
    }

    pub(super) fn into_inner(self) -> String {
        self.0
    }
}

/// Validated arguments for creating a todo item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct CreateTodoCommand {
    pub(super) title: String,
    pub(super) details: String,
    pub(super) status: TodoStatus,
    pub(super) priority: u8,
    pub(super) proof_links: Vec<TodoProofLink>,
}

/// Validated arguments for updating or completing a todo item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct UpdateTodoCommand {
    pub(super) id: TodoId,
    pub(super) title: Option<String>,
    pub(super) details: Option<String>,
    pub(super) status: Option<TodoStatus>,
    pub(super) priority: Option<u8>,
    pub(super) proof_links: Option<Vec<TodoProofLink>>,
}

/// Exhaustive parsed `todo` tool command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum TodoCommand {
    List,
    Create(CreateTodoCommand),
    Update(UpdateTodoCommand),
    Delete(TodoId),
}

enum TodoAction {
    List,
    Create,
    Update,
    Complete,
    Delete,
}

impl TodoAction {
    fn parse(raw: Option<&str>) -> BistreResult<Self> {
        let Some(action) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "missing_action",
            ));
        };
        match action {
            "list" => Ok(Self::List),
            "create" => Ok(Self::Create),
            "update" => Ok(Self::Update),
            "complete" => Ok(Self::Complete),
            "delete" => Ok(Self::Delete),
            _ => Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "unknown_todo_action",
            )),
        }
    }
}

/// Parses raw JSON tool arguments into a validated, exhaustive [`TodoCommand`].
pub(super) fn parse_todo_command(args: &Value) -> BistreResult<TodoCommand> {
    let parsed = parse_raw_args(args)?;
    let action = TodoAction::parse(parsed.action)?;
    match action {
        TodoAction::List => Ok(TodoCommand::List),
        TodoAction::Create => parse_create_command(&parsed).map(TodoCommand::Create),
        TodoAction::Update => parse_update_command(&parsed, false).map(TodoCommand::Update),
        TodoAction::Complete => parse_update_command(&parsed, true).map(TodoCommand::Update),
        TodoAction::Delete => TodoId::parse(parsed.id).map(TodoCommand::Delete),
    }
}

fn parse_create_command(parsed: &TodoToolArgs<'_>) -> BistreResult<CreateTodoCommand> {
    let title = required_field(parsed.title, "title")?;
    let details = trim_opt(parsed.details).unwrap_or_default();
    let status = parse_optional_status(parsed.status)?.unwrap_or(TodoStatus::Pending);
    let priority = parse_priority(parsed.priority)?.unwrap_or(0);
    let proof_links = match parsed.proof_links {
        Some(links) => parse_proof_links(links)?,
        None => Vec::new(),
    };
    Ok(CreateTodoCommand {
        title,
        details,
        status,
        priority,
        proof_links,
    })
}

fn parse_update_command(
    parsed: &TodoToolArgs<'_>,
    force_complete: bool,
) -> BistreResult<UpdateTodoCommand> {
    let id = TodoId::parse(parsed.id)?;
    let explicit_status = parse_optional_status(parsed.status)?;
    let status = if force_complete {
        if let Some(st) = explicit_status
            && st != TodoStatus::Completed
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "conflicting_todo_status",
            ));
        }
        Some(TodoStatus::Completed)
    } else {
        explicit_status
    };
    let title = match trim_opt(parsed.title) {
        Some(t) if t.is_empty() => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_todo_title",
            ));
        }
        other => other,
    };
    let details = trim_opt(parsed.details);
    let priority = parse_priority(parsed.priority)?;
    let proof_links = parsed.proof_links.map(parse_proof_links).transpose()?;
    if title.is_none()
        && details.is_none()
        && status.is_none()
        && priority.is_none()
        && proof_links.is_none()
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_todo_update",
        ));
    }
    Ok(UpdateTodoCommand {
        id,
        title,
        details,
        status,
        priority,
        proof_links,
    })
}

fn parse_optional_status(raw: Option<&str>) -> BistreResult<Option<TodoStatus>> {
    raw.map(|s| parse_status(s.trim())).transpose()
}

fn parse_status(raw: &str) -> BistreResult<TodoStatus> {
    match TodoStatus::parse(raw) {
        TodoStatus::Unknown => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_todo_status",
        )),
        status => Ok(status),
    }
}

fn trim_opt(raw: Option<&str>) -> Option<String> {
    raw.map(|s| s.trim().to_owned())
}

fn required_field(raw: Option<&str>, key: &str) -> BistreResult<String> {
    trim_opt(raw).filter(|s| !s.is_empty()).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, format!("missing_{key}"))
    })
}

fn parse_priority(raw: Option<u64>) -> BistreResult<Option<u8>> {
    let Some(n) = raw else {
        return Ok(None);
    };
    let parsed = u8::try_from(n).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_priority")
    })?;
    Ok(Some(parsed))
}

fn parse_proof_links(items: &[Value]) -> BistreResult<Vec<TodoProofLink>> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let entry = item.as_object().ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_args")
        })?;
        let target = trim_opt(opt_str(entry, "target")?)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_proof_link_target")
            })?;
        let kind_str = opt_str(entry, "kind")?
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_proof_link_kind")
            })?;
        let kind = match kind_str {
            "node" => TodoProofKind::Node,
            "file" => TodoProofKind::File,
            "command" => TodoProofKind::Command,
            "url" => TodoProofKind::Url,
            "note" => TodoProofKind::Note,
            _ => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "invalid_proof_link_kind",
                ));
            }
        };
        let label = trim_opt(opt_str(entry, "label")?).filter(|s| !s.is_empty());
        out.push(TodoProofLink {
            kind,
            target,
            label,
        });
    }
    Ok(out)
}

/// Orders todo items deterministically by `(position, created_at_ms, id)`.
pub(super) fn sort_todos_deterministically(items: &mut [TodoItemRecord]) {
    bistre_protocol::sort_by_thin(items, &mut |a, b| {
        a.position
            .cmp(&b.position)
            .then_with(|| a.created_at_ms.cmp(&b.created_at_ms))
            .then_with(|| a.id.cmp(&b.id))
    });
}

/// Formats a branch todo list for model consumption.
pub(super) fn format_todo_list(items: &[TodoItemRecord]) -> String {
    if items.is_empty() {
        return "No todo items on this branch.".to_owned();
    }
    let mut lines = Vec::new();
    for item in items {
        let mark = match item.status {
            TodoStatus::Completed => "[x]",
            TodoStatus::InProgress => "[~]",
            TodoStatus::Cancelled => "[-]",
            TodoStatus::Pending | TodoStatus::Unknown => "[ ]",
        };
        lines.push(format!("{mark} {} (id: {})", item.title, item.id));
        if !item.details.is_empty() {
            lines.push(format!("    {}", item.details));
        }
        for link in &item.proof_links {
            let kind = match link.kind {
                TodoProofKind::Node => "Node",
                TodoProofKind::File => "File",
                TodoProofKind::Command => "Command",
                TodoProofKind::Url => "Url",
                TodoProofKind::Note => "Note",
                TodoProofKind::Unknown => "Unknown",
            };
            lines.push(format!("    proof({kind}): {}", link.target));
        }
    }
    lines.join("\n")
}
