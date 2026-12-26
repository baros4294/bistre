//! Reusable prompt library records shared across storage, core, daemon IPC, and FFI.

use serde::{Deserialize, Serialize};

/// Scope of a reusable prompt template in the local prompt library.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptScope {
    /// Assistant system instruction preset accessible from Settings > Assistants.
    System,
    /// User-facing prompt template accessible from the chat composer `/` menu and picker.
    #[default]
    #[serde(other)]
    User,
}

impl PromptScope {
    /// Canonical SQLite storage string for this scope.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::System => "system",
        }
    }

    /// Parses a stored SQLite scope string, returning `None` for unknown values.
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "user" => Some(Self::User),
            "system" => Some(Self::System),
            _ => None,
        }
    }
}

/// Structured reusable prompt template stored in local SQLite (`prompt_templates`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptTemplateRecord {
    #[serde(default)]
    pub id: String,
    pub title: String,
    pub body: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub scope: PromptScope,
    #[serde(default)]
    pub is_builtin: bool,
    #[serde(default)]
    pub is_hidden: bool,
    #[serde(default)]
    pub usage_count: u64,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// Typed command envelope for prompt library mutations and bundle transfer over RPC.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum PromptLibraryCommand {
    Save { prompt: PromptTemplateRecord },
    Delete { id: String },
    SetHidden { id: String, is_hidden: bool },
    IncrementUsage { id: String },
    ExportJson,
    ImportJson { raw_json: String },
}

crate::impl_tagged_deserialize!(
    PromptLibraryCommand,
    tag = "op",
    variants = {
        Save => "save" { prompt: PromptTemplateRecord },
        Delete => "delete" { id: String },
        SetHidden => "set_hidden" { id: String, is_hidden: bool },
        IncrementUsage => "increment_usage" { id: String },
        ExportJson => "export_json",
        ImportJson => "import_json" { raw_json: String },
    }
);

/// Typed result envelope returned by `prompt_library_command`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PromptLibraryResult {
    Saved { prompt: PromptTemplateRecord },
    Ok,
    Exported { json: String },
    Imported { count: u32 },
}

crate::impl_tagged_deserialize!(
    PromptLibraryResult,
    tag = "kind",
    variants = {
        Saved => "saved" { prompt: PromptTemplateRecord },
        Ok => "ok",
        Exported => "exported" { json: String },
        Imported => "imported" { count: u32 },
    }
);
