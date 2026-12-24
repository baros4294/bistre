//! Actions on one chat beside its runs: leaving messages out of the context, a reply edited as
//! a new version, a side question answered by the chat's own model (never saved to the chat),
//! a summary that opens a new chat, the chat's goal, and the raw request of a reply.

use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord,
    NodeRole, ProviderProfile, ThreadSummary, UsageMetrics,
};
use serde_json::Value;
use uuid::Uuid;

use crate::engine::engine_impl::async_methods;
use crate::{
    BoxFuture, InProcessEngine, compaction, context_exclusion, goal, providers, raw_exchange,
    wallet,
};
use crate::{
    credentials::KeyRing,
    engine_runs::utc_now_unix_ms,
    events::emit,
    off_worker::off_worker,
    provider_prefs::{ProviderAdvancedPrefs, load_provider_advanced},
    utility::{UtilitySlot, clip_chars},
};

/// Longest reply text an edit may save, in characters.
pub(crate) const MAX_EDITED_REPLY_CHARS: usize = 64_000;
/// Longest side question, in characters.
pub(crate) const MAX_SIDE_QUESTION_CHARS: usize = 4_000;
/// Most chat text a side question or a resume summary reads, in characters (the latest
/// messages first).
const MAX_CHAT_SOURCE_CHARS: usize = 24_000;

const SIDE_QUESTION_PROMPT: &str = "Answer the side question about the conversation below. The conversation is context only: do not continue it or answer its earlier messages. Reply in the language of the question.";
const RESUME_SUMMARY_PROMPT: &str = "Summarize the conversation below so a new chat can continue it without the messages. Keep decisions, open tasks, constraints, file paths, code identifiers, and the user's stated preferences. Write in the conversation's language. Return only the summary.";

/// The metadata fields an edited reply keeps from the one it replaces (who wrote it).
const KEPT_REPLY_FIELDS: [&str; 4] = ["provider_id", "provider_name", "icon_slug", "model_id"];

/// The chat as `Speaker: text` blocks, the latest messages kept when it is longer than
/// [`MAX_CHAT_SOURCE_CHARS`]. Tool results and empty messages are left out.
pub(crate) fn latest_transcript(history: &[NodeRecord]) -> String {
    let mut blocks: Vec<String> = Vec::new();
    let mut used = 0_usize;
    for node in history.iter().rev() {
        let speaker = match node.role {
            NodeRole::User => "User",
            NodeRole::Assistant => "Assistant",
            NodeRole::CompactionSummary => "Summary",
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

impl InProcessEngine {
    pub(crate) fn record_utility_heals(
        &self,
        provider: &ProviderProfile,
        model: &str,
        applied_heals: &[String],
    ) {
        let cap_now_ms = utc_now_unix_ms();
        for code in applied_heals {
            if let Some(cap) = crate::capability_cache::CachedCapability::from_heal_code(code) {
                crate::capability_cache::record_capability(
                    &self.storage,
                    provider.dialect,
                    &provider.base_url,
                    model,
                    cap,
                    cap_now_ms,
                );
            }
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit immutable billing fields keep utility settlement deterministic."
    )]
    pub(crate) fn settle_utility_spend(
        &self,
        reservation: Option<wallet::SpendReservation>,
        slot: UtilitySlot,
        thread_id: Option<&str>,
        provider_id: &str,
        model: &str,
        usage: &UsageMetrics,
        status: &str,
    ) {
        let request_id = format!("utility:{}:{}", slot.as_str(), Uuid::now_v7());
        if let Some(res) = reservation {
            crate::events::note_write(
                "utility_wallet_settlement",
                res.settle_for_request(
                    Some(request_id),
                    usage.estimated_cost_micros,
                    usage.input_tokens,
                    usage.output_tokens,
                    status.to_owned(),
                ),
            );
        } else {
            crate::events::note_write(
                "utility_local_ledger",
                self.storage.record_wallet_entry_with_usage(
                    thread_id.map(str::to_owned),
                    provider_id.to_owned(),
                    model.to_owned(),
                    usage.estimated_cost_micros,
                    usage.input_tokens,
                    usage.output_tokens,
                    status.to_owned(),
                    slot.purpose(),
                ),
            );
        }
    }

    /// Settles estimated input + streamed output usage before dropping a timed-out utility
    /// reservation so paid title requests never leak `$0` billing.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit immutable timeout context avoids coupling billing to stream state."
    )]
    pub(crate) fn settle_utility_timeout(
        &self,
        reservation: Option<wallet::SpendReservation>,
        slot: UtilitySlot,
        thread_id: Option<&str>,
        provider: &ProviderProfile,
        model: &str,
        rates: Option<crate::registry::ModelRates>,
        est_input: u64,
        partial_output: &str,
        is_local: bool,
    ) {
        let counted_out = if is_local {
            0
        } else {
            compaction::estimate_tokens_for_model(partial_output, Some(model))
        };
        let mut usage = UsageMetrics {
            input_tokens: if is_local { 0 } else { est_input },
            output_tokens: counted_out,
            ..UsageMetrics::default()
        };
        usage.estimated_cost_micros =
            providers::estimate_cost_micros(provider, rates, &usage).unwrap_or(MoneyMicros::ZERO);
        self.settle_utility_spend(
            reservation,
            slot,
            thread_id,
            &provider.id,
            model,
            &usage,
            "estimated",
        );
    }

    /// The chat's own provider, keys, and model (what its next reply would use).
    pub(crate) fn resolve_chat_target(
        &self,
        settings: &AppSettings,
        thread_id: Option<&str>,
    ) -> BistreResult<(ProviderProfile, KeyRing, String, ProviderAdvancedPrefs)> {
        let tid = thread_id.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let (thread, assistant) =
            crate::engine::engine_queries::load_thread_context(&self.storage, tid)?;
        let (provider, keys, model, _) =
            self.resolve_execution_target(settings, &thread, assistant.as_ref(), (None, None))?;
        let adv = load_provider_advanced(&self.storage, &provider.id);
        Ok((adv.speaking(&provider), keys, model, adv))
    }

    /// The history the chat's next reply reads, from its active head (including the latest reply).
    pub(crate) fn active_history(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        let head = self
            .storage
            .get_thread(thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
            .active_head_node_id
            .ok_or_else(|| invalid("empty_chat"))?;
        crate::turn_context::project_turn_history(&self.storage, thread_id, &head, true)
    }

    async_methods! {
        self.set_node_excluded(thread_id: String, node_id: String, excluded: bool) -> Vec<String> => off_worker(&self.storage, move |s| context_exclusion::set(s, &thread_id, &node_id, excluded)).await;
        self.list_excluded_nodes(thread_id: String) -> Vec<String> => off_worker(&self.storage, move |s| context_exclusion::load(s, &thread_id)).await;
        self.edit_reply(thread_id: String, node_id: String, content: String) -> NodeRecord => { let text = content.trim(); if text.is_empty() || text.chars().count() > MAX_EDITED_REPLY_CHARS { return Err(invalid("edited_reply_length")); } self.stop_previous_run(&thread_id).await; let source = self.storage.list_branch(&thread_id, &node_id)?.pop().filter(|n| n.id == node_id && n.role == NodeRole::Assistant).ok_or_else(|| invalid("not_a_reply"))?; let old = match source.provider_meta_json.as_deref().map(serde_json::from_str) { Some(Ok(v)) => v, Some(Err(err)) => { tracing::warn!(%err, "reply metadata unreadable; the edit names no author"); Value::Null } None => Value::Null }; let mut meta: serde_json::Map<String, Value> = KEPT_REPLY_FIELDS.iter().filter_map(|&f| old.get(f).map(|v| (f.to_owned(), v.clone()))).collect(); meta.insert("edited_from".to_owned(), Value::String(source.id.clone())); let node = self.storage.append_node(thread_id, source.parent_id, NodeRole::Assistant, text.to_owned(), Some(Value::Object(meta).to_string()))?; emit(&self.events_tx, EngineEvent::NodeCommitted { node: node.clone() }); Ok(node) };
        self.ask_side_question(thread_id: String, question: String) -> String => { let q = question.trim(); if q.is_empty() || q.chars().count() > MAX_SIDE_QUESTION_CHARS { return Err(invalid("side_question_length")); } let prompt = format!("{}\n\n[Side question]\n{q}", latest_transcript(&self.active_history(&thread_id)?)); let out = self.run_utility_completion(UtilitySlot::SideQuestion, Some(&thread_id), SIDE_QUESTION_PROMPT, &prompt, 2048).await?; if out.text.is_empty() { return Err(crate::tool_spill::err_provider("empty_answer")); } Ok(out.text) };
        self.summarize_into_new_chat(thread_id: String) -> ThreadSummary => { let transcript = latest_transcript(&self.active_history(&thread_id)?); if transcript.is_empty() { return Err(invalid("empty_chat")); } let out = self.run_utility_completion(UtilitySlot::Summary, Some(&thread_id), RESUME_SUMMARY_PROMPT, &transcript, 2048).await?; if out.text.is_empty() { return Err(crate::tool_spill::err_provider("empty_summary")); } let meta = serde_json::json!({ "compaction": true, "summarized_from": thread_id, "provider_id": out.provider.id, "provider_name": out.provider.name, "model_id": out.model_id, "cost_micros": out.usage.estimated_cost_micros.as_micros(), "cost_known": out.cost_known }).to_string(); let thread = self.storage.resume_from_summary(&thread_id, &out.text, &meta)?; if let Some(open) = goal::load(&self.storage, &thread_id)?.filter(|g| !g.completed) { goal::set_objective(&self.storage, &thread.id, &open.objective)?; } Ok(thread) };
        self.get_thread_goal(thread_id: String) -> Option<goal::ThreadGoal> => off_worker(&self.storage, move |s| goal::load(s, &thread_id)).await;
        self.set_thread_goal(thread_id: String, objective: String) -> Option<goal::ThreadGoal> => { let tid = thread_id.clone(); let goal = off_worker(&self.storage, move |s| goal::set_objective(s, &thread_id, &objective)).await?; goal::emit_goal_updated(&self.events_tx, &tid, goal.as_ref()); Ok(goal) };
        self.raw_exchange(request_id: String) -> Option<raw_exchange::RawExchange> => Ok(raw_exchange::get(&request_id));
        self.diagnostic_log() -> String => Ok(crate::diag_log::snapshot_text());
        self.clear_diagnostic_log() -> () => { crate::diag_log::clear(); Ok(()) };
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
        for prompt in [SIDE_QUESTION_PROMPT, RESUME_SUMMARY_PROMPT] {
            assert_eq!(
                crate::test_support::prompt_rule_breaks(prompt),
                Vec::<String>::new(),
                "{prompt}"
            );
        }
    }
}
