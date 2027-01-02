//! Stream success, billing settlement, and auto-continuation handling for
//! [`super::engine_runs::DurableRun`].

use std::sync::Arc;

use bistre_protocol::run_machine::IncompleteReason;
use bistre_protocol::{ProviderProfile, RunStatus};
use bistre_storage::StorageHandle;

use super::engine_runs::{DurableRun, PendingSteering, PreparedStep};
use crate::context::turn_context::cache_metrics::total_prompt_tokens_for_dialect;
use crate::engine::crash_resume::classify_incomplete;
use crate::engine::run_machine::{RunEvent, RunMachineState, StreamHopResult};
use crate::events::{emit_diag_logged, note_write};
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::registry::CatalogScope;
use crate::turn_context::StreamServices;
use crate::wallet::SpendReservation;
use crate::{DiagnosticKey, MoneyMicros, broadcast, providers};

pub(super) struct ReplyCommitCtx {
    pub(super) storage: Arc<StorageHandle>,
    pub(super) services: StreamServices,
    pub(super) events_tx: broadcast::Sender<crate::BroadcastEvent>,
    pub(super) thread_id: String,
    pub(super) run_id: String,
    pub(super) parent_id: String,
    pub(super) provider: ProviderProfile,
    pub(super) model: String,
    pub(super) request_id: String,
    pub(super) fallback_hashes: (String, String),
    pub(super) elapsed_ms: i64,
    pub(super) manual_continue_source_id: Option<String>,
}

struct StreamOkJob {
    commit: ReplyCommitCtx,
    scope: CatalogScope,
    prov_adv: ProviderAdvancedPrefs,
    is_local: bool,
    estimated_input_tokens: u64,
    step_rec_id: Option<String>,
    reservation: Option<SpendReservation>,
    surcharge_reservation: Option<SpendReservation>,
    combined: providers::StreamOutcome,
    step_incomplete: Option<IncompleteReason>,
    strip_unexecuted_tools: bool,
}

struct StreamOkResult {
    cost_known: bool,
    cost_delta: MoneyMicros,
    prompt_tokens: u64,
    cached_tokens: u64,
    out_tokens: u64,
    ctx_tokens: u64,
    committed_id: Option<String>,
    commit_fail: Option<String>,
}

impl DurableRun<'_> {
    pub(super) async fn handle_stream_ok(
        &mut self,
        state: &RunMachineState,
        step: &mut PreparedStep,
        (request_id, step_rec_id, elapsed_ms): (&str, Option<&str>, i64),
        res: providers::StreamOutcome,
    ) -> RunEvent {
        self.retry_started = None;
        let combined = self.stitch_hop_outcome(step, res);
        let step_incomplete = classify_incomplete(&combined);
        let (paused_turn, abnormal_stop) = classify_finish_flags(&combined, step_incomplete);
        let is_cancelled = combined.is_cancelled();
        let pending_tool_calls = if is_cancelled {
            Vec::new()
        } else {
            combined.tool_calls.clone()
        };
        let effective_paused = paused_turn && !is_cancelled;
        let will_gate = state.will_gate_tools(&pending_tool_calls, effective_paused);
        #[cfg(feature = "desktop-host")]
        if will_gate || is_cancelled || pending_tool_calls.is_empty() {
            self.pending_speculative_prefetch = None;
        }
        let job = StreamOkJob {
            commit: self.reply_commit_ctx(Some(step), request_id, elapsed_ms),
            scope: self.scope.clone(),
            prov_adv: step.prov_adv.clone(),
            is_local: self.is_local,
            estimated_input_tokens: step.estimated_input_tokens,
            step_rec_id: step_rec_id.map(str::to_owned),
            reservation: step.reservation.take(),
            surcharge_reservation: step.surcharge_reservation.take(),
            combined,
            step_incomplete,
            strip_unexecuted_tools: will_gate || is_cancelled,
        };
        let res = crate::off_worker::blocking(move || Ok(complete_stream_ok_sync(job))).await;
        self.resume_paused = false;
        self.reset_turn_wal();
        let done = match res {
            Ok(done) => done,
            Err(err) => {
                let key = err.key.as_key().to_owned();
                note_write::<()>("handle_stream_ok", Err(err));
                return RunEvent::StreamCompleted(StreamHopResult {
                    cancelled: is_cancelled,
                    commit_failed_key: Some(key),
                    ..StreamHopResult::default()
                });
            }
        };
        self.apply_stream_ok_metrics(&done);
        if done.committed_id.is_none()
            && let Some(fail_key) = done.commit_fail
        {
            return RunEvent::StreamCompleted(StreamHopResult {
                cancelled: is_cancelled,
                cost_delta: done.cost_delta,
                commit_failed_key: Some(fail_key),
                ..StreamHopResult::default()
            });
        }
        let check_steering = !will_gate
            && !is_cancelled
            && self.queue_post_commit_work(
                state,
                step,
                done.committed_id.as_deref(),
                !pending_tool_calls.is_empty(),
                (effective_paused, abnormal_stop),
            );
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: done.committed_id,
            pending_tool_calls,
            paused_turn: effective_paused,
            cancelled: is_cancelled,
            cost_delta: done.cost_delta,
            incomplete_reason: step_incomplete,
            continuation_plan: None,
            check_steering,
            commit_failed_key: None,
        })
    }

    pub(super) fn reply_commit_ctx(
        &mut self,
        step: Option<&PreparedStep>,
        request_id: &str,
        elapsed_ms: i64,
    ) -> ReplyCommitCtx {
        let fallback_hashes = step.map_or_else(Default::default, |s| {
            (
                s.replay_ctx.system_hash.clone(),
                s.replay_ctx.tools_hash.clone(),
            )
        });
        ReplyCommitCtx {
            storage: Arc::clone(self.storage),
            services: self.services.clone(),
            events_tx: self.events_tx.clone(),
            thread_id: self.thread_id.to_owned(),
            run_id: self.run_id.to_owned(),
            parent_id: self.current_parent_id.clone(),
            provider: self.provider.clone(),
            model: self.model.to_owned(),
            request_id: request_id.to_owned(),
            fallback_hashes,
            elapsed_ms,
            manual_continue_source_id: self.manual_continue_source_id.take(),
        }
    }

    fn apply_stream_ok_metrics(&mut self, done: &StreamOkResult) {
        self.any_cost_known |= done.cost_known;
        if done.ctx_tokens > 0 {
            self.last_ctx_tokens = done.ctx_tokens;
        }
        self.cum_in_tokens = self.cum_in_tokens.saturating_add(done.prompt_tokens);
        self.cum_cached_tokens = self.cum_cached_tokens.saturating_add(done.cached_tokens);
        self.cum_out_tokens = self.cum_out_tokens.saturating_add(done.out_tokens);
    }

    fn stitch_hop_outcome(
        &mut self,
        step: &PreparedStep,
        mut res: providers::StreamOutcome,
    ) -> providers::StreamOutcome {
        let origin = crate::run_commit::fallback_origin(
            self.provider,
            self.model,
            step.replay_ctx.system_hash.clone(),
            step.replay_ctx.tools_hash.clone(),
        );
        res.origin = Some(origin);
        res.store_enabled = step.store_enabled;
        if !res.tool_calls.is_empty() && res.dropped_incomplete_tool_calls && step.store_enabled {
            self.disable_chain_next_step = true;
            res.store_enabled = false;
        }
        res
    }

    fn queue_post_commit_work(
        &mut self,
        state: &RunMachineState,
        step: &PreparedStep,
        committed_id: Option<&str>,
        has_tools: bool,
        (effective_paused, abnormal_stop): (bool, bool),
    ) -> bool {
        if has_tools {
            let ctx = (
                step.tool_catalog.clone(),
                step.estimated_input_tokens,
                step.ctx_window,
            );
            self.pending_tool_ctx = Some(ctx);
        } else if effective_paused {
            if let Some(asst_id) = committed_id {
                asst_id.clone_into(&mut self.current_parent_id);
                self.resume_paused = true;
            }
        } else if state.failed_key.is_none() {
            self.pending_steering = Some(PendingSteering::AfterReply {
                committed_assistant_id: committed_id.map(ToOwned::to_owned),
                goal_offered: crate::goal::tools_wire_has_goal_complete(&step.tools_wire),
                abnormal_stop,
            });
            return true;
        }
        false
    }

    pub(super) async fn emit_diagnostic_logged_async(
        &self,
        key: DiagnosticKey,
        detail_code: Option<String>,
    ) {
        let events_tx = self.events_tx.clone();
        let tid = Some(self.thread_id.to_owned());
        let res = crate::off_worker::off_worker(self.storage, move |st| {
            emit_diag_logged(st, &events_tx, tid, key, detail_code);
            Ok(())
        })
        .await;
        note_write("emit_diagnostic_logged", res);
    }

    pub(super) async fn finalize_from_machine(
        &mut self,
        final_status: RunStatus,
        error_key: Option<String>,
        step_index: u32,
        total_cost: MoneyMicros,
    ) {
        if self.stop_signal.is_suspend_paused() && final_status != RunStatus::Completed {
            return;
        }
        let events_tx = self.events_tx.clone();
        let thread_id = self.thread_id.to_owned();
        let run_id = self.run_id.to_owned();
        let res = crate::off_worker::off_worker(self.storage, move |st| {
            crate::turn_context::finish_run(
                st,
                &events_tx,
                &thread_id,
                &run_id,
                final_status,
                error_key,
                step_index,
                total_cost,
            );
            Ok(())
        })
        .await;
        note_write("finish_run", res);
    }

    pub(super) async fn resolve_tool_steer(&mut self, state: &RunMachineState) -> RunEvent {
        let mut step_idx = state.step_index;
        let next_step = state.step_index.saturating_add(1);
        let total_cost = state.total_cost;
        let events_tx = self.events_tx.clone();
        let thread_id = self.thread_id.to_owned();
        let run_id = self.run_id.to_owned();
        let parent_id = self.current_parent_id.clone();
        let res = crate::off_worker::off_worker(self.storage, move |st| {
            let turn = crate::turn_context::RunTurn {
                storage: st,
                events_tx: &events_tx,
                thread_id: &thread_id,
                run_id: &run_id,
                total_cost,
            };
            let lane = Some(bistre_protocol::SteeringLane::Steer);
            if let Some(next) = turn.take_steering_in_lane(&parent_id, &mut step_idx, lane) {
                return Ok(Some(next));
            }
            let update_res = crate::engine::run_machine::transitions::record_step_advance_metadata(
                st, &run_id, next_step, total_cost,
            );
            note_write("agent_run_update", update_res);
            Ok(None)
        })
        .await;
        match note_write("resolve_tool_steer", res) {
            Some(Some(next)) => self.apply_steering_event(next, next_step),
            _ => RunEvent::steering(true, false, None),
        }
    }

    pub(super) fn apply_steering_event(
        &mut self,
        next: crate::turn_context::Steering,
        next_step_index: u32,
    ) -> RunEvent {
        use crate::turn_context::Steering as S;
        match next {
            S::Continue {
                parent_id,
                stream_node_id,
            } => {
                self.reset_turn_wal();
                self.current_parent_id = parent_id;
                self.current_stream_node_id = stream_node_id;
                self.last_ui_step_index = next_step_index;
                RunEvent::steering(true, false, None)
            }
            S::Done => RunEvent::steering(false, false, None),
            S::Failed(key) => RunEvent::steering(false, false, key),
        }
    }
}

fn classify_finish_flags(
    combined: &providers::StreamOutcome,
    step_incomplete: Option<IncompleteReason>,
) -> (bool, bool) {
    if step_incomplete.is_some() {
        return (false, true);
    }
    match combined.finish {
        Some(crate::finish::FinishKind::Refusal) => (false, true),
        Some(crate::finish::FinishKind::PauseTurn) => (true, false),
        _ => (false, false),
    }
}

fn emit_finish_diagnostics_sync(
    commit: &ReplyCommitCtx,
    combined: &providers::StreamOutcome,
    step_incomplete: Option<IncompleteReason>,
) {
    let tid = Some(commit.thread_id.clone());
    if let Some(reason) = step_incomplete {
        emit_diag_logged(
            &commit.storage,
            &commit.events_tx,
            tid,
            reason.diagnostic_key(),
            reason.detail_code().map(ToOwned::to_owned),
        );
    } else if matches!(combined.finish, Some(crate::finish::FinishKind::Refusal)) {
        emit_diag_logged(
            &commit.storage,
            &commit.events_tx,
            tid,
            DiagnosticKey::ProviderReplyRefused,
            None,
        );
    }
}

fn complete_stream_ok_sync(mut job: StreamOkJob) -> StreamOkResult {
    drop(job.surcharge_reservation.take());
    crate::turn_context::finalize_step_metrics(
        &job.commit.storage,
        &job.commit.services,
        &job.commit.events_tx,
        &job.commit.provider,
        &job.commit.model,
        &job.commit.run_id,
        job.is_local,
        job.estimated_input_tokens,
        &mut job.combined,
    );
    let snap = job.commit.services.pricing.snapshot();
    let rates = job.prov_adv.resolve_rates(
        &job.commit.model,
        snap.lookup(&job.scope, &job.commit.model),
    );
    let cost = providers::estimate_cost_micros(&job.commit.provider, rates, &job.combined.usage);
    job.combined.usage.estimated_cost_micros = cost.unwrap_or(MoneyMicros::ZERO);
    let u = &job.combined.usage;
    let prompt_tokens = total_prompt_tokens_for_dialect(job.commit.provider.dialect, u);
    let ctx_tokens = if u.initial_input_tokens > 0 {
        u.initial_input_tokens
            .saturating_add(u.output_tokens)
            .saturating_add(u.reasoning_tokens)
    } else {
        prompt_tokens
    };
    let cached_tokens = u.cached_input_tokens;
    let out_tokens = u.output_tokens;
    let cost_delta = u.estimated_cost_micros;
    let pending_wallet = build_step_spend_settlement_sync(
        &job.commit,
        job.step_rec_id,
        job.reservation.take(),
        &job.combined,
    );
    emit_finish_diagnostics_sync(&job.commit, &job.combined, job.step_incomplete);
    let (committed_id, commit_fail) = commit_reply_if_nonempty_sync(
        &job.commit,
        cost.is_some(),
        &mut job.combined,
        job.strip_unexecuted_tools,
        pending_wallet,
    );
    StreamOkResult {
        cost_known: cost.is_some(),
        cost_delta,
        prompt_tokens,
        cached_tokens,
        out_tokens,
        ctx_tokens,
        committed_id,
        commit_fail,
    }
}

fn build_step_spend_settlement_sync(
    commit: &ReplyCommitCtx,
    step_rec_id: Option<String>,
    reservation: Option<SpendReservation>,
    res: &providers::StreamOutcome,
) -> Option<crate::run_commit::PendingWalletSettlement> {
    let (status, settle_status) = if res.is_cancelled() {
        (
            bistre_protocol::RunStepStatus::Cancelled,
            bistre_protocol::WalletLedgerStatus::Cancelled,
        )
    } else {
        (
            bistre_protocol::RunStepStatus::Completed,
            bistre_protocol::WalletLedgerStatus::Settled,
        )
    };
    if let Some(id) = step_rec_id {
        let (i, o) = (res.usage.input_tokens, res.usage.output_tokens);
        let out = format!("{{\"input_tokens\":{i},\"output_tokens\":{o}}}");
        let r = commit
            .storage
            .complete_run_step(id, status, out, commit.elapsed_ms);
        note_write("run_step_complete", r);
    }
    let u = &res.usage;
    let billed = (u.input_tokens
        | u.output_tokens
        | u.reasoning_tokens
        | u.cached_input_tokens
        | u.cache_creation_input_tokens
        | u.cache_creation_1h_input_tokens
        | u.output_image_tokens
        | u.output_audio_tokens
        | u.web_searches
        | u.code_sessions)
        > 0;
    let billable = billed
        || res.dispatched
        || !res.full_text.trim().is_empty()
        || !res.thinking_text.trim().is_empty()
        || !res.tool_calls.is_empty()
        || !res.media.is_empty();
    billable.then(|| crate::run_commit::PendingWalletSettlement {
        reservation,
        request_id: commit.request_id.clone(),
        usage: res.usage,
        settle_status,
    })
}

pub(super) fn commit_reply_if_nonempty_sync(
    commit: &ReplyCommitCtx,
    cost_known: bool,
    combined: &mut providers::StreamOutcome,
    strip_unexecuted_tools: bool,
    pending_wallet: Option<crate::run_commit::PendingWalletSettlement>,
) -> (Option<String>, Option<String>) {
    if combined.full_text.trim().is_empty()
        && combined.thinking_text.trim().is_empty()
        && combined.tool_calls.is_empty()
        && combined.media.is_empty()
    {
        if let Some(w) = pending_wallet {
            w.settle(
                &commit.storage,
                &commit.events_tx,
                &commit.thread_id,
                &commit.provider.id,
                &commit.model,
            );
        }
        return (None, None);
    }
    let origin = combined.origin.clone().unwrap_or_else(|| {
        crate::run_commit::fallback_origin(
            &commit.provider,
            &commit.model,
            commit.fallback_hashes.0.clone(),
            commit.fallback_hashes.1.clone(),
        )
    });
    let store_enabled = combined.store_enabled;
    let mut commit_fail = None;
    let committed = crate::run_commit::commit_assistant_reply(
        &crate::run_commit::AssistantCommitArgs {
            storage: &commit.storage,
            services: &commit.services,
            events_tx: &commit.events_tx,
            thread_id: &commit.thread_id,
            run_id: &commit.run_id,
            parent_id: &commit.parent_id,
            provider: &commit.provider,
            model: &commit.model,
            request_id: &commit.request_id,
            origin,
            store_enabled,
            elapsed_ms: commit.elapsed_ms,
            cost_known,
            manual_continue_source_id: commit.manual_continue_source_id.as_deref(),
            strip_unexecuted_tools,
        },
        combined,
        pending_wallet,
        &mut commit_fail,
    );
    (committed, commit_fail)
}
