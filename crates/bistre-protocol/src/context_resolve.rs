//! Typed DTOs for Rust-side `@file`, `@diff`, `@memory`, `@thread`, and `@mcp`
//! context mention resolution shared across core, daemon IPC, and FFI.

use serde::{Deserialize, Serialize};

/// Supported `@` context mention kinds resolved natively in Rust.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ContextMentionKind {
    File,
    Diff,
    Memory,
    Thread,
    Mcp,
    #[serde(other)]
    Unknown,
}

impl ContextMentionKind {
    /// Returns the canonical wire tag for this mention kind.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::File => "file",
            Self::Diff => "diff",
            Self::Memory => "memory",
            Self::Thread => "thread",
            Self::Mcp => "mcp",
            Self::Unknown => "unknown",
        }
    }

    /// Parses a wire tag into a [`ContextMentionKind`].
    #[must_use]
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "file" => Self::File,
            "diff" => Self::Diff,
            "memory" => Self::Memory,
            "thread" => Self::Thread,
            "mcp" => Self::Mcp,
            _ => Self::Unknown,
        }
    }
}

/// One mention token requested for resolution (for example `@file:src/lib.rs`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextMentionRequest {
    pub kind: ContextMentionKind,
    /// Target path, query, thread ID, or `server_id:resource_uri` depending on `kind`.
    #[serde(default)]
    pub target: String,
}

/// Resolved context payload returned by the Rust engine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedContextItem {
    pub kind: ContextMentionKind,
    pub target: String,
    pub label: String,
    pub content: String,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_detail: Option<String>,
}

/// Compact UI chip metadata projected from a resolved context attachment without its 32 KiB body.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextAttachmentChip {
    pub kind: ContextMentionKind,
    #[serde(default)]
    pub target: String,
    pub label: String,
    #[serde(default)]
    pub truncated: bool,
}

impl From<&ResolvedContextItem> for ContextAttachmentChip {
    fn from(item: &ResolvedContextItem) -> Self {
        let label = item.label.trim();
        let display = if label.is_empty() {
            if item.target.trim().is_empty() {
                format!("@{}", item.kind.as_str())
            } else {
                format!("@{}:{}", item.kind.as_str(), item.target.trim())
            }
        } else {
            label.to_owned()
        };
        Self {
            kind: item.kind,
            target: item.target.trim().to_owned(),
            label: display,
            truncated: item.truncated,
        }
    }
}

/// Formats structured context attachments into confined `<context>` blocks for LLM wire messages.
#[must_use]
pub fn format_context_attachment_blocks(items: &[ResolvedContextItem]) -> String {
    let mut blocks = Vec::new();
    for item in items {
        let body = item.content.trim();
        if !item.ok || body.is_empty() {
            continue;
        }
        let target = item.target.trim();
        let label = item.label.trim();
        let label = if label.is_empty() { target } else { label };
        let mut open = format!("<context kind=\"{}\"", escape_xml_attr(item.kind.as_str()));
        if !target.is_empty() {
            open.push_str(" target=\"");
            open.push_str(&escape_xml_attr(target));
            open.push('"');
        }
        if !label.is_empty() {
            open.push_str(" label=\"");
            open.push_str(&escape_xml_attr(label));
            open.push('"');
        }
        if item.truncated {
            open.push_str(" truncated=\"true\"");
        }
        open.push('>');
        blocks.push(format!("{open}\n{body}\n</context>"));
    }
    blocks.join("\n\n")
}

/// Splits legacy prepended `<context ...>...</context>` blocks from older stored user messages.
///
/// Returns `(chips, clean_prose)` so legacy messages render compact chips and clean prose without
/// mutating stored SQLite history.
#[must_use]
pub fn split_legacy_context_blocks(content: &str) -> (Vec<ContextAttachmentChip>, &str) {
    let mut rest = content;
    let mut chips = Vec::new();
    loop {
        let trimmed = rest.trim_start();
        let Some(after_open) = trimmed.strip_prefix("<context ") else {
            break;
        };
        let Some((attrs, body_start)) = after_open.split_once('>') else {
            break;
        };
        let Some((_, after_close)) = body_start.split_once("</context>") else {
            break;
        };
        if let Some(chip) = parse_legacy_context_chip(attrs) {
            chips.push(chip);
        }
        rest = after_close;
    }
    if chips.is_empty() {
        return (chips, content);
    }
    (chips, rest.trim_start_matches(['\r', '\n']))
}

fn parse_legacy_context_chip(attrs: &str) -> Option<ContextAttachmentChip> {
    let kind_raw = extract_xml_attr(attrs, "kind")?;
    let kind = ContextMentionKind::parse(&kind_raw);
    let target = extract_xml_attr(attrs, "target").unwrap_or_default();
    let label = extract_xml_attr(attrs, "label")
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            if target.is_empty() {
                format!("@{}", kind.as_str())
            } else {
                format!("@{}:{target}", kind.as_str())
            }
        });
    let truncated = extract_xml_attr(attrs, "truncated").as_deref() == Some("true");
    Some(ContextAttachmentChip {
        kind,
        target,
        label,
        truncated,
    })
}

fn extract_xml_attr(attrs: &str, name: &str) -> Option<String> {
    let needle = format!("{name}=\"");
    let (_, tail) = attrs.split_once(&needle)?;
    let (value, _) = tail.split_once('"')?;
    Some(value.replace("&quot;", "\"").replace("&amp;", "&"))
}

fn escape_xml_attr(raw: &str) -> String {
    raw.replace('&', "&amp;").replace('"', "&quot;")
}

/// Batch resolution response for one composer turn.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolveContextResponse {
    pub items: Vec<ResolvedContextItem>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_legacy_prepended_context_blocks_preserving_prose() {
        let raw = "<context kind=\"file\" target=\"src/lib.rs\" label=\"@file:src/lib.rs\">\nfn main() {}\n</context>\n\n<context kind=\"diff\" label=\"@diff\" truncated=\"true\">\n+hello\n</context>\n\nExplain this change.";
        let (chips, prose) = split_legacy_context_blocks(raw);
        assert_eq!(prose, "Explain this change.");
        assert_eq!(chips.len(), 2);
        assert_eq!(
            chips.first().map(|c| c.kind),
            Some(ContextMentionKind::File)
        );
        assert_eq!(
            chips.first().map(|c| c.label.as_str()),
            Some("@file:src/lib.rs")
        );
        assert_eq!(chips.get(1).map(|c| c.kind), Some(ContextMentionKind::Diff));
        assert_eq!(chips.get(1).map(|c| c.truncated), Some(true));
    }

    #[test]
    fn leaves_plain_prose_untouched() {
        let raw = "Hello world, no context blocks here.";
        let (chips, prose) = split_legacy_context_blocks(raw);
        assert_eq!(chips.len(), 0);
        assert_eq!(prose, raw);
    }
}
