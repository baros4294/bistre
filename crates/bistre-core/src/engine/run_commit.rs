//! Assistant turn commit, metadata assembly, and Wallet Shield settlement for `engine_runs`.

use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, ProviderDialect, ProviderProfile, SpendPurpose,
    UsageMetrics,
};
use bistre_storage::{
    AtomicAssistantCommit, AtomicCommitResult, AtomicManualContinueCommit, AtomicRunCompletion,
    AtomicTurnFinalization, AtomicWalletSettlement, StorageHandle,
};
use tokio::sync::broadcast;

use crate::events::emit;
use crate::providers::{self, StreamOutcome};
use crate::replay_policy::{ServerStateMeta, TurnOriginMeta};
use crate::turn_context::StreamServices;
use crate::wallet::SpendReservation;

/// Deferred wallet settlement folded into the atomic assistant turn commit transaction.
pub(crate) struct PendingWalletSettlement {
    pub(crate) reservation: Option<SpendReservation>,
    pub(crate) request_id: String,
    pub(crate) usage: UsageMetrics,
    pub(crate) settle_status: &'static str,
}

impl PendingWalletSettlement {
    pub(crate) fn to_atomic(
        &self,
        thread_id: &str,
        provider_id: &str,
        model: &str,
    ) -> AtomicWalletSettlement {
        match self
            .reservation
            .as_ref()
            .and_then(SpendReservation::reservation_id)
        {
            Some(res_id) => AtomicWalletSettlement::SettleReservation {
                reservation_id: res_id.to_owned(),
                request_id: Some(self.request_id.clone()),
                cost: self.usage.estimated_cost_micros,
                input_tokens: self.usage.input_tokens,
                output_tokens: self.usage.output_tokens,
                status: self.settle_status.to_owned(),
            },
            None => AtomicWalletSettlement::RecordEntry {
                thread_id: Some(thread_id.to_owned()),
                provider_id: provider_id.to_owned(),
                model_id: model.to_owned(),
                cost: self.usage.estimated_cost_micros,
                input_tokens: self.usage.input_tokens,
                output_tokens: self.usage.output_tokens,
                status: self.settle_status.to_owned(),
                purpose: SpendPurpose::Chat,
            },
        }
    }

    pub(crate) fn settle_standalone(
        self,
        storage: &StorageHandle,
        events_tx: &broadcast::Sender<EngineEvent>,
        thread_id: &str,
        provider_id: &str,
        model: &str,
    ) {
        settle_chat_spend(
            storage,
            events_tx,
            self.reservation,
            thread_id,
            provider_id,
            model,
            &self.request_id,
            &self.usage,
            self.settle_status,
        );
    }
}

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
    pub(crate) run_completion: Option<AtomicRunCompletion>,
}

fn cleanup_orphan_media(paths: &[PathBuf]) {
    for path in paths {
        if let Err(err) = std::fs::remove_file(path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(
                path = %path.display(),
                error = %err,
                "failed to clean orphan generated media file"
            );
        }
    }
}

fn build_assistant_meta_json(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
) -> BistreResult<(String, Vec<PathBuf>)> {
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
    let mut written_media = Vec::new();
    if let Some(map) = meta_obj.as_object_mut() {
        providers::insert_stream_usage_meta(
            map,
            args.provider.dialect,
            res,
            args.elapsed_ms,
            args.cost_known,
        );
        written_media = insert_optional_meta_fields(args, res, server_state, map)?;
    }
    Ok((meta_obj.to_string(), written_media))
}

fn insert_optional_meta_fields(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    server_state: Option<ServerStateMeta>,
    map: &mut serde_json::Map<String, serde_json::Value>,
) -> BistreResult<Vec<PathBuf>> {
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
    let mut written_media = Vec::new();
    let media = core::mem::take(&mut res.media);
    if !media.is_empty() {
        match crate::media_gen::store_generated(&args.services.data_dir, media) {
            Ok(atts) => {
                for att in &atts {
                    written_media.push(args.services.data_dir.join(&att.blob_rel_path));
                }
                map.insert("attachments".to_owned(), serde_json::json!(atts));
                if bistre_storage::fail_point_hit!("turn_commit_after_media_write") {
                    cleanup_orphan_media(&written_media);
                    return Err(BistreError::with_detail(
                        bistre_protocol::DiagnosticKey::InternalError,
                        "failpoint:turn_commit_after_media_write",
                    ));
                }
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
    Ok(written_media)
}

fn record_commit_error(
    events_tx: &broadcast::Sender<EngineEvent>,
    failed_key: &mut Option<String>,
    err: BistreError,
) {
    *failed_key = Some(err.key.as_key().to_owned());
    emit(
        events_tx,
        EngineEvent::DiagnosticRaised {
            key: err.key,
            detail_code: err.detail_code,
        },
    );
}

fn execute_atomic_commit(
    args: &AssistantCommitArgs<'_>,
    content: String,
    meta: String,
    created_at_ms: i64,
    finalization: AtomicTurnFinalization,
) -> BistreResult<AtomicCommitResult> {
    if let Some(source_id) = args.manual_continue_source_id {
        args.storage
            .commit_manual_continue_turn_atomic(AtomicManualContinueCommit {
                run_id: args.run_id.to_owned(),
                thread_id: args.thread_id.to_owned(),
                source_node_id: source_id.to_owned(),
                parent_id: args.parent_id.to_owned(),
                content,
                provider_meta_json: Some(meta),
                created_at_ms,
                finalization,
            })
    } else {
        args.storage
            .commit_assistant_turn_atomic(AtomicAssistantCommit {
                run_id: args.run_id.to_owned(),
                thread_id: args.thread_id.to_owned(),
                parent_id: Some(args.parent_id.to_owned()),
                content,
                provider_meta_json: Some(meta),
                created_at_ms,
                finalization,
            })
    }
}

/// Persists a completed or partial assistant reply, WAL cleanup, optional terminal run status,
/// optional wallet settlement, and `NodeCommitted` event log in ONE `BEGIN IMMEDIATE` transaction.
pub(crate) fn commit_assistant_reply(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    mut wallet: Option<PendingWalletSettlement>,
    failed_key: &mut Option<String>,
) -> Option<String> {
    if res.cancelled || args.strip_unexecuted_tools {
        res.tool_calls.clear();
    }
    crate::engine::continuation_segments::prune_segments_for_commit(&mut res.continuation_segments);
    let (meta, written_media) = match build_assistant_meta_json(args, res) {
        Ok(pair) => pair,
        Err(err) => {
            record_commit_error(args.events_tx, failed_key, err);
            return None;
        }
    };
    let final_text = core::mem::take(&mut res.full_text);
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let finalization = AtomicTurnFinalization {
        run_completion: args.run_completion.clone(),
        wallet_settlement: wallet
            .as_ref()
            .map(|w| w.to_atomic(args.thread_id, &args.provider.id, args.model)),
        log_events: true,
    };
    match execute_atomic_commit(args, final_text, meta, now_ms, finalization) {
        Err(err) => {
            cleanup_orphan_media(&written_media);
            record_commit_error(args.events_tx, failed_key, err);
            None
        }
        Ok(committed) => {
            if let Some(ref mut w) = wallet
                && let Some(ref mut reservation) = w.reservation
            {
                reservation.disarm();
            }
            let id = committed.node.id.clone();
            emit(
                args.events_tx,
                EngineEvent::NodeCommitted {
                    node: committed.node,
                },
            );
            if let Some(run) = committed.run {
                emit(args.events_tx, EngineEvent::RunStateChanged { run });
            }
            Some(id)
        }
    }
}

/// Fallback [`TurnOriginMeta`] when a provider stream did not populate one.
pub(crate) fn fallback_origin(
    provider: &ProviderProfile,
    model: &str,
    system_hash: String,
    tools_hash: String,
) -> TurnOriginMeta {
    TurnOriginMeta {
        dialect: provider.dialect,
        provider_id: provider.id.clone(),
        model_id: model.to_owned(),
        system_hash,
        tools_hash,
    }
}

/// Builds an [`AtomicRunCompletion`] from a classified [`crate::continuation::RunDisposition`].
pub(crate) fn atomic_completion(
    disp: &crate::continuation::RunDisposition,
    step_index: u32,
    cost_micros: bistre_protocol::MoneyMicros,
) -> AtomicRunCompletion {
    AtomicRunCompletion {
        status: disp.run_status(),
        step_index,
        cost_micros,
        error_key: disp.error_key(),
    }
}

/// Finalizes a run after its stream loop exits, skipping the separate `finish_run` write when
/// the terminal `agent_runs` transition was already committed atomically with the assistant node.
#[expect(
    clippy::too_many_arguments,
    reason = "Unifies post-commit goal cleanup and fallback finish_run without wrapper allocation."
)]
pub(crate) fn finalize_run_disposition(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    run_finalized_in_commit: bool,
    cancelled: bool,
    failed_key: Option<String>,
    incomplete_reason: Option<crate::continuation::IncompleteReason>,
    step_index: u32,
    total_cost: bistre_protocol::MoneyMicros,
) {
    let disp =
        crate::continuation::RunDisposition::classify(cancelled, failed_key, incomplete_reason);
    if run_finalized_in_commit {
        if disp.is_stopped_or_failed() {
            crate::goal::mark_stopped_if_open(storage, events_tx, thread_id);
        }
    } else {
        crate::turn_context::finish_run(
            storage, events_tx, thread_id, run_id, &disp, step_index, total_cost,
        );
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
