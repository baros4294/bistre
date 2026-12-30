//! Assistant turn commit, metadata assembly, and Wallet Shield settlement for `engine_runs`.

use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, ProviderDialect, ProviderProfile, SpendPurpose,
    StoredAttachment, UsageMetrics, WalletLedgerStatus,
};
use bistre_storage::{
    AtomicAssistantCommit, AtomicTurnFinalization, AtomicWalletSettlement, StorageHandle,
};
use serde::Serialize;
use tokio::sync::broadcast;

use crate::grounding::{self, GroundingMeta};
use crate::providers::StreamOutcome;
use crate::replay_policy::{
    ContinuationSegment, ReasoningBlock, ServerStateMeta, StoredToolCall, TurnOriginMeta,
};
use crate::tps_metrics::StreamUsageMeta;
use crate::turn_context::StreamServices;
use crate::wallet::SpendReservation;

/// Deferred wallet settlement folded into the atomic assistant turn commit transaction.
pub(crate) struct PendingWalletSettlement {
    pub(crate) reservation: Option<SpendReservation>,
    pub(crate) request_id: String,
    pub(crate) usage: UsageMetrics,
    pub(crate) settle_status: WalletLedgerStatus,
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
                status: self.settle_status,
            },
            None => AtomicWalletSettlement::RecordEntry {
                thread_id: Some(thread_id.to_owned()),
                provider_id: provider_id.to_owned(),
                model_id: model.to_owned(),
                cost: self.usage.estimated_cost_micros,
                input_tokens: self.usage.input_tokens,
                output_tokens: self.usage.output_tokens,
                status: self.settle_status,
                purpose: SpendPurpose::Chat,
            },
        }
    }

    pub(crate) fn settle(
        self,
        storage: &StorageHandle,
        events_tx: &broadcast::Sender<crate::BroadcastEvent>,
        thread_id: &str,
        provider_id: &str,
        model: &str,
    ) {
        let u = self.usage;
        let recorded = match self.reservation {
            Some(r) => r.settle_for_request(
                Some(self.request_id),
                u.estimated_cost_micros,
                u.input_tokens,
                u.output_tokens,
                self.settle_status,
            ),
            None => storage.record_wallet_entry_with_usage(
                Some(thread_id.to_owned()),
                provider_id.to_owned(),
                model.to_owned(),
                u.estimated_cost_micros,
                u.input_tokens,
                u.output_tokens,
                self.settle_status,
                SpendPurpose::Chat,
            ),
        };
        if let Err(err) = recorded {
            tracing::error!(key = err.key.as_key(), "wallet spend record failed");
            emit_err_diag(events_tx, err);
        }
    }
}

/// Parameters for committing a streamed assistant reply node.
pub(crate) struct AssistantCommitArgs<'a> {
    pub(crate) storage: &'a Arc<StorageHandle>,
    pub(crate) services: &'a StreamServices,
    pub(crate) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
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

/// Zero-DOM typed payload serialized directly into `provider_meta_json` on assistant nodes.
struct AssistantProviderMeta<'a> {
    provider_id: &'a str,
    provider_name: &'a str,
    icon_slug: &'a str,
    model_id: &'a str,
    request_id: &'a str,
    cancelled: bool,
    interrupted: bool,
    truncated: bool,
    run_id: &'a str,
    origin: &'a TurnOriginMeta,
    usage: StreamUsageMeta,
    server_state: Option<ServerStateMeta>,
    continuation_segments: Option<&'a [ContinuationSegment]>,
    reasoning_blocks: Option<&'a [ReasoningBlock]>,
    tool_calls: Option<&'a [StoredToolCall]>,
    attachments: Option<&'a [StoredAttachment]>,
    grounding: Option<GroundingMeta<'a>>,
    thinking_text: Option<&'a str>,
    thinking_duration_ms: Option<i64>,
}

fn opt_field<S: serde::ser::SerializeStruct, T: Serialize>(
    s: &mut S,
    k: &'static str,
    v: Option<T>,
) -> Result<(), S::Error> {
    if let Some(val) = v {
        s.serialize_field(k, &val)?;
    }
    Ok(())
}

impl Serialize for AssistantProviderMeta<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut s = serializer.serialize_struct("AssistantProviderMeta", 26)?;
        s.serialize_field("provider_id", self.provider_id)?;
        s.serialize_field("provider_name", self.provider_name)?;
        s.serialize_field("icon_slug", self.icon_slug)?;
        s.serialize_field("model_id", self.model_id)?;
        s.serialize_field("request_id", self.request_id)?;
        s.serialize_field("cancelled", &self.cancelled)?;
        s.serialize_field("interrupted", &self.interrupted)?;
        s.serialize_field("truncated", &self.truncated)?;
        s.serialize_field("run_id", self.run_id)?;
        s.serialize_field("origin", self.origin)?;
        self.usage.serialize_fields(&mut s)?;
        opt_field(&mut s, "server_state", self.server_state.as_ref())?;
        opt_field(&mut s, "continuation_segments", self.continuation_segments)?;
        opt_field(&mut s, "reasoning_blocks", self.reasoning_blocks)?;
        opt_field(&mut s, "tool_calls", self.tool_calls)?;
        opt_field(&mut s, "attachments", self.attachments)?;
        opt_field(&mut s, "grounding", self.grounding.as_ref())?;
        opt_field(&mut s, "thinking_text", self.thinking_text)?;
        opt_field(&mut s, "thinking_duration_ms", self.thinking_duration_ms)?;
        s.end()
    }
}

fn store_commit_media(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
) -> BistreResult<(Option<Vec<StoredAttachment>>, Vec<PathBuf>)> {
    let mut written_media = Vec::new();
    let media = core::mem::take(&mut res.media);
    if media.is_empty() {
        return Ok((None, written_media));
    }
    match crate::media_gen::store_generated(&args.services.data_dir, media) {
        Ok(atts) => {
            written_media.extend(
                atts.iter()
                    .map(|a| args.services.data_dir.join(&a.blob_rel_path)),
            );
            if bistre_storage::fail_point_hit!("turn_commit_after_media_write") {
                cleanup_orphan_media(&written_media);
                return Err(crate::tool_spill::err_internal(
                    "failpoint:turn_commit_after_media_write",
                ));
            }
            Ok((Some(atts), written_media))
        }
        Err(err) => {
            emit_err_diag(args.events_tx, err);
            Ok((None, written_media))
        }
    }
}

struct AssistantMetaContext<'a> {
    provider: &'a ProviderProfile,
    model: &'a str,
    request_id: &'a str,
    run_id: &'a str,
    origin: &'a TurnOriginMeta,
    store_enabled: bool,
    elapsed_ms: i64,
    cost_known: bool,
}

fn encode_assistant_meta_json(
    ctx: &AssistantMetaContext<'_>,
    res: &mut StreamOutcome,
    attachments: Option<&[StoredAttachment]>,
    had_media: bool,
) -> Result<String, serde_json::Error> {
    let server_state = res
        .provider_response_id
        .as_ref()
        .map(|rid| ServerStateMeta {
            response_id: (ctx.provider.dialect != ProviderDialect::GoogleGemini)
                .then(|| rid.clone()),
            interaction_id: (ctx.provider.dialect == ProviderDialect::GoogleGemini)
                .then(|| rid.clone()),
            store_enabled: ctx.store_enabled,
        });
    let truncated = matches!(res.finish, Some(crate::finish::FinishKind::Length));
    let thinking_only_stop = res.full_text.trim().is_empty()
        && res.tool_calls.is_empty()
        && !had_media
        && !res.thinking_text.trim().is_empty();
    let interrupted = res.is_interrupted() || thinking_only_stop;
    let usage =
        StreamUsageMeta::from_outcome(ctx.provider.dialect, res, ctx.elapsed_ms, ctx.cost_known);
    let (continuation_segments, reasoning_blocks) = if res.continuation_segments.len() >= 2 {
        (Some(res.continuation_segments.as_slice()), None)
    } else if !res.reasoning_blocks.is_empty() {
        (None, Some(res.reasoning_blocks.as_slice()))
    } else {
        (None, None)
    };
    let thinking = core::mem::take(&mut res.thinking_text);
    let (thinking_text, thinking_duration_ms) = if thinking.trim().is_empty() {
        (None, None)
    } else {
        (Some(thinking.as_str()), Some(res.thinking_duration_ms))
    };
    let meta = AssistantProviderMeta {
        provider_id: &ctx.provider.id,
        provider_name: &ctx.provider.name,
        icon_slug: &ctx.provider.icon_slug,
        model_id: ctx.model,
        request_id: ctx.request_id,
        cancelled: res.is_cancelled(),
        interrupted,
        truncated,
        run_id: ctx.run_id,
        origin: ctx.origin,
        usage,
        server_state,
        continuation_segments,
        reasoning_blocks,
        tool_calls: (!res.tool_calls.is_empty()).then_some(res.tool_calls.as_slice()),
        attachments,
        grounding: (!res.grounding.is_empty()).then(|| grounding::grounding_meta(&res.grounding)),
        thinking_text,
        thinking_duration_ms,
    };
    serde_json::to_string(&meta)
}

fn build_assistant_meta_json(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
) -> BistreResult<(String, Vec<PathBuf>)> {
    let had_media = !res.media.is_empty();
    let (attachments, written_media) = store_commit_media(args, res)?;
    let ctx = AssistantMetaContext {
        provider: args.provider,
        model: args.model,
        request_id: args.request_id,
        run_id: args.run_id,
        origin: &args.origin,
        store_enabled: args.store_enabled,
        elapsed_ms: args.elapsed_ms,
        cost_known: args.cost_known,
    };
    let encoded = encode_assistant_meta_json(&ctx, res, attachments.as_deref(), had_media)
        .map_err(|err| {
            cleanup_orphan_media(&written_media);
            crate::tool_spill::err_internal(format!("assistant_meta_encode: {err}"))
        })?;
    Ok((encoded, written_media))
}

fn emit_err_diag(events_tx: &broadcast::Sender<crate::BroadcastEvent>, err: BistreError) {
    crate::events::emit_diag(events_tx, err.key, err.detail_code);
}

fn record_commit_error(
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    failed_key: &mut Option<String>,
    err: BistreError,
) {
    *failed_key = Some(err.key.as_key().to_owned());
    emit_err_diag(events_tx, err);
}

/// Persists a completed or partial assistant reply, WAL cleanup, optional wallet settlement,
/// and `NodeCommitted` event log in ONE `BEGIN IMMEDIATE` transaction.
///
/// Terminal `agent_runs` status is owned exclusively by `AgentRunMachine` finalization.
/// If commit fails after a billed stream, `wallet` is settled outside the failed transaction
/// so billed usage is never dropped.
pub(crate) fn commit_assistant_reply(
    args: &AssistantCommitArgs<'_>,
    res: &mut StreamOutcome,
    mut wallet: Option<PendingWalletSettlement>,
    failed_key: &mut Option<String>,
) -> Option<String> {
    if res.is_cancelled() || args.strip_unexecuted_tools {
        res.tool_calls.clear();
    }
    res.continuation_segments.clear();
    let (meta, written_media) = match build_assistant_meta_json(args, res) {
        Ok(pair) => pair,
        Err(err) => {
            if let Some(w) = wallet {
                w.settle(
                    args.storage,
                    args.events_tx,
                    args.thread_id,
                    &args.provider.id,
                    args.model,
                );
            }
            record_commit_error(args.events_tx, failed_key, err);
            return None;
        }
    };
    let final_text = core::mem::take(&mut res.full_text);
    let now_ms = crate::turn_context::utc_now_unix_ms();
    let finalization = AtomicTurnFinalization {
        run_completion: None,
        wallet_settlement: wallet
            .as_ref()
            .map(|w| w.to_atomic(args.thread_id, &args.provider.id, args.model)),
        log_events: true,
    };
    let commit = AtomicAssistantCommit {
        run_id: args.run_id.to_owned(),
        thread_id: args.thread_id.to_owned(),
        parent_id: Some(args.parent_id.to_owned()),
        source_node_id: args.manual_continue_source_id.map(str::to_owned),
        content: final_text,
        provider_meta_json: Some(meta),
        created_at_ms: now_ms,
        finalization,
    };
    match args.storage.commit_assistant_turn_atomic(commit) {
        Err(err) => {
            cleanup_orphan_media(&written_media);
            if let Some(w) = wallet {
                w.settle(
                    args.storage,
                    args.events_tx,
                    args.thread_id,
                    &args.provider.id,
                    args.model,
                );
            }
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
            crate::events::emit_with_cursor(
                args.events_tx,
                EngineEvent::NodeCommitted {
                    node: committed.node,
                },
                committed.node_cursor,
            );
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

#[cfg(test)]
#[path = "run_commit_tests.rs"]
mod tests;
