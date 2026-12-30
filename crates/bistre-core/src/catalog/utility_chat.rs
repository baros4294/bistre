//! Actions on one chat beside its runs: leaving messages out of the context, a reply edited as
//! a new version, a side question answered by the chat's own model (never saved to the chat),
//! a summary that opens a new chat, the chat's goal, and the raw request of a reply.

use bistre_protocol::ThinDeserialize;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRecord, NodeRole,
};
use bistre_storage::StorageHandle;
use serde::Serialize;
use serde_json::value::RawValue;

use crate::engine::engine_impl::async_methods;
use crate::provider_prefs::load_default_models;
use crate::{
    BoxFuture, InProcessEngine, context_exclusion,
    events::emit,
    goal,
    off_worker::off_worker,
    raw_exchange,
    utility::{UtilitySlot, clip_chars},
};

/// Longest reply text an edit may save, in characters.
pub(crate) const MAX_EDITED_REPLY_CHARS: usize = 64_000;
/// Longest side question, in characters.
pub(crate) const MAX_SIDE_QUESTION_CHARS: usize = 4_000;
/// Most chat text a side question or a resume summary reads, in characters (the latest
/// messages first).
const MAX_CHAT_SOURCE_CHARS: usize = 24_000;
const MAX_TITLE_SOURCE_CHARS: usize = 1_500;
const MAX_TRANSLATE_SOURCE_CHARS: usize = 32_000;

const SIDE_QUESTION_PROMPT: &str = "Answer the side question about the conversation below. The conversation is context only: do not continue it or answer its earlier messages. Reply in the language of the question.";
/// Translation prompt; `{lang}` is the target language.
pub(crate) const TRANSLATE_PROMPT: &str = "Translate the message into {lang} as a native speaker of {lang} writes. Keep its Markdown, code blocks, links, and meaning. Reply with the translation alone.";

#[derive(Default, ThinDeserialize, Serialize)]
struct EditedReplyMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_id: Option<Box<RawValue>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_name: Option<Box<RawValue>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    icon_slug: Option<Box<RawValue>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model_id: Option<Box<RawValue>>,
    #[serde(skip_deserializing)]
    edited_from: String,
}

#[derive(Serialize)]
struct TranslationNodeMeta<'a> {
    provider_id: &'a str,
    provider_name: &'a str,
    icon_slug: &'a str,
    model_id: &'a str,
    input_tokens: u64,
    output_tokens: u64,
    cost_micros: i64,
    cost_known: bool,
    translated_from: &'a str,
    target_language: &'a str,
}

/// The chat as `Speaker: text` blocks, the latest messages kept when it is longer than
/// [`MAX_CHAT_SOURCE_CHARS`]. Tool results and empty messages are left out.
pub(crate) fn latest_transcript(history: &[NodeRecord]) -> String {
    let mut blocks: Vec<String> = Vec::new();
    let mut used = 0_usize;
    for node in history.iter().rev() {
        let speaker = match node.role {
            NodeRole::User => "User",
            NodeRole::Assistant => "Assistant",
            NodeRole::Tool | NodeRole::System | NodeRole::Unknown => continue,
        };
        let text = node.content.trim();
        if text.is_empty() {
            continue;
        }
        let left = MAX_CHAT_SOURCE_CHARS.saturating_sub(used);
        if left == 0 {
            break;
        }
        let block = clip_chars(&format!("{speaker}: {text}"), left);
        used = used.saturating_add(block.chars().count());
        blocks.push(block);
    }
    blocks.reverse();
    blocks.join("\n\n")
}

fn invalid(detail: &'static str) -> BistreError {
    crate::tool_spill::err_invalid(detail)
}

/// Appends bounded partial output received during a utility stream for timeout billing.
pub(crate) fn append_partial_utility_output(slot: &std::sync::Mutex<String>, chunk: &str) {
    const MAX_PARTIAL_BYTES: usize = 4_096;
    let mut buf = bistre_protocol::lock_or_recover(slot, "utility_partial");
    for ch in chunk.chars() {
        if buf.len().saturating_add(ch.len_utf8()) > MAX_PARTIAL_BYTES {
            break;
        }
        buf.push(ch);
    }
}

/// The history the chat's next reply reads, from its active head (including the latest reply).
pub(crate) fn active_history_in(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Vec<NodeRecord>> {
    let head = storage
        .get_thread(thread_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
        .active_head_node_id
        .ok_or_else(|| invalid("empty_chat"))?;
    crate::turn_context::project_turn_history(storage, thread_id, &head, true)
}

fn persist_edited_reply(
    storage: &StorageHandle,
    thread_id: String,
    node_id: &str,
    edited_text: String,
) -> BistreResult<NodeRecord> {
    let source = storage
        .list_branch(&thread_id, node_id)?
        .pop()
        .filter(|n| n.id == node_id && n.role == NodeRole::Assistant)
        .ok_or_else(|| invalid("not_a_reply"))?;
    let mut meta = match source
        .provider_meta_json
        .as_deref()
        .map(serde_json::from_str::<EditedReplyMeta>)
    {
        Some(Ok(parsed)) => parsed,
        Some(Err(err)) => {
            tracing::warn!(%err, "reply metadata unreadable; the edit names no author");
            EditedReplyMeta::default()
        }
        None => EditedReplyMeta::default(),
    };
    meta.edited_from = source.id;
    let encoded = serde_json::to_string(&meta)
        .map_err(|_| crate::tool_spill::err_internal("edited_reply_meta_encode"))?;
    storage.append_node(
        thread_id,
        source.parent_id,
        NodeRole::Assistant,
        edited_text,
        Some(encoded),
    )
}

fn active_thread_branch(
    storage: &StorageHandle,
    thread_id: &str,
    active_head: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    if let Some(leaf) = active_head {
        return storage.list_branch(thread_id, leaf);
    }
    let nodes = storage.list_nodes(thread_id)?;
    match nodes.last().map(|n| n.id.as_str()) {
        Some(leaf) => storage.list_branch(thread_id, leaf),
        None => Ok(nodes),
    }
}

pub(crate) fn prepare_title_exchange(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(String, String)> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let branch = active_thread_branch(storage, thread_id, thread.active_head_node_id.as_deref())?;
    let first_user = branch
        .iter()
        .find(|n| n.role == NodeRole::User && !n.content.trim().is_empty())
        .ok_or_else(|| invalid("no_user_message"))?;
    let first_assistant = branch
        .iter()
        .find(|n| n.role == NodeRole::Assistant && !n.content.trim().is_empty());

    let mut exchange = format!(
        "User: {}",
        clip_chars(first_user.content.trim(), MAX_TITLE_SOURCE_CHARS)
    );
    if let Some(reply) = first_assistant {
        exchange.push_str("\n\nAssistant: ");
        exchange.push_str(&clip_chars(reply.content.trim(), MAX_TITLE_SOURCE_CHARS));
    }
    let defaults = load_default_models(storage);
    let prompt = crate::utility::title_prompt(&defaults.title_prompt_template).to_owned();
    Ok((prompt, exchange))
}

struct PreparedTranslation {
    source_id: String,
    parent_id: Option<String>,
    role: NodeRole,
    lang: String,
    system_prompt: String,
    bounded_text: String,
}

fn prepare_translation(
    storage: &StorageHandle,
    thread_id: &str,
    node_id: &str,
    target_language: Option<&str>,
) -> BistreResult<PreparedTranslation> {
    let nodes = storage.list_nodes(thread_id)?;
    let source = nodes
        .into_iter()
        .find(|n| n.id == node_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let text = source.content.trim();
    if text.is_empty() {
        return Err(invalid("empty_message"));
    }
    let defaults = load_default_models(storage);
    let lang = target_language
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(defaults.translation_target_language.as_str());
    let lang = if lang.is_empty() { "English" } else { lang };
    Ok(PreparedTranslation {
        source_id: source.id,
        parent_id: source.parent_id,
        role: source.role,
        lang: lang.to_owned(),
        system_prompt: TRANSLATE_PROMPT.replace("{lang}", lang),
        bounded_text: clip_chars(text, MAX_TRANSLATE_SOURCE_CHARS),
    })
}

impl InProcessEngine {
    /// Translates `node_id` into `target_language` (or Settings > Default models > Target
    /// language) and commits the result as a new sibling version on the same parent.
    pub(crate) async fn translate_node_inner(
        &self,
        thread_id: &str,
        node_id: &str,
        target_language: Option<&str>,
    ) -> BistreResult<NodeRecord> {
        let tid = thread_id.to_owned();
        let nid = node_id.to_owned();
        let requested_lang = target_language.map(str::to_owned);
        let prep = off_worker(&self.storage, move |s| {
            prepare_translation(s, &tid, &nid, requested_lang.as_deref())
        })
        .await?;
        let out = self
            .run_utility_completion(
                UtilitySlot::Translation,
                Some(thread_id),
                &prep.system_prompt,
                &prep.bounded_text,
                4096,
            )
            .await?;
        if out.text.is_empty() {
            return Err(crate::tool_spill::err_provider("empty_translation"));
        }
        let meta = serde_json::to_string(&TranslationNodeMeta {
            provider_id: &out.provider.id,
            provider_name: &out.provider.name,
            icon_slug: &out.provider.icon_slug,
            model_id: &out.model_id,
            input_tokens: out.usage.input_tokens,
            output_tokens: out.usage.output_tokens,
            cost_micros: out.usage.estimated_cost_micros.as_micros(),
            cost_known: out.cost_known,
            translated_from: &prep.source_id,
            target_language: &prep.lang,
        })
        .map_err(|_| crate::tool_spill::err_internal("translation_meta_encode"))?;
        let tid = thread_id.to_owned();
        let node = off_worker(&self.storage, move |s| {
            s.append_node(tid, prep.parent_id, prep.role, out.text, Some(meta))
        })
        .await?;
        emit(
            &self.events_tx,
            EngineEvent::NodeCommitted { node: node.clone() },
        );
        Ok(node)
    }

    async fn edit_reply_inner(
        &self,
        thread_id: String,
        node_id: String,
        content: String,
    ) -> BistreResult<NodeRecord> {
        let text = content.trim();
        if text.is_empty() || text.chars().count() > MAX_EDITED_REPLY_CHARS {
            return Err(invalid("edited_reply_length"));
        }
        self.stop_previous_run(&thread_id).await?;
        let edited_text = text.to_owned();
        let node = off_worker(&self.storage, move |s| {
            persist_edited_reply(s, thread_id, &node_id, edited_text)
        })
        .await?;
        emit(
            &self.events_tx,
            EngineEvent::NodeCommitted { node: node.clone() },
        );
        Ok(node)
    }

    async fn ask_side_question_inner(
        &self,
        thread_id: String,
        question: String,
    ) -> BistreResult<String> {
        let q = question.trim();
        if q.is_empty() || q.chars().count() > MAX_SIDE_QUESTION_CHARS {
            return Err(invalid("side_question_length"));
        }
        let tid = thread_id.clone();
        let history = off_worker(&self.storage, move |s| active_history_in(s, &tid)).await?;
        let prompt = format!("{}\n\n[Side question]\n{q}", latest_transcript(&history));
        let out = self
            .run_utility_completion(
                UtilitySlot::SideQuestion,
                Some(&thread_id),
                SIDE_QUESTION_PROMPT,
                &prompt,
                2048,
            )
            .await?;
        if out.text.is_empty() {
            return Err(crate::tool_spill::err_provider("empty_answer"));
        }
        Ok(out.text)
    }

    async_methods! {
        self.set_node_excluded(thread_id: String, node_id: String, excluded: bool) -> Vec<String> => {
            off_worker(&self.storage, move |s| context_exclusion::set(s, &thread_id, &node_id, excluded)).await
        };
        self.list_excluded_nodes(thread_id: String) -> Vec<String> => {
            off_worker(&self.storage, move |s| context_exclusion::load(s, &thread_id)).await
        };
        self.edit_reply(thread_id: String, node_id: String, content: String) -> NodeRecord => {
            self.edit_reply_inner(thread_id, node_id, content).await
        };
        self.ask_side_question(thread_id: String, question: String) -> String => {
            self.ask_side_question_inner(thread_id, question).await
        };
        self.get_thread_goal(thread_id: String) -> Option<goal::ThreadGoal> => {
            off_worker(&self.storage, move |s| goal::load(s, &thread_id)).await
        };
        self.set_thread_goal(thread_id: String, objective: String) -> Option<goal::ThreadGoal> => {
            let tid = thread_id.clone();
            let goal = off_worker(&self.storage, move |s| goal::set_objective(s, &thread_id, &objective)).await?;
            goal::emit_goal_updated(&self.events_tx, &tid, goal.as_ref());
            Ok(goal)
        };
        self.raw_exchange(request_id: String) -> Option<raw_exchange::RawExchange> => {
            Ok(raw_exchange::get(&request_id))
        };
        self.diagnostic_log() -> String => Ok(crate::diag_log::snapshot_text());
        self.clear_diagnostic_log() -> () => {
            crate::diag_log::clear();
            Ok(())
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn node(role: NodeRole, content: &str) -> NodeRecord {
        NodeRecord {
            id: content.to_owned(),
            thread_id: "t".to_owned(),
            parent_id: None,
            role,
            content: content.to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        }
    }

    /// The transcript keeps the latest messages within its bound and leaves tool results out.
    #[test]
    fn the_transcript_keeps_the_latest_messages() {
        let long = "x".repeat(MAX_CHAT_SOURCE_CHARS);
        let history = [
            node(NodeRole::User, &long),
            node(NodeRole::Assistant, "reply"),
            node(NodeRole::Tool, "tool output"),
            node(NodeRole::User, "last"),
        ];
        let text = latest_transcript(&history);
        assert!(text.ends_with("Assistant: reply\n\nUser: last"), "{text}");
        assert!(!text.contains("tool output"));
        assert!(text.chars().count() <= MAX_CHAT_SOURCE_CHARS + 4);
    }

    #[test]
    fn the_chat_action_prompts_follow_the_prompt_rules() {
        assert_eq!(
            crate::test_support::prompt_rule_breaks(SIDE_QUESTION_PROMPT),
            Vec::<String>::new(),
            "{SIDE_QUESTION_PROMPT}"
        );
    }
}
