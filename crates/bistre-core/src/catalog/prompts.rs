//! Local prompt library service (`impl InProcessEngine`): validation, tag normalization,
//! CRUD, usage tracking, and portable JSON import/export.

use std::collections::HashSet;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, PromptScope, PromptTemplateRecord,
};
use serde::{Deserialize, Serialize};

use crate::{BoxFuture, InProcessEngine};

/// Maximum number of stored prompt templates in one local library.
pub(crate) const MAX_PROMPT_TEMPLATES: usize = 500;
/// Maximum prompt title length in Unicode scalar values.
pub(crate) const MAX_PROMPT_TITLE_CHARS: usize = 120;
/// Maximum prompt body length in Unicode scalar values.
pub(crate) const MAX_PROMPT_BODY_CHARS: usize = 32_000;
/// Maximum tags attached to one prompt template.
pub(crate) const MAX_PROMPT_TAGS: usize = 12;
/// Maximum length of a single tag in Unicode scalar values.
pub(crate) const MAX_PROMPT_TAG_CHARS: usize = 32;
/// Maximum portable JSON import payload size (2 MiB).
pub(crate) const MAX_PROMPT_IMPORT_BYTES: usize = 2 * 1024 * 1024;
const PROMPT_EXPORT_FORMAT_VERSION: u32 = 1;

#[derive(Debug, Serialize, Deserialize)]
struct PromptLibraryBundle {
    format_version: u32,
    prompts: Vec<PortablePromptEntry>,
}

#[derive(Debug, Serialize, Deserialize)]
struct PortablePromptEntry {
    #[serde(default)]
    id: String,
    title: String,
    body: String,
    #[serde(default)]
    tags: Vec<String>,
    #[serde(default)]
    scope: PromptScope,
}

fn invalid(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn normalize_tags(raw: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for tag in raw {
        let clean = tag.trim().to_lowercase();
        if clean.is_empty() || clean.chars().count() > MAX_PROMPT_TAG_CHARS {
            continue;
        }
        if seen.insert(clean.clone()) {
            out.push(clean);
            if out.len() >= MAX_PROMPT_TAGS {
                break;
            }
        }
    }
    out
}

fn validate_prompt(mut prompt: PromptTemplateRecord) -> BistreResult<PromptTemplateRecord> {
    let title = prompt.title.trim();
    if title.is_empty() || title.chars().count() > MAX_PROMPT_TITLE_CHARS {
        return Err(invalid("prompt_title_length"));
    }
    let body = prompt.body.trim();
    if body.is_empty() || body.chars().count() > MAX_PROMPT_BODY_CHARS {
        return Err(invalid("prompt_body_length"));
    }
    prompt.id = prompt.id.trim().to_owned();
    prompt.title = title.to_owned();
    prompt.body = body.to_owned();
    prompt.tags = normalize_tags(prompt.tags);
    Ok(prompt)
}

impl InProcessEngine {
    /// Executes a typed prompt library mutation or JSON transfer command.
    pub fn prompt_library_command(
        &self,
        command: bistre_protocol::PromptLibraryCommand,
    ) -> BoxFuture<'_, BistreResult<bistre_protocol::PromptLibraryResult>> {
        use bistre_protocol::{PromptLibraryCommand as Cmd, PromptLibraryResult as Res};
        Box::pin(async move {
            match command {
                Cmd::Save { prompt } => Ok(Res::Saved {
                    prompt: self.save_prompt_template(prompt).await?,
                }),
                Cmd::Delete { id } => {
                    self.delete_prompt_template(id).await?;
                    Ok(Res::Ok)
                }
                Cmd::SetHidden { id, is_hidden } => Ok(Res::Saved {
                    prompt: self.set_prompt_template_hidden(id, is_hidden).await?,
                }),
                Cmd::IncrementUsage { id } => {
                    self.increment_prompt_template_usage(id).await?;
                    Ok(Res::Ok)
                }
                Cmd::ExportJson => Ok(Res::Exported {
                    json: self.export_prompt_templates_json().await?,
                }),
                Cmd::ImportJson { raw_json } => Ok(Res::Imported {
                    count: self.import_prompt_templates_json(raw_json).await?,
                }),
            }
        })
    }

    /// Lists prompt templates, optionally filtered by `scope` and hidden state.
    pub fn list_prompt_templates(
        &self,
        scope: Option<PromptScope>,
        include_hidden: bool,
    ) -> BoxFuture<'_, BistreResult<Vec<PromptTemplateRecord>>> {
        Box::pin(async move { self.storage.list_prompt_templates(scope, include_hidden) })
    }

    /// Creates (empty `id`) or updates a custom prompt template after validating bounds.
    pub fn save_prompt_template(
        &self,
        prompt: PromptTemplateRecord,
    ) -> BoxFuture<'_, BistreResult<PromptTemplateRecord>> {
        Box::pin(async move {
            let validated = validate_prompt(prompt)?;
            if validated.id.is_empty()
                && self.storage.list_prompt_templates(None, true)?.len() >= MAX_PROMPT_TEMPLATES
            {
                return Err(invalid("too_many_prompt_templates"));
            }
            self.storage.save_prompt_template(validated)
        })
    }

    /// Deletes a custom prompt template by `id`.
    pub fn delete_prompt_template(&self, id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            let clean = id.trim().to_owned();
            if clean.is_empty() {
                return Err(invalid("prompt_id_empty"));
            }
            self.storage.delete_prompt_template(clean)
        })
    }

    /// Hides or unhides a prompt template (used for hiding/restoring built-in starter prompts).
    pub fn set_prompt_template_hidden(
        &self,
        id: String,
        is_hidden: bool,
    ) -> BoxFuture<'_, BistreResult<PromptTemplateRecord>> {
        Box::pin(async move {
            let clean = id.trim().to_owned();
            if clean.is_empty() {
                return Err(invalid("prompt_id_empty"));
            }
            self.storage.set_prompt_template_hidden(clean, is_hidden)
        })
    }

    /// Increments the usage counter when a prompt template is inserted into the composer.
    pub fn increment_prompt_template_usage(&self, id: String) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            let clean = id.trim().to_owned();
            if clean.is_empty() {
                return Ok(());
            }
            self.storage.increment_prompt_template_usage(clean)
        })
    }

    /// Exports all custom (non-built-in) prompt templates as a portable JSON bundle.
    pub fn export_prompt_templates_json(&self) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let all = self.storage.list_prompt_templates(None, true)?;
            let prompts = all
                .into_iter()
                .filter(|p| !p.is_builtin)
                .map(|p| PortablePromptEntry {
                    id: p.id,
                    title: p.title,
                    body: p.body,
                    tags: p.tags,
                    scope: p.scope,
                })
                .collect();
            let bundle = PromptLibraryBundle {
                format_version: PROMPT_EXPORT_FORMAT_VERSION,
                prompts,
            };
            serde_json::to_string_pretty(&bundle)
                .map_err(|_| BistreError::with_detail(DiagnosticKey::ExportFailed, "prompts_json"))
        })
    }

    /// Imports custom prompt templates from a portable JSON bundle (or bare JSON array).
    pub fn import_prompt_templates_json(
        &self,
        raw_json: String,
    ) -> BoxFuture<'_, BistreResult<u32>> {
        Box::pin(async move {
            if raw_json.len() > MAX_PROMPT_IMPORT_BYTES {
                return Err(invalid("prompt_import_too_large"));
            }
            let entries: Vec<PortablePromptEntry> =
                if let Ok(bundle) = serde_json::from_str::<PromptLibraryBundle>(&raw_json) {
                    if bundle.format_version == 0
                        || bundle.format_version > PROMPT_EXPORT_FORMAT_VERSION
                    {
                        return Err(invalid("prompt_import_unsupported_version"));
                    }
                    bundle.prompts
                } else {
                    serde_json::from_str::<Vec<PortablePromptEntry>>(&raw_json)
                        .map_err(|_| invalid("prompt_import_invalid_json"))?
                };
            let existing_count = self.storage.list_prompt_templates(None, true)?.len();
            let budget = MAX_PROMPT_TEMPLATES.saturating_sub(existing_count);
            if entries.len() > budget {
                return Err(invalid("too_many_prompt_templates"));
            }
            let mut validated = Vec::with_capacity(entries.len());
            for entry in entries {
                validated.push(validate_prompt(PromptTemplateRecord {
                    id: entry.id,
                    title: entry.title,
                    body: entry.body,
                    tags: entry.tags,
                    scope: entry.scope,
                    is_builtin: false,
                    is_hidden: false,
                    usage_count: 0,
                    created_at_ms: 0,
                    updated_at_ms: 0,
                })?);
            }
            self.storage.import_prompt_templates_batch(validated)
        })
    }
}

#[cfg(test)]
#[path = "prompts_tests.rs"]
mod tests;
