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

#[derive(Deserialize)]
struct RawPromptLibraryCommand {
    op: String,
    #[serde(default)]
    prompt: Option<PromptTemplateRecord>,
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    is_hidden: Option<bool>,
    #[serde(default)]
    raw_json: Option<String>,
}

const PROMPT_COMMAND_VARIANTS: &[&str] = &[
    "save",
    "delete",
    "set_hidden",
    "increment_usage",
    "export_json",
    "import_json",
];

impl<'de> Deserialize<'de> for PromptLibraryCommand {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let raw = RawPromptLibraryCommand::deserialize(deserializer)?;
        match raw.op.as_str() {
            "save" => Ok(Self::Save {
                prompt: raw
                    .prompt
                    .ok_or_else(|| D::Error::missing_field("prompt"))?,
            }),
            "delete" => Ok(Self::Delete {
                id: raw.id.ok_or_else(|| D::Error::missing_field("id"))?,
            }),
            "set_hidden" => Ok(Self::SetHidden {
                id: raw.id.ok_or_else(|| D::Error::missing_field("id"))?,
                is_hidden: raw
                    .is_hidden
                    .ok_or_else(|| D::Error::missing_field("is_hidden"))?,
            }),
            "increment_usage" => Ok(Self::IncrementUsage {
                id: raw.id.ok_or_else(|| D::Error::missing_field("id"))?,
            }),
            "export_json" => Ok(Self::ExportJson),
            "import_json" => Ok(Self::ImportJson {
                raw_json: raw
                    .raw_json
                    .ok_or_else(|| D::Error::missing_field("raw_json"))?,
            }),
            other => Err(D::Error::unknown_variant(other, PROMPT_COMMAND_VARIANTS)),
        }
    }
}

/// Typed result envelope returned by `prompt_library_command`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PromptLibraryResult {
    Saved { prompt: PromptTemplateRecord },
    Ok,
    Exported { json: String },
    Imported { count: u32 },
}

#[derive(Deserialize)]
struct RawPromptLibraryResult {
    kind: String,
    #[serde(default)]
    prompt: Option<PromptTemplateRecord>,
    #[serde(default)]
    json: Option<String>,
    #[serde(default)]
    count: Option<u32>,
}

const PROMPT_RESULT_VARIANTS: &[&str] = &["saved", "ok", "exported", "imported"];

impl<'de> Deserialize<'de> for PromptLibraryResult {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let raw = RawPromptLibraryResult::deserialize(deserializer)?;
        match raw.kind.as_str() {
            "saved" => Ok(Self::Saved {
                prompt: raw
                    .prompt
                    .ok_or_else(|| D::Error::missing_field("prompt"))?,
            }),
            "ok" => Ok(Self::Ok),
            "exported" => Ok(Self::Exported {
                json: raw.json.ok_or_else(|| D::Error::missing_field("json"))?,
            }),
            "imported" => Ok(Self::Imported {
                count: raw.count.ok_or_else(|| D::Error::missing_field("count"))?,
            }),
            other => Err(D::Error::unknown_variant(other, PROMPT_RESULT_VARIANTS)),
        }
    }
}
