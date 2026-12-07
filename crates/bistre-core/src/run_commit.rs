//! Assistant turn commit, metadata assembly, and Wallet Shield settlement for `engine_runs`.

use std::sync::Arc;

use bistre_protocol::{
    EngineEvent, NodeRole, ProviderDialect, ProviderProfile, SpendPurpose, UsageMetrics,
};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::events::{emit, emit_logged};
use crate::providers::{self, StreamOutcome};
use crate::replay_policy::{ServerStateMeta, TurnOriginMeta};
use crate::story;
use crate::turn_context::StreamServices;
use crate::wallet::SpendReservation;

/// Parameters for committing a streamed assistant reply node.
pub(crate) struct AssistantCommitArgs<'a> {
    pub(crate) storage: &'a Arc<StorageHandle>,
    pub(crate) services: &'a StreamServices,
    pub(crate) events_tx: &'a broadcast::Sender<EngineEvent>,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) parent_id: &'a str,
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) model: &'a str,
    pub(crate) request_id: &'a str,
    pub(crate) origin: TurnOriginMeta,
    pub(crate) store_enabled: bool,
    pub(crate) elapsed_ms: i64,
    pub(crate) cost_known: bool,
    pub(crate) is_write_mode: bool,
}

fn format_committed_text(args: &AssistantCommitArgs<'_>, full_text: String) -> String {
    if !args.is_write_mode {
        return full_text;
    }
    let rules = match args.storage.list_regex_rules() {
        Ok(rules) => rules,
        Err(err) => {
            emit(
                args.events_tx,
                EngineEvent::DiagnosticRaised {
                    key: err.key,
                    detail_code: Some("regex_rules_unavailable".to_owned()),
                },
            );
            Vec::new()
        }
    };
    story::regex_pipeline::apply_regex_pipeline(&full_text, &rules, "incoming_commit")
}

/// Persists a completed or partial assistant reply (including usage, server state, reasoning
/// blocks, tool calls, generated media attachments, grounding sources, and regex pipeline
/// filtering in Write mode) and emits `NodeCommitted`.
pub(crate) fn commit_assistant_reply(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    failed_key: &mut Option<String>,
) -> Option<String> {
    let server_state = res
        .provider_response_id
        .as_ref()
        .map(|rid| ServerStateMeta {
            response_id: (args.provider.dialect != ProviderDialect::GoogleGemini)
                .then(|| rid.clone()),
            interaction_id: (args.provider.dialect == ProviderDialect::GoogleGemini)
                .then(|| rid.clone()),
            store_enabled: args.store_enabled,
        });
    let mut meta_obj = serde_json::json!({
        "provider_id": args.provider.id,
        "provider_name": args.provider.name,
        "icon_slug": args.provider.icon_slug,
        "model_id": args.model,
        "request_id": args.request_id,
        "cancelled": res.cancelled,
        "interrupted": res.interrupted,
        "run_id": args.run_id,
        "origin": args.origin,
    });
    if let Some(map) = meta_obj.as_object_mut() {
        providers::insert_stream_usage_meta(
            map,
            args.provider.dialect,
            res,
            args.elapsed_ms,
            args.cost_known,
        );
        if let Some(ss) = server_state
            && let Ok(v) = serde_json::to_value(ss)
        {
            map.insert("server_state".to_owned(), v);
        }
        if !res.reasoning_blocks.is_empty()
            && let Ok(v) = serde_json::to_value(&res.reasoning_blocks)
        {
            map.insert("reasoning_blocks".to_owned(), v);
        }
        if !res.tool_calls.is_empty()
            && let Ok(v) = serde_json::to_value(&res.tool_calls)
        {
            map.insert("tool_calls".to_owned(), v);
        }
        let media = core::mem::take(&mut res.media);
        if !media.is_empty() {
            match crate::media_gen::store_generated(&args.services.data_dir, media) {
                Ok(atts) => {
                    map.insert("attachments".to_owned(), serde_json::json!(atts));
                }
                Err(err) => emit(
                    args.events_tx,
                    EngineEvent::DiagnosticRaised {
                        key: err.key,
                        detail_code: err.detail_code,
                    },
                ),
            }
        }
        if !res.grounding.is_empty() {
            map.insert(
                "grounding".to_owned(),
                crate::grounding::grounding_meta(&res.grounding),
            );
        }
        let thinking = core::mem::take(&mut res.thinking_text);
        if !thinking.trim().is_empty() {
            map.insert(
                "thinking_text".to_owned(),
                serde_json::Value::String(thinking),
            );
            map.insert(
                "thinking_duration_ms".to_owned(),
                serde_json::Value::from(res.thinking_duration_ms),
            );
        }
    }
    let meta = meta_obj.to_string();
    let final_text = format_committed_text(args, core::mem::take(&mut res.full_text));
    match args.storage.append_node(
        args.thread_id.to_owned(),
        Some(args.parent_id.to_owned()),
        NodeRole::Assistant,
        final_text,
        Some(meta),
    ) {
        Err(err) => {
            *failed_key = Some(err.key.as_key().to_owned());
            emit(
                args.events_tx,
                EngineEvent::DiagnosticRaised {
                    key: err.key,
                    detail_code: err.detail_code,
                },
            );
            None
        }
        Ok(committed) => {
            let id = committed.id.clone();
            let ev = EngineEvent::NodeCommitted { node: committed };
            emit_logged(
                args.storage,
                args.events_tx,
                Some(args.thread_id.to_owned()),
                ev,
            );
            Some(id)
        }
    }
}

/// Settles Wallet Shield spend for a chat request, falling back to direct ledger recording when
/// no reservation was held (loopback/free models).
#[expect(
    clippy::too_many_arguments,
    reason = "Direct wallet settlement inputs without allocating a wrapper."
)]
pub(crate) fn settle_chat_spend(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    reservation: Option<SpendReservation>,
    thread_id: &str,
    provider_id: &str,
    model: &str,
    request_id: &str,
    usage: &UsageMetrics,
    settle_status: &str,
) {
    let recorded = match reservation {
        Some(r) => r.settle_for_request(
            Some(request_id.to_owned()),
            usage.estimated_cost_micros,
            usage.input_tokens,
            usage.output_tokens,
            settle_status.to_owned(),
        ),
        None => storage.record_wallet_entry_with_usage(
            Some(thread_id.to_owned()),
            provider_id.to_owned(),
            model.to_owned(),
            usage.estimated_cost_micros,
            usage.input_tokens,
            usage.output_tokens,
            settle_status.to_owned(),
            SpendPurpose::Chat,
        ),
    };
    if let Err(err) = recorded {
        tracing::error!(key = err.key.as_key(), "wallet spend record failed");
        emit(
            events_tx,
            EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: err.detail_code,
            },
        );
    }
}
