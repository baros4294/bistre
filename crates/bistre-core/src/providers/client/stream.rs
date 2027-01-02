//! Typed streaming completion entry point, preupload lifecycle, wire tap recording,
//! and SSE frame transport loop.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, NodeRecord, ProviderDialect,
    ProviderProfile,
};

use super::dispatch::{DispatchContext, DispatchFailure, dispatch_with_context};
use super::lifecycle::{AtomicStopSignal, until_cancelled};
use super::transport::{StreamCallbacks, read_sse_stream};
use super::wire_prep::{LazyFallbackBuilder, build_and_record_wire, prepare_attachment_metadata};
use crate::attachment_upload::{DurablePreuploadCtx, UploadedAttachmentRefs};
use crate::credentials::KeyRing;
use crate::privacy_policy::{StreamRequestOptions, WireRequest};
use crate::providers::idle_timeout::StreamIdleTracker;
#[cfg(any(test, feature = "replay-harness"))]
use crate::run_machine::wire_tap::{WireExchangeTap, WireTapInit};
use crate::tool_spill::err_stream;
use crate::wire_stream::{StreamDisposition, StreamOutcome, StreamState};
use bistre_platform::http_clients::{HttpClient, HttpResponse};

/// Explicit immutable parameters for a single provider streaming completion call.
pub(crate) struct StreamCompletionRequest<'a, 'o> {
    pub(crate) client: &'a HttpClient,
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) keys: &'a KeyRing,
    pub(crate) model: &'a str,
    pub(crate) system_prompt: &'a str,
    pub(crate) history: &'a [NodeRecord],
    pub(crate) gen_params: GenerationParams,
    pub(crate) data_dir: Option<&'a Path>,
    pub(crate) options: &'a StreamRequestOptions<'o>,
    pub(crate) cancel_flag: &'a AtomicStopSignal,
}

pub(super) struct PreparedStream<'a> {
    pub(super) clean_model: &'a str,
    pub(super) base: &'a str,
    pub(super) primary_key: &'a str,
    pub(super) store_server_state: bool,
    pub(super) uploaded: UploadedAttachmentRefs,
    pub(super) extracted_files: HashMap<String, String>,
}

/// Streams a completion across all Big 3 + Custom dialects with native attachments,
/// prompt caching, replay wire tapping, cancellation, and ephemeral file cleanup.
pub(crate) async fn stream_completion<F, T>(
    req: StreamCompletionRequest<'_, '_>,
    mut on_delta: F,
    mut on_thinking: T,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    let mut callbacks = StreamCallbacks {
        on_delta: &mut on_delta,
        on_thinking: &mut on_thinking,
        tool_call_hook: None,
    };
    stream_completion_dyn(&req, &mut callbacks).await
}

/// Variant of [`stream_completion`] that also invokes `on_tool_call` immediately as each
/// individual tool call finishes decoding mid-stream (before the SSE stream terminates).
#[cfg(feature = "desktop-host")]
pub(crate) async fn stream_completion_with_tool_hook<F, T, C>(
    req: StreamCompletionRequest<'_, '_>,
    mut on_delta: F,
    mut on_thinking: T,
    mut on_tool_call: C,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
    C: FnMut(usize, &crate::replay_policy::StoredToolCall) + Send,
{
    let mut callbacks = StreamCallbacks {
        on_delta: &mut on_delta,
        on_thinking: &mut on_thinking,
        tool_call_hook: Some(&mut on_tool_call),
    };
    stream_completion_dyn(&req, &mut callbacks).await
}

async fn stream_completion_dyn(
    req: &StreamCompletionRequest<'_, '_>,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    let clean_model = req.model.trim();
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    if req.provider.requires_api_key() && req.keys.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let store_server_state = !req.options.private_requests && req.options.store;
    let base = req.provider.base_url.trim_end_matches('/');
    crate::privacy_policy::require_secure_provider_url(base, req.options.allow_insecure_http)?;
    let primary_key = req.keys.primary().unwrap_or("");

    let Some(uploaded) = preupload_for_stream(req, base, primary_key, store_server_state).await
    else {
        return Ok(StreamOutcome {
            disposition: StreamDisposition::Cancelled,
            ..StreamOutcome::default()
        });
    };
    let openrouter = bistre_protocol::dialect::is_openrouter_base(base);
    let (unsent, extracted_files) = prepare_attachment_metadata(
        req.data_dir,
        req.history,
        &uploaded.refs,
        req.provider.dialect,
        openrouter,
        req.options.reads,
    )
    .await?;
    let prepared = PreparedStream {
        clean_model,
        base,
        primary_key,
        store_server_state,
        uploaded,
        extracted_files,
    };
    let result = execute_stream_session(req, &prepared, callbacks).await;

    // Files uploaded for this request alone (`store: false`) are deleted on every path
    // (success, error, and Stop), with bounded retry + SQLite durability on transient failures.
    let cleanup_ctx = crate::remote_cleanup::EphemeralCleanupCtx {
        client: req.client,
        storage: req.options.storage,
        provider_id: &req.provider.id,
        base_url: base,
        api_key: primary_key,
        allow_insecure_http: req.options.allow_insecure_http,
    };
    crate::remote_cleanup::cleanup_ephemeral_uploads(
        &cleanup_ctx,
        &prepared.uploaded.ephemeral_ids,
    )
    .await;
    result.map(|mut out| {
        out.notices.extend(
            unsent
                .into_iter()
                .map(|name| (DiagnosticKey::AttachmentNotSent, name)),
        );
        out
    })
}

async fn preupload_for_stream(
    req: &StreamCompletionRequest<'_, '_>,
    base: &str,
    primary_key: &str,
    store_server_state: bool,
) -> Option<UploadedAttachmentRefs> {
    let uploaded_tracker = Arc::new(Mutex::new(Vec::new()));
    let upload_ctx = DurablePreuploadCtx {
        client: req.client,
        storage: req.options.storage,
        provider_id: &req.provider.id,
        dialect: req.provider.dialect,
        base,
        api_key: primary_key,
        data_dir: req.data_dir,
        store_server_state,
        allow_insecure_http: req.options.allow_insecure_http,
        ephemeral_tracker: Some(&uploaded_tracker),
    };
    let uploaded = tokio::select! {
        biased;
        () = until_cancelled(req.cancel_flag) => None,
        u = crate::attachment_upload::preupload_attachments_durable(&upload_ctx, req.history) => Some(u),
    };
    if uploaded.is_none() {
        let partial = bistre_protocol::lock_or_recover(&uploaded_tracker, "ephemeral_tracker")
            .drain(..)
            .collect::<Vec<_>>();
        for (dialect, file_id) in partial {
            crate::remote_cleanup::spawn_bounded_delete_retry(
                crate::remote_cleanup::DetachedDeleteTask {
                    client: req.client.clone(),
                    storage: req.options.storage.cloned(),
                    provider_id: req.provider.id.clone(),
                    dialect,
                    base_url: base.to_owned(),
                    api_key: zeroize::Zeroizing::new(primary_key.to_owned()),
                    file_id,
                    allow_insecure_http: req.options.allow_insecure_http,
                },
            );
        }
    }
    uploaded
}

fn prepare_effective_options<'o>(
    dialect: ProviderDialect,
    options: &StreamRequestOptions<'o>,
    has_uploads: bool,
) -> StreamRequestOptions<'o> {
    let mut effective = options.clone();
    if dialect == ProviderDialect::Anthropic {
        let mut push_beta = |flag: bool, header: &str| {
            if flag && !effective.anthropic_beta_headers.iter().any(|b| b == header) {
                effective.anthropic_beta_headers.push(header.to_owned());
            }
        };
        push_beta(has_uploads, bistre_protocol::dialect::ANTHROPIC_BETA_FILES);
        push_beta(
            effective.anthropic_server_compaction,
            bistre_protocol::dialect::ANTHROPIC_BETA_CONTEXT_MANAGEMENT,
        );
    }
    effective
}

async fn execute_stream_session(
    req: &StreamCompletionRequest<'_, '_>,
    prepared: &PreparedStream<'_>,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    // Uploaded files belong to the key that uploaded them (the primary).
    let pinned_keys;
    let request_keys = if prepared.uploaded.refs.is_empty() {
        req.keys
    } else {
        pinned_keys = req.keys.primary_only();
        &pinned_keys
    };

    let mut effective_opts = prepare_effective_options(
        req.provider.dialect,
        req.options,
        !prepared.uploaded.refs.is_empty(),
    );
    let mut state = StreamState::for_dialect(req.provider.dialect);
    state.allowed_tool_names =
        crate::long_decode::extract_allowed_tool_names(req.options.tools_wire);
    #[cfg(any(test, feature = "replay-harness"))]
    let mut wire_tap = WireExchangeTap::new(WireTapInit {
        recorder: req.options.replay_recorder.clone(),
        private_requests: req.options.private_requests,
        request_id: req.options.raw_request_id.unwrap_or("live:llm"),
        dialect: req.provider.dialect,
        model: prepared.clean_model,
        system_prompt: req.system_prompt,
        history: req.history,
        tools_wire: req.options.tools_wire,
        previous_server_id: effective_opts.previous_server_id,
    });
    let mut idle_tracker = StreamIdleTracker::for_effort(
        &req.gen_params.reasoning_effort,
        tokio::time::Instant::now(),
    );
    let Some((resp, baseline_wire)) = dispatch_stream_with_chain_fallback(
        req,
        prepared,
        request_keys,
        &mut effective_opts,
        &mut state,
        #[cfg(any(test, feature = "replay-harness"))]
        &mut wire_tap,
        &mut idle_tracker,
    )
    .await?
    else {
        return Ok(state.out);
    };

    state.out.dispatched = true;
    let wire_dialect = baseline_wire.dialect;
    #[cfg(any(test, feature = "replay-harness"))]
    wire_tap.set_response(wire_dialect, resp.status().as_u16(), resp.headers());
    read_sse_stream(
        req,
        resp,
        wire_dialect,
        &mut state,
        #[cfg(any(test, feature = "replay-harness"))]
        &mut wire_tap,
        &mut idle_tracker,
        callbacks,
    )
    .await
}

async fn dispatch_stream_with_chain_fallback(
    req: &StreamCompletionRequest<'_, '_>,
    prepared: &PreparedStream<'_>,
    request_keys: &KeyRing,
    effective_opts: &mut StreamRequestOptions<'_>,
    state: &mut StreamState,
    #[cfg(any(test, feature = "replay-harness"))] wire_tap: &mut WireExchangeTap<'_>,
    idle_tracker: &mut StreamIdleTracker,
) -> BistreResult<Option<(HttpResponse, WireRequest)>> {
    let is_chained = prepared.store_server_state && effective_opts.previous_server_id.is_some();
    // When chained, attempt once WITHOUT blind heals or dialect downgrade; if rejected with
    // 400/404/410/422, rebuild the full unchained request on the same dialect first.
    let mut wire_to_send = build_and_record_wire(req, prepared, effective_opts).await?;
    let mut allow_heal = !is_chained;
    let dispatched = loop {
        let fallback_builder = allow_heal
            .then(|| LazyFallbackBuilder::new(req, prepared, effective_opts))
            .flatten();
        let mut ctx = DispatchContext {
            client: req.client,
            keys: request_keys,
            request_timeout: None,
            notices: &mut state.out.notices,
            applied_heals: &mut state.out.applied_heals,
            allow_heal_and_fallback: allow_heal,
            extracted_files: &prepared.extracted_files,
            started_at_out: &mut state.started_at,
            fallback_builder,
        };
        let attempt = tokio::select! {
            biased;
            () = until_cancelled(req.cancel_flag) => None,
            r = idle_tracker.next_chunk(Box::pin(dispatch_with_context(wire_to_send, &mut ctx))) => {
                Some(match r {
                    Ok(res) => res,
                    Err(_) => Err(DispatchFailure::Other(err_stream("idle_timeout"))),
                })
            }
        };
        if !allow_heal
            && let Some(Err(ref failure)) = attempt
            && is_chain_rejection(failure.error())
        {
            effective_opts.previous_server_id = None;
            effective_opts.chain_first_new_index = 0;
            #[cfg(any(test, feature = "replay-harness"))]
            wire_tap.set_previous_server_id(None);
            state.out.notices.push((
                DiagnosticKey::ProviderRequestHealed,
                "heal_drop_server_chain".to_owned(),
            ));
            wire_to_send = build_and_record_wire(req, prepared, effective_opts).await?;
            allow_heal = true;
        } else {
            break attempt;
        }
    };
    let Some(dispatched) = dispatched else {
        #[cfg(any(test, feature = "replay-harness"))]
        wire_tap.finish_cancelled();
        state.finalize_timing_at(Instant::now());
        state.out.disposition = StreamDisposition::Cancelled;
        return Ok(None);
    };
    match dispatched {
        Ok(pair) => Ok(Some(pair)),
        Err(failure) => Err(finalize_dispatch_failure(
            req,
            prepared,
            #[cfg(any(test, feature = "replay-harness"))]
            wire_tap,
            failure,
        )
        .await),
    }
}

fn is_chain_rejection(err: &BistreError) -> bool {
    err.retry_meta
        .as_ref()
        .is_some_and(|m| matches!(m.status, 400 | 404 | 410 | 422))
}

async fn finalize_dispatch_failure(
    req: &StreamCompletionRequest<'_, '_>,
    prepared: &PreparedStream<'_>,
    #[cfg(any(test, feature = "replay-harness"))] wire_tap: &mut WireExchangeTap<'_>,
    failure: DispatchFailure,
) -> BistreError {
    let err = match failure {
        DispatchFailure::Http(cap) => {
            #[cfg(any(test, feature = "replay-harness"))]
            wire_tap.finish_http_error(cap.dialect, cap.status, &cap.headers, &cap.err, &cap.body);
            cap.err
        }
        DispatchFailure::Other(err) => {
            #[cfg(any(test, feature = "replay-harness"))]
            {
                let retryable = err.key == DiagnosticKey::ProviderStreamInterrupted;
                wire_tap.finish_stream_error(&err, retryable);
            }
            err
        }
    };
    if !prepared.uploaded.refs.is_empty()
        && matches!(
            err.key,
            DiagnosticKey::ProviderRequestFailed | DiagnosticKey::ProviderAuthFailed
        )
    {
        crate::attachments::evict_remote_file_cache_async(
            req.data_dir,
            req.provider.dialect,
            prepared.base,
            prepared.primary_key,
        )
        .await;
    }
    err
}
