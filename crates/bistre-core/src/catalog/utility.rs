//! Background utility completions driven by Settings > Default models:
//! chat title generation, model-written compaction summaries, and message translation.
//!
//! Every background request:
//! - uses `store: false` (never stored on the provider's server);
//! - validates custom headers/body and reserves spend through Wallet Shield (fail closed)
//!   before sending, settling exact micro-USD usage into `wallet_ledger`.

use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreResult, GenerationParams, MoneyMicros, NodeRecord, NodeRole, ProviderProfile,
    ReasoningEffort, ThreadPatch, ThreadSummary, UsageMetrics,
};
use uuid::Uuid;

use crate::catalog::utility_prep::{
    PreparedUtilityTarget, UtilityPreStream, UtilitySettlement, UtilityTimeoutBilling,
    finish_utility_billing, prepare_utility_target, reserve_and_load_caps, settle_utility_timeout,
};
use crate::engine_runs::utc_now_unix_ms;
use crate::off_worker::{blocking, off_worker};
use crate::provider_prefs::DefaultModelsPrefs;
use crate::{InProcessEngine, compaction, providers, wallet};
use bistre_platform::net;

/// The built-in title prompt; a non-empty Default models title prompt replaces it.
pub use bistre_protocol::DEFAULT_TITLE_PROMPT;

const MAX_TITLE_OUTPUT_CHARS: usize = 60;
/// Output headroom for title generation: short-answer models stop in ~8 tokens, while
/// always-thinking models have room to think briefly and still emit visible title text.
const TITLE_MAX_OUTPUT_TOKENS: u32 = 1_024;
/// Hard bound on one title-generation request so background/manual titles never stall for minutes.
pub(crate) const TITLE_GENERATION_TIMEOUT: Duration = Duration::from_secs(30);

/// Which Settings > Default models slot runs a background request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UtilitySlot {
    Title,
    Summary,
    Translation,
    /// A question about the chat asked beside it, answered by the chat's own model.
    SideQuestion,
}

impl UtilitySlot {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Title => "title",
            Self::Summary => "summary",
            Self::Translation => "translation",
            Self::SideQuestion => "side_question",
        }
    }

    /// The ledger purpose this slot's spend is booked under.
    pub const fn purpose(self) -> bistre_protocol::SpendPurpose {
        match self {
            Self::Title => bistre_protocol::SpendPurpose::Title,
            Self::Summary => bistre_protocol::SpendPurpose::Summary,
            Self::Translation => bistre_protocol::SpendPurpose::Translation,
            Self::SideQuestion => bistre_protocol::SpendPurpose::Chat,
        }
    }

    pub(super) fn slot_override(self, prefs: &DefaultModelsPrefs) -> (bool, &str, &str) {
        let (f, p, m) = match self {
            Self::Title => (
                prefs.title_follow_global,
                &prefs.title_provider_id,
                &prefs.title_model_id,
            ),
            Self::Summary => (
                prefs.summary_follow_global,
                &prefs.summary_provider_id,
                &prefs.summary_model_id,
            ),
            Self::Translation => (
                prefs.translation_follow_global,
                &prefs.translation_provider_id,
                &prefs.translation_model_id,
            ),
            Self::SideQuestion => return (true, "", ""),
        };
        (f, p.trim(), m.trim())
    }
}

pub(crate) struct UtilityOutcome {
    pub(crate) text: String,
    pub(crate) provider: ProviderProfile,
    pub(crate) model_id: String,
    pub(crate) usage: UsageMetrics,
    pub(crate) cost_known: bool,
    pub(crate) finish_kind: Option<crate::finish::FinishKind>,
    pub(crate) thinking_len: usize,
}

pub(crate) fn clip_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

/// Cleans a model-generated chat title: first non-empty line, strips markdown heading markers,
/// surrounding quotes, and trailing punctuation, and caps length cleanly at Unicode boundaries.
pub fn sanitize_generated_title(raw: &str) -> String {
    let first_line = raw
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    let no_heading = first_line.trim_start_matches('#').trim();
    let unquoted = no_heading
        .trim_matches(['"', '\'', '`', '“', '”', '‘', '’'])
        .trim();
    let trimmed = unquoted.trim_end_matches(['.', '!', '?', ':', ';']);
    let normalized = trimmed.split_whitespace().collect::<Vec<_>>().join(" ");
    clip_chars(&normalized, MAX_TITLE_OUTPUT_CHARS)
}

async fn release_reservation_off_worker(reservation: Option<wallet::SpendReservation>) {
    let Some(res) = reservation else {
        return;
    };
    if let Err(err) = blocking(move || {
        drop(res);
        Ok(())
    })
    .await
    {
        tracing::warn!(
            key = err.key.as_key(),
            "utility reservation release task failed"
        );
    }
}

fn build_stream_options<'a>(
    target: &'a PreparedUtilityTarget,
    rates: Option<&crate::registry::ModelRates>,
    cached_caps: Vec<crate::capability_cache::CachedCapability>,
) -> providers::StreamRequestOptions<'a> {
    providers::StreamRequestOptions {
        allow_insecure_http: target.adv.allow_insecure_http,
        endpoint_path: target.adv.endpoint_path.as_deref(),
        auth_mode: target.adv.auth_mode,
        disable_legacy_fallback: !target.adv.use_legacy_fallback,
        extra_headers: target.overrides.headers.clone(),
        extra_body_fields: target.overrides.body_fields.clone(),
        model_supports_reasoning: rates.and_then(|r| r.reasoning),
        cached_caps,
        disable_prompt_cache: true,
        ..providers::StreamRequestOptions::default()
    }
}

struct UtilityStreamCtx<'a> {
    slot: UtilitySlot,
    thread_id: Option<&'a str>,
    target: &'a PreparedUtilityTarget,
    rates: Option<&'a crate::registry::ModelRates>,
    est_input: u64,
    system_prompt: &'a str,
    history: &'a [NodeRecord],
    max_output_tokens: u32,
    is_local: bool,
}

impl InProcessEngine {
    async fn prepare_utility_run(
        &self,
        slot: UtilitySlot,
        thread_id: Option<&str>,
        system_prompt: &str,
        history: &[NodeRecord],
    ) -> BistreResult<(
        PreparedUtilityTarget,
        Option<crate::registry::ModelRates>,
        u64,
        UtilityPreStream,
    )> {
        let storage = Arc::clone(&self.storage);
        let vault = self.vault();
        let tid = thread_id.map(str::to_owned);
        let target =
            blocking(move || prepare_utility_target(&storage, &vault, slot, tid.as_deref()))
                .await?;

        let est_input = compaction::estimate_branch_tokens_for_model(
            system_prompt,
            history,
            Some(&target.model),
        );
        let rates = target.adv.resolve_rates(
            &target.model,
            self.pricing()
                .rates_for(
                    &crate::registry::CatalogScope::of(&target.provider),
                    &target.model,
                )
                .await,
        );

        let storage = Arc::clone(&self.storage);
        let tid = thread_id.map(str::to_owned);
        let provider = target.provider.clone();
        let model = target.model.clone();
        let rates_for_res = rates.clone();
        let pre_stream = blocking(move || {
            reserve_and_load_caps(
                &storage,
                tid.as_deref(),
                &provider,
                &model,
                rates_for_res,
                est_input,
                slot,
            )
        })
        .await?;
        Ok((target, rates, est_input, pre_stream))
    }

    async fn stream_utility_outcome(
        &self,
        ctx: UtilityStreamCtx<'_>,
        pre_stream: &mut UtilityPreStream,
    ) -> BistreResult<providers::StreamOutcome> {
        let gen_params = GenerationParams {
            temperature_milli: None,
            max_output_tokens: Some(ctx.max_output_tokens),
            top_p_milli: None,
            // Title generation must not burn its small output cap on hidden reasoning.
            reasoning_effort: if ctx.slot == UtilitySlot::Title {
                ReasoningEffort::Off
            } else {
                ReasoningEffort::Adaptive
            },
        };
        let cached_caps = std::mem::take(&mut pre_stream.cached_caps);
        let opts = build_stream_options(ctx.target, ctx.rates, cached_caps);
        let cancel = providers::AtomicStopSignal::new();
        let partial_out = std::sync::Mutex::new(String::new());
        let http = match self.http_client() {
            Ok(client) => client,
            Err(err) => {
                release_reservation_off_worker(pre_stream.reservation.take()).await;
                return Err(err);
            }
        };
        let stream_fut = providers::stream_completion(
            providers::StreamCompletionRequest {
                client: &http,
                provider: &ctx.target.provider,
                keys: &ctx.target.keys,
                model: &ctx.target.model,
                system_prompt: ctx.system_prompt,
                history: ctx.history,
                gen_params,
                data_dir: None,
                options: &opts,
                cancel_flag: &cancel,
            },
            |d| crate::utility_chat::append_partial_utility_output(&partial_out, d),
            |t| crate::utility_chat::append_partial_utility_output(&partial_out, t),
        );
        let stream_res = if ctx.slot == UtilitySlot::Title {
            tokio::select! {
                res = stream_fut => res,
                () = tokio::time::sleep(TITLE_GENERATION_TIMEOUT) => {
                    providers::trigger_cancel(&cancel);
                    let partial = bistre_protocol::lock_or_recover(&partial_out, "utility_partial").clone();
                    let timeout_ctx = UtilityTimeoutBilling {
                        reservation: pre_stream.reservation.take(),
                        slot: ctx.slot,
                        thread_id: ctx.thread_id.map(str::to_owned),
                        provider: ctx.target.provider.clone(),
                        model: ctx.target.model.clone(),
                        rates: ctx.rates.cloned(),
                        est_input: ctx.est_input,
                        partial_output: partial,
                        is_local: ctx.is_local,
                    };
                    off_worker(&self.storage, move |s| {
                        settle_utility_timeout(s, timeout_ctx);
                        Ok(())
                    }).await?;
                    return Err(crate::tool_spill::err_stream("title_timeout"));
                }
            }
        } else {
            stream_fut.await
        };
        match stream_res {
            Ok(out) => Ok(out),
            Err(err) => {
                release_reservation_off_worker(pre_stream.reservation.take()).await;
                Err(err)
            }
        }
    }

    pub(crate) async fn run_utility_completion(
        &self,
        slot: UtilitySlot,
        thread_id: Option<&str>,
        system_prompt: &str,
        user_prompt: &str,
        max_output_tokens: u32,
    ) -> BistreResult<UtilityOutcome> {
        let user_node = crate::events::make_node(
            (
                Uuid::now_v7().to_string(),
                thread_id.unwrap_or("utility"),
                None,
            ),
            NodeRole::User,
            user_prompt.to_owned(),
            None,
            utc_now_unix_ms(),
        );
        let history = [user_node];
        let (target, rates, est_input, mut pre_stream) = self
            .prepare_utility_run(slot, thread_id, system_prompt, &history)
            .await?;
        let is_local = net::is_loopback_url(&target.provider.base_url);
        let mut outcome = self
            .stream_utility_outcome(
                UtilityStreamCtx {
                    slot,
                    thread_id,
                    target: &target,
                    rates: rates.as_ref(),
                    est_input,
                    system_prompt,
                    history: &history,
                    max_output_tokens,
                    is_local,
                },
                &mut pre_stream,
            )
            .await?;
        if !is_local {
            let counted_out =
                compaction::estimate_tokens_for_model(&outcome.full_text, Some(&target.model));
            let (billable, _) = wallet::billable_usage(&outcome.usage, est_input, counted_out);
            outcome.usage = billable;
        }
        let cost = providers::estimate_cost_micros(&target.provider, rates, &outcome.usage);
        outcome.usage.estimated_cost_micros = cost.unwrap_or(MoneyMicros::ZERO);
        let settlement = UtilitySettlement {
            reservation: pre_stream.reservation.take(),
            slot,
            thread_id: thread_id.map(str::to_owned),
            provider: target.provider.clone(),
            model: target.model.clone(),
            applied_heals: outcome.applied_heals,
            usage: outcome.usage,
        };
        off_worker(&self.storage, move |s| {
            finish_utility_billing(s, settlement);
            Ok(())
        })
        .await?;
        Ok(UtilityOutcome {
            text: outcome.full_text.trim().to_owned(),
            provider: target.provider,
            model_id: target.model,
            usage: outcome.usage,
            cost_known: cost.is_some(),
            finish_kind: outcome.finish,
            thinking_len: outcome.thinking_text.len(),
        })
    }

    /// Generates and persists a short title for `thread_id` using the Default models Title slot.
    pub(crate) async fn generate_thread_title_inner(
        &self,
        thread_id: &str,
    ) -> BistreResult<ThreadSummary> {
        let tid = thread_id.to_owned();
        let (prompt, exchange) = off_worker(&self.storage, move |s| {
            crate::catalog::utility_chat::prepare_title_exchange(s, &tid)
        })
        .await?;
        let out = self
            .run_utility_completion(
                UtilitySlot::Title,
                Some(thread_id),
                &prompt,
                &exchange,
                TITLE_MAX_OUTPUT_TOKENS,
            )
            .await
            .inspect_err(|err| {
                let d = err.detail_code.as_deref().unwrap_or("");
                bistre_platform::diag_log::record(
                    "warn",
                    "title",
                    &format!("generate failed key={} detail={d}", err.key.as_key()),
                );
            })?;
        let clean = sanitize_generated_title(&out.text);
        if clean.is_empty() {
            bistre_platform::diag_log::record(
                "warn",
                "title",
                &format!(
                    "empty title returned by dialect={} model={} finish={:?} thinking_len={} output_tokens={}",
                    out.provider.dialect.as_str(),
                    out.model_id,
                    out.finish_kind,
                    out.thinking_len,
                    out.usage.output_tokens,
                ),
            );
            return Err(crate::tool_spill::err_provider("empty_title"));
        }
        bistre_platform::diag_log::record(
            "info",
            "title",
            &format!(
                "generated via dialect={} model={}",
                out.provider.dialect.as_str(),
                out.model_id
            ),
        );
        let tid = thread_id.to_owned();
        off_worker(&self.storage, move |s| {
            s.update_thread(
                tid,
                ThreadPatch {
                    title: Some(clean),
                    ..ThreadPatch::default()
                },
            )
        })
        .await
    }
}

/// The title prompt a run sends: the setting when it holds a prompt of its own, else the
/// built-in one.
pub(crate) fn title_prompt(setting: &str) -> &str {
    let custom = setting.trim();
    if custom.is_empty() {
        DEFAULT_TITLE_PROMPT
    } else {
        custom
    }
}

#[cfg(test)]
#[path = "utility_tests.rs"]
mod tests;
