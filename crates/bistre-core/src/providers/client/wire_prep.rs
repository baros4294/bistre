//! Wire request preparation and off-worker attachment encoding for streaming turns.

use bistre_protocol::ThinDeserialize;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreResult, GenerationParams, NodeRecord, NodeRole, ProviderDialect};
use serde::de::IgnoredAny;

use super::stream::{PreparedStream, StreamCompletionRequest};
use crate::agent_tools::WireTool;
use crate::context::parsed_history::{from_json_lenient, lenient_opt, lenient_or_default};
use crate::privacy_policy::{StreamRequestOptions, WireRequest};
use crate::registry::ModalitySet;
use crate::replay_policy::ReplayContext;
use crate::request_body::{
    StreamFallbackInput, build_stream_fallback_request_full, build_stream_request_full, chain_skip,
    has_legacy_fallback,
};

#[derive(Default, ThinDeserialize)]
struct AttachmentMetaProbe {
    #[thin_serde(default, deserialize_with = "lenient_or_default")]
    attachments: Vec<IgnoredAny>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    tool_result: Option<ToolResultMediaProbe>,
}

#[derive(Default, ThinDeserialize)]
struct ToolResultMediaProbe {
    #[thin_serde(default, deserialize_with = "lenient_or_default")]
    media_attachments: Vec<IgnoredAny>,
}

fn node_has_disk_attachments(node: &NodeRecord) -> bool {
    let Some(raw) = node.provider_meta_json.as_deref() else {
        return false;
    };
    match node.role {
        NodeRole::User | NodeRole::Assistant => {
            if !raw.contains("\"attachments\"") && !raw.contains('\\') {
                return false;
            }
            !from_json_lenient::<AttachmentMetaProbe>(raw)
                .attachments
                .is_empty()
        }
        NodeRole::Tool => {
            if !raw.contains("media_attachments") && !raw.contains('\\') {
                return false;
            }
            from_json_lenient::<AttachmentMetaProbe>(raw)
                .tool_result
                .is_some_and(|r| !r.media_attachments.is_empty())
        }
        NodeRole::System | NodeRole::Unknown => false,
    }
}

fn active_history_skip(
    dialect: ProviderDialect,
    store_server_state: bool,
    opts: &StreamRequestOptions<'_>,
    is_fallback: bool,
) -> usize {
    if is_fallback {
        return 0;
    }
    match dialect {
        ProviderDialect::OpenAi => chain_skip(store_server_state, opts),
        ProviderDialect::GoogleGemini if opts.gemini_cached_content.is_none() => {
            chain_skip(store_server_state, opts)
        }
        _ => 0,
    }
}

fn active_slice_may_read_disk(
    req: &StreamCompletionRequest<'_, '_>,
    store_server_state: bool,
    opts: &StreamRequestOptions<'_>,
    is_fallback: bool,
) -> bool {
    if req.data_dir.is_none() {
        return false;
    }
    let skip = active_history_skip(req.provider.dialect, store_server_state, opts, is_fallback);
    req.history
        .get(skip..)
        .unwrap_or(&[])
        .iter()
        .any(node_has_disk_attachments)
}

struct OwnedWireOptionBuffers {
    replay_ctx: Option<ReplayContext>,
    tools_wire: Option<Vec<WireTool>>,
    previous_server_id: Option<String>,
    endpoint_path: Option<String>,
    voice: Option<String>,
    raw_request_id: Option<String>,
    transient_images_b64: Vec<String>,
    gemini_cached_content: Option<String>,
}

impl OwnedWireOptionBuffers {
    fn split_from_borrowed(
        opts: &StreamRequestOptions<'_>,
    ) -> (StreamRequestOptions<'static>, Self) {
        let base = StreamRequestOptions {
            replay_ctx: None,
            tools_wire: None,
            previous_server_id: None,
            chain_first_new_index: opts.chain_first_new_index,
            store: opts.store,
            private_requests: opts.private_requests,
            allow_insecure_http: opts.allow_insecure_http,
            storage: None,
            anthropic_cache_1h: opts.anthropic_cache_1h,
            anthropic_server_compaction: opts.anthropic_server_compaction,
            endpoint_path: None,
            auth_mode: opts.auth_mode,
            disable_legacy_fallback: opts.disable_legacy_fallback,
            reply_prefill: opts.reply_prefill.clone(),
            anthropic_beta_headers: opts.anthropic_beta_headers.clone(),
            extra_headers: opts.extra_headers.clone(),
            extra_body_fields: opts.extra_body_fields.clone(),
            media_out: opts.media_out,
            reads: opts.reads,
            voice: None,
            media_pick: opts.media_pick.clone(),
            provider_tools: opts.provider_tools,
            paid_tools: opts.paid_tools,
            raw_request_id: None,
            transient_images_b64: &[],
            service_tier: opts.service_tier,
            background_long_decode: opts.background_long_decode,
            model_supports_reasoning: opts.model_supports_reasoning,
            model_max_output: opts.model_max_output,
            cached_caps: opts.cached_caps.clone(),
            disable_prompt_cache: opts.disable_prompt_cache,
            flatten_tool_history: opts.flatten_tool_history,
            gemini_cached_content: None,
            #[cfg(any(test, feature = "replay-harness"))]
            replay_recorder: opts.replay_recorder.clone(),
        };
        let buffers = Self {
            replay_ctx: opts.replay_ctx.cloned(),
            tools_wire: opts.tools_wire.map(<[WireTool]>::to_vec),
            previous_server_id: opts.previous_server_id.map(str::to_owned),
            endpoint_path: opts.endpoint_path.map(str::to_owned),
            voice: opts.voice.map(str::to_owned),
            raw_request_id: opts.raw_request_id.map(str::to_owned),
            transient_images_b64: opts.transient_images_b64.to_vec(),
            gemini_cached_content: opts.gemini_cached_content.map(str::to_owned),
        };
        (base, buffers)
    }

    fn apply<'a>(&'a self, base: StreamRequestOptions<'static>) -> StreamRequestOptions<'a> {
        StreamRequestOptions {
            replay_ctx: self.replay_ctx.as_ref(),
            tools_wire: self.tools_wire.as_deref(),
            previous_server_id: self.previous_server_id.as_deref(),
            storage: None,
            endpoint_path: self.endpoint_path.as_deref(),
            voice: self.voice.as_deref(),
            raw_request_id: self.raw_request_id.as_deref(),
            transient_images_b64: &self.transient_images_b64,
            gemini_cached_content: self.gemini_cached_content.as_deref(),
            ..base
        }
    }
}

/// Computes unsent attachment notices and pre-extracted document fallbacks on Tokio's blocking
/// pool, skipping the pool completely when no user turn carries attachment metadata.
pub(super) async fn prepare_attachment_metadata(
    data_dir: Option<&Path>,
    history: &[NodeRecord],
    uploaded_refs: &HashMap<String, String>,
    dialect: ProviderDialect,
    openrouter: bool,
    reads: Option<ModalitySet>,
) -> BistreResult<(Vec<String>, HashMap<String, String>)> {
    let Some(dir) = data_dir else {
        return Ok((Vec::new(), HashMap::new()));
    };
    let attachment_nodes: Vec<NodeRecord> = history
        .iter()
        .filter(|n| n.role == NodeRole::User && node_has_disk_attachments(n))
        .cloned()
        .collect();
    if attachment_nodes.is_empty() {
        return Ok((Vec::new(), HashMap::new()));
    }
    let dir = dir.to_path_buf();
    let refs = uploaded_refs.clone();
    crate::off_worker::blocking(move || {
        let unsent = crate::attachments::unsent_attachment_names_for_target(
            &dir,
            &attachment_nodes,
            &refs,
            dialect,
            openrouter,
            reads,
        );
        let extracted =
            crate::attachments::extract_input_file_fallbacks(&dir, &attachment_nodes, &refs);
        Ok((unsent, extracted))
    })
    .await
}

struct OwnedWireInputs {
    dialect: ProviderDialect,
    base: String,
    clean_model: String,
    system_prompt: String,
    history: Vec<NodeRecord>,
    gen_params: GenerationParams,
    store_server_state: bool,
    data_dir: Option<PathBuf>,
    refs: HashMap<String, String>,
    base_opts: StreamRequestOptions<'static>,
    opt_buffers: OwnedWireOptionBuffers,
}

impl OwnedWireInputs {
    fn from_stream(
        req: &StreamCompletionRequest<'_, '_>,
        prepared: &PreparedStream<'_>,
        effective_opts: &StreamRequestOptions<'_>,
    ) -> Self {
        let (base_opts, opt_buffers) = OwnedWireOptionBuffers::split_from_borrowed(effective_opts);
        Self {
            dialect: req.provider.dialect,
            base: prepared.base.to_owned(),
            clean_model: prepared.clean_model.to_owned(),
            system_prompt: req.system_prompt.to_owned(),
            history: req.history.to_vec(),
            gen_params: req.gen_params.clone(),
            store_server_state: prepared.store_server_state,
            data_dir: req.data_dir.map(Path::to_path_buf),
            refs: prepared.uploaded.refs.clone(),
            base_opts,
            opt_buffers,
        }
    }
}

/// Zero-allocation handle that constructs a dialect downgrade [`WireRequest`] only when HTTP
/// error handling triggers [`crate::error_policy::should_fallback_wire`].
pub(super) struct LazyFallbackBuilder<'a, 'o> {
    req: &'a StreamCompletionRequest<'a, 'o>,
    prepared: &'a PreparedStream<'a>,
    effective_opts: &'a StreamRequestOptions<'o>,
}

impl<'a, 'o> LazyFallbackBuilder<'a, 'o> {
    pub(super) fn new(
        req: &'a StreamCompletionRequest<'a, 'o>,
        prepared: &'a PreparedStream<'a>,
        effective_opts: &'a StreamRequestOptions<'o>,
    ) -> Option<Self> {
        has_legacy_fallback(req.provider.dialect, prepared.base, effective_opts).then_some(Self {
            req,
            prepared,
            effective_opts,
        })
    }

    pub(super) async fn build(&self) -> BistreResult<Option<WireRequest>> {
        if !active_slice_may_read_disk(
            self.req,
            self.prepared.store_server_state,
            self.effective_opts,
            true,
        ) {
            return Ok(build_stream_fallback_request_full(&StreamFallbackInput {
                dialect: self.req.provider.dialect,
                base: self.prepared.base,
                model: self.prepared.clean_model,
                system_prompt: self.req.system_prompt,
                history: self.req.history,
                gen_params: &self.req.gen_params,
                data_dir: self.req.data_dir,
                gemini_uris: &self.prepared.uploaded.refs,
                options: self.effective_opts,
            }));
        }
        let inputs = OwnedWireInputs::from_stream(self.req, self.prepared, self.effective_opts);
        crate::off_worker::blocking(move || {
            let opts = inputs.opt_buffers.apply(inputs.base_opts);
            Ok(build_stream_fallback_request_full(&StreamFallbackInput {
                dialect: inputs.dialect,
                base: &inputs.base,
                model: &inputs.clean_model,
                system_prompt: &inputs.system_prompt,
                history: &inputs.history,
                gen_params: &inputs.gen_params,
                data_dir: inputs.data_dir.as_deref(),
                gemini_uris: &inputs.refs,
                options: &opts,
            }))
        })
        .await
    }
}

/// Builds the primary dialect-specific [`WireRequest`] inline when no active turn can read disk
/// attachments, or on Tokio's blocking pool when attachment I/O is possible, then records raw
/// exchanges.
pub(super) async fn build_and_record_wire(
    req: &StreamCompletionRequest<'_, '_>,
    prepared: &PreparedStream<'_>,
    effective_opts: &StreamRequestOptions<'_>,
) -> BistreResult<WireRequest> {
    let wire =
        if active_slice_may_read_disk(req, prepared.store_server_state, effective_opts, false) {
            let inputs = OwnedWireInputs::from_stream(req, prepared, effective_opts);
            crate::off_worker::blocking(move || {
                let opts = inputs.opt_buffers.apply(inputs.base_opts);
                Ok(build_stream_request_full(
                    inputs.dialect,
                    &inputs.base,
                    &inputs.clean_model,
                    &inputs.system_prompt,
                    &inputs.history,
                    inputs.gen_params,
                    inputs.store_server_state,
                    inputs.data_dir.as_deref(),
                    &inputs.refs,
                    &opts,
                ))
            })
            .await?
        } else {
            build_stream_request_full(
                req.provider.dialect,
                prepared.base,
                prepared.clean_model,
                req.system_prompt,
                req.history,
                req.gen_params.clone(),
                prepared.store_server_state,
                req.data_dir,
                &prepared.uploaded.refs,
                effective_opts,
            )
        };

    if let (Some(id), Some(body)) = (req.options.raw_request_id, &wire.body) {
        crate::raw_exchange::record_wire_body_if_allowed(
            id,
            &wire.url,
            body,
            req.options.private_requests,
        );
    }
    Ok(wire)
}
