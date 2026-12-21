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
    prompts: Vec<PromptTemplateRecord>,
}

fn invalid(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

fn non_empty_id(id: &str) -> BistreResult<String> {
    let clean = id.trim();
    (!clean.is_empty())
        .then(|| clean.to_owned())
        .ok_or_else(|| invalid("prompt_id_empty"))
}

fn validate_prompt(mut p: PromptTemplateRecord) -> BistreResult<PromptTemplateRecord> {
    let (title, body) = (p.title.trim(), p.body.trim());
    if title.is_empty() || title.chars().count() > MAX_PROMPT_TITLE_CHARS {
        return Err(invalid("prompt_title_length"));
    }
    if body.is_empty() || body.chars().count() > MAX_PROMPT_BODY_CHARS {
        return Err(invalid("prompt_body_length"));
    }
    let mut seen = HashSet::new();
    p.tags = p
        .tags
        .into_iter()
        .map(|t| t.trim().to_lowercase())
        .filter(|t| {
            !t.is_empty() && t.chars().count() <= MAX_PROMPT_TAG_CHARS && seen.insert(t.clone())
        })
        .take(MAX_PROMPT_TAGS)
        .collect();
    (p.id, p.title, p.body) = (p.id.trim().to_owned(), title.to_owned(), body.to_owned());
    Ok(p)
}

/// Prompt library operations implemented by every `EngineClient`.
pub trait EnginePromptClient: Send + Sync {
    fn list_prompt_templates(
        &self,
        scope: Option<PromptScope>,
        include_hidden: bool,
    ) -> BoxFuture<'_, BistreResult<Vec<PromptTemplateRecord>>>;
    fn prompt_library_command(
        &self,
        command: bistre_protocol::PromptLibraryCommand,
    ) -> BoxFuture<'_, BistreResult<bistre_protocol::PromptLibraryResult>>;
}

/// Companion RPC table for [`EnginePromptClient`] methods dispatched over daemon IPC.
macro_rules! with_prompt_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent fn list_prompt_templates(scope: Option<bistre_protocol::PromptScope>, include_hidden: bool) -> Vec<bistre_protocol::PromptTemplateRecord>;
            Reply Mutating fn prompt_library_command(command: bistre_protocol::PromptLibraryCommand) -> bistre_protocol::PromptLibraryResult;
        }
    };
}
pub(crate) use with_prompt_rpc_table;

impl EnginePromptClient for InProcessEngine {
    fn list_prompt_templates(
        &self,
        scope: Option<PromptScope>,
        include_hidden: bool,
    ) -> BoxFuture<'_, BistreResult<Vec<PromptTemplateRecord>>> {
        InProcessEngine::list_prompt_templates(self, scope, include_hidden)
    }

    fn prompt_library_command(
        &self,
        command: bistre_protocol::PromptLibraryCommand,
    ) -> BoxFuture<'_, BistreResult<bistre_protocol::PromptLibraryResult>> {
        InProcessEngine::prompt_library_command(self, command)
    }
}

/// Dispatches prompt-library JSON-RPC methods for daemon IPC.
pub(crate) async fn dispatch_prompt_rpc(
    engine: &dyn crate::EngineClient,
    method: &str,
    params: serde_json::Value,
) -> BistreResult<serde_json::Value> {
    let enc = |_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_encode");
    match method {
        "list_prompt_templates" => {
            let (scope, include_hidden) =
                serde_json::from_value(params).map_err(|_| invalid("rpc_params"))?;
            serde_json::to_value(engine.list_prompt_templates(scope, include_hidden).await?)
                .map_err(enc)
        }
        "prompt_library_command" => {
            let (cmd,) = serde_json::from_value(params).map_err(|_| invalid("rpc_params"))?;
            serde_json::to_value(engine.prompt_library_command(cmd).await?).map_err(enc)
        }
        _ => crate::tools::engine_ops::dispatch_rewind_rpc(engine, method, params).await,
    }
}

impl InProcessEngine {
    /// Lists prompt templates, optionally filtered by `scope` and hidden state.
    pub fn list_prompt_templates(
        &self,
        scope: Option<PromptScope>,
        include_hidden: bool,
    ) -> BoxFuture<'_, BistreResult<Vec<PromptTemplateRecord>>> {
        Box::pin(async move { self.storage.list_prompt_templates(scope, include_hidden) })
    }

    /// Executes a typed prompt library mutation or JSON transfer command.
    pub fn prompt_library_command(
        &self,
        command: bistre_protocol::PromptLibraryCommand,
    ) -> BoxFuture<'_, BistreResult<bistre_protocol::PromptLibraryResult>> {
        use bistre_protocol::{PromptLibraryCommand as Cmd, PromptLibraryResult as Res};
        Box::pin(async move {
            match command {
                Cmd::Save { prompt } => {
                    let p = validate_prompt(prompt)?;
                    if p.id.is_empty()
                        && self.storage.list_prompt_templates(None, true)?.len()
                            >= MAX_PROMPT_TEMPLATES
                    {
                        return Err(invalid("too_many_prompt_templates"));
                    }
                    self.storage
                        .save_prompt_template(p)
                        .map(|prompt| Res::Saved { prompt })
                }
                Cmd::Delete { id } => self
                    .storage
                    .delete_prompt_template(non_empty_id(&id)?)
                    .map(|()| Res::Ok),
                Cmd::SetHidden { id, is_hidden } => self
                    .storage
                    .set_prompt_template_hidden(non_empty_id(&id)?, is_hidden)
                    .map(|prompt| Res::Saved { prompt }),
                Cmd::IncrementUsage { id } => {
                    if !id.trim().is_empty() {
                        self.storage
                            .increment_prompt_template_usage(id.trim().to_owned())?;
                    }
                    Ok(Res::Ok)
                }
                Cmd::ExportJson => serde_json::to_string_pretty(&PromptLibraryBundle {
                    format_version: PROMPT_EXPORT_FORMAT_VERSION,
                    prompts: self
                        .storage
                        .list_prompt_templates(None, true)?
                        .into_iter()
                        .filter(|p| !p.is_builtin)
                        .collect(),
                })
                .map(|json| Res::Exported { json })
                .map_err(|_| BistreError::with_detail(DiagnosticKey::ExportFailed, "prompts_json")),
                Cmd::ImportJson { raw_json } => self
                    .import_prompts_json_sync(&raw_json)
                    .map(|count| Res::Imported { count }),
            }
        })
    }

    fn import_prompts_json_sync(&self, raw_json: &str) -> BistreResult<u32> {
        if raw_json.len() > MAX_PROMPT_IMPORT_BYTES {
            return Err(invalid("prompt_import_too_large"));
        }
        let entries: Vec<PromptTemplateRecord> =
            match serde_json::from_str::<PromptLibraryBundle>(raw_json) {
                Ok(b) if (1..=PROMPT_EXPORT_FORMAT_VERSION).contains(&b.format_version) => {
                    b.prompts
                }
                Ok(_) => return Err(invalid("prompt_import_unsupported_version")),
                Err(_) => serde_json::from_str(raw_json)
                    .map_err(|_| invalid("prompt_import_invalid_json"))?,
            };
        if entries.len()
            > MAX_PROMPT_TEMPLATES
                .saturating_sub(self.storage.list_prompt_templates(None, true)?.len())
        {
            return Err(invalid("too_many_prompt_templates"));
        }
        let validated = entries
            .into_iter()
            .map(|mut e| {
                (
                    e.is_builtin,
                    e.is_hidden,
                    e.usage_count,
                    e.created_at_ms,
                    e.updated_at_ms,
                ) = (false, false, 0, 0, 0);
                validate_prompt(e)
            })
            .collect::<BistreResult<Vec<_>>>()?;
        self.storage.import_prompt_templates_batch(validated)
    }
}

#[cfg(test)]
#[path = "prompts_tests.rs"]
mod tests;
