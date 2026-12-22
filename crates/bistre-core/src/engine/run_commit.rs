//! Assistant turn commit, metadata assembly, and Wallet Shield settlement for `engine_runs`.

use std::sync::Arc;

use bistre_protocol::{EngineEvent, ProviderDialect, ProviderProfile, SpendPurpose, UsageMetrics};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::events::{emit, emit_logged};
use crate::providers::{self, StreamOutcome};
use crate::replay_policy::{ServerStateMeta, TurnOriginMeta};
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
    pub(crate) manual_continue_source_id: Option<&'a str>,
    pub(crate) strip_unexecuted_tools: bool,
}

fn build_assistant_meta_json(args: &AssistantCommitArgs<'_>, res: &mut StreamOutcome) -> String {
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
    let truncated = matches!(res.finish, Some(crate::finish::FinishKind::Length));
    let thinking_only_stop = res.full_text.trim().is_empty()
        && res.tool_calls.is_empty()
        && res.media.is_empty()
        && !res.thinking_text.trim().is_empty();
    let mut meta_obj = serde_json::json!({
        "provider_id": args.provider.id,
        "provider_name": args.provider.name,
        "icon_slug": args.provider.icon_slug,
        "model_id": args.model,
        "request_id": args.request_id,
        "cancelled": res.cancelled,
        "interrupted": res.interrupted || thinking_only_stop,
        "truncated": truncated,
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
        insert_optional_meta_fields(args, res, server_state, map);
    }
    meta_obj.to_string()
}

fn insert_optional_meta_fields(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    server_state: Option<ServerStateMeta>,
    map: &mut serde_json::Map<String, serde_json::Value>,
) {
    if let Some(ss) = server_state
        && let Ok(v) = serde_json::to_value(ss)
    {
        map.insert("server_state".to_owned(), v);
    }
    if res.continuation_segments.len() >= 2
        && let Ok(v) = serde_json::to_value(&res.continuation_segments)
    {
        map.insert("continuation_segments".to_owned(), v);
    } else if !res.reasoning_blocks.is_empty()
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

/// Persists a completed or partial assistant reply (including usage, server state, reasoning
/// blocks, tool calls, generated media attachments, and grounding sources) and emits `NodeCommitted`.
pub(crate) fn commit_assistant_reply(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    failed_key: &mut Option<String>,
) -> Option<String> {
    if res.cancelled || args.strip_unexecuted_tools {
        res.tool_calls.clear();
    }
    crate::engine::continuation_segments::prune_segments_for_commit(&mut res.continuation_segments);
    let meta = build_assistant_meta_json(args, res);
    let final_text = core::mem::take(&mut res.full_text);
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let saved = if let Some(source_id) = args.manual_continue_source_id {
        args.storage.commit_manual_continue_atomic(
            args.run_id.to_owned(),
            args.thread_id.to_owned(),
            source_id.to_owned(),
            args.parent_id.to_owned(),
            final_text,
            Some(meta),
            now_ms,
        )
    } else {
        args.storage
            .commit_assistant_node_and_clear_wal(bistre_storage::AtomicAssistantCommit {
                run_id: args.run_id.to_owned(),
                thread_id: args.thread_id.to_owned(),
                parent_id: Some(args.parent_id.to_owned()),
                content: final_text,
                provider_meta_json: Some(meta),
                created_at_ms: now_ms,
            })
    };
    match saved {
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

#[expect(
    clippy::too_many_arguments,
    reason = "Commits an interrupted partial reply during DurableRun::finalize."
)]
pub(crate) fn commit_interrupted_partial(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    parent_id: &str,
    provider: &ProviderProfile,
    model: &str,
    step_index: u32,
    elapsed_ms: i64,
    cost_known: bool,
    manual_continue_source_id: Option<&str>,
    mut partial: StreamOutcome,
) -> Option<String> {
    if partial.full_text.trim().is_empty() && partial.thinking_text.trim().is_empty() {
        return None;
    }
    partial.interrupted = true;
    let origin = partial.origin.clone().unwrap_or_else(|| TurnOriginMeta {
        dialect: provider.dialect,
        provider_id: provider.id.clone(),
        model_id: model.to_owned(),
        system_hash: String::new(),
        tools_hash: String::new(),
    });
    let store_enabled = partial.store_enabled;
    let mut commit_fail = None;
    let _saved = commit_assistant_reply(
        &AssistantCommitArgs {
            storage,
            services,
            events_tx,
            thread_id,
            run_id,
            parent_id,
            provider,
            model,
            request_id: &format!("{run_id}:llm:{step_index}:partial"),
            origin,
            store_enabled,
            elapsed_ms,
            cost_known,
            manual_continue_source_id,
            strip_unexecuted_tools: true,
        },
        &mut partial,
        &mut commit_fail,
    );
    commit_fail
}
