//! Media-only models (ADR-0019, Spec 02 §7): a model the catalog says writes no text
//! answers a chat turn through its image, speech, or video API, and the files land on the
//! assistant reply as attachments.
//!
//! - The prompt is the latest user message; its images (or, when it has none, the images of
//!   the latest reply) go along when the catalog says the model reads images.
//! - Wallet Shield: the reservation is the catalog's price for one image, the text read
//!   aloud, or the longest video at the dearest per-second rate. An unpriced model follows
//!   the chat rule (blocked under a cap unless allowed once). Once a request is sent, a
//!   failure or a stop books the reservation: the provider may bill a job it accepted.
//! - A URL on the provider's own host is fetched with its key; any other URL goes through
//!   `PublicWebTransport` with no credentials.
//! - A video job is kept until it is fetched or the provider fails it (`media_jobs`): after a
//!   stop or a restart, Try again on the same message fetches that job, unbilled again.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, MoneyMicros, NodeRole, ProviderDialect,
    ProviderProfile, RunStepKind, SpendPurpose, StoredAttachment, ToolRiskTier,
};
use bistre_storage::StorageHandle;
use serde::Serialize;
use tokio::sync::broadcast;

use super::media_gen_dispatch::{build_request, generate};
pub(crate) use super::media_gen_http::store_generated;
use super::media_gen_http::{cleanup_created_blobs, store_generated_tracked};
use crate::credentials::{KeyRing, resolve_base_url};
use crate::engine_runs::StreamServices;
use crate::events::{emit_logged, note_write};
use crate::media_wire::{GeneratedMedia, MediaPick};
use crate::registry::{Modality, ModelRates};

/// Longest one image, speech, or status request may take.
pub(super) const MEDIA_REQUEST_TIMEOUT: Duration = Duration::from_mins(5);

/// Which media API answers a model that writes no text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub(crate) enum MediaRoute {
    Image,
    Video,
    Speech,
}

impl MediaRoute {
    /// By what the model writes: video, else image, else audio. Gemini image models answer
    /// in chat (`generateContent` image parts), and Anthropic writes no media.
    pub(crate) fn of(dialect: ProviderDialect, rates: Option<&ModelRates>) -> Option<Self> {
        let out = rates?.output_modalities?;
        if out.contains(Modality::Text) || dialect == ProviderDialect::Anthropic {
            return None;
        }
        if out.contains(Modality::Video) {
            Some(Self::Video)
        } else if out.contains(Modality::Image) {
            (dialect != ProviderDialect::GoogleGemini).then_some(Self::Image)
        } else if out.contains(Modality::Audio) {
            Some(Self::Speech)
        } else {
            None
        }
    }
}

/// `OpenAI`'s Responses API writes no audio: a model that speaks is sent to Chat Completions
/// on the same host.
pub(crate) fn chat_wire_for(
    provider: ProviderProfile,
    rates: Option<&ModelRates>,
) -> ProviderProfile {
    let speaks = rates
        .and_then(|r| r.output_modalities)
        .is_some_and(|m| m.contains(Modality::Audio));
    if speaks && provider.dialect == ProviderDialect::OpenAi {
        let base_url = resolve_base_url(provider.dialect, &provider.base_url);
        return ProviderProfile {
            dialect: ProviderDialect::CustomOpenAi,
            base_url,
            ..provider
        };
    }
    provider
}

/// One media turn's fixed inputs.
pub(crate) struct MediaTurn<'a> {
    pub(crate) storage: &'a Arc<StorageHandle>,
    pub(crate) services: &'a StreamServices,
    pub(crate) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    pub(crate) cancel_flag: &'a Arc<crate::providers::AtomicStopSignal>,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) parent_id: &'a str,
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) keys: &'a KeyRing,
    pub(crate) model: &'a str,
    pub(crate) rates: ModelRates,
}

pub(super) struct Request {
    pub(super) prompt: String,
    /// The media settings this model offers.
    pub(super) pick: MediaPick,
    /// Input images as `(mime, bytes)`.
    pub(super) images: Vec<GeneratedMedia>,
}

#[derive(Serialize)]
struct MediaStepInput<'a> {
    model: &'a str,
    provider: &'a str,
    route: MediaRoute,
}

#[derive(Serialize)]
struct MediaReplyMeta<'a> {
    provider_id: &'a str,
    provider_name: &'a str,
    icon_slug: &'a str,
    model_id: &'a str,
    cost_micros: i64,
    cost_known: bool,
    request_id: &'a str,
    run_id: &'a str,
    origin: &'a crate::replay_policy::TurnOriginMeta,
    attachments: &'a [StoredAttachment],
}

/// Runs one media turn to its end and returns whether it was stopped.
pub(crate) async fn run(
    turn: &MediaTurn<'_>,
    route: MediaRoute,
) -> (bool, Option<String>, MoneyMicros) {
    let run_id = turn.run_id.to_owned();
    let model = turn.model.to_owned();
    let req_id = format!("{}:media:0", turn.run_id);
    let step_input = match serde_json::to_string(&MediaStepInput {
        model: turn.model,
        provider: &turn.provider.id,
        route,
    }) {
        Ok(json) => json,
        Err(err) => {
            tracing::warn!(%err, "media step input serialization failed");
            "{}".to_owned()
        }
    };
    let step = note_write(
        "run_step_record",
        crate::off_worker::off_worker(turn.storage, move |store| {
            store.record_run_step(
                run_id,
                0,
                RunStepKind::LlmCall,
                model,
                ToolRiskTier::Tier0ReadOnly,
                req_id,
                bistre_protocol::RunStepStatus::Running,
                step_input,
                "{}".to_owned(),
                0,
                None,
            )
        })
        .await,
    );
    let started = std::time::Instant::now();
    let outcome = produce(turn, route).await;
    if route == MediaRoute::Video {
        note_video_job_end(turn, &outcome).await;
    }
    let (status, cancelled, failed, cost) = match outcome {
        Ok(Produced::Done(cost)) => (bistre_protocol::RunStepStatus::Completed, false, None, cost),
        Ok(Produced::Stopped(cost)) => {
            (bistre_protocol::RunStepStatus::Cancelled, true, None, cost)
        }
        Err((err, cost)) => {
            crate::events::emit_diag(turn.events_tx, err.key, err.detail_code.clone());
            (
                bistre_protocol::RunStepStatus::Failed,
                false,
                Some(err.key.as_key().to_owned()),
                cost,
            )
        }
    };
    if let Some(st) = step {
        let step_id = st.id;
        let elapsed_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
        note_write(
            "run_step_complete",
            crate::off_worker::off_worker(turn.storage, move |store| {
                store.complete_run_step(step_id, status, "{}".to_owned(), elapsed_ms)
            })
            .await,
        );
    }
    (cancelled, failed, cost)
}

enum Produced {
    Done(MoneyMicros),
    Stopped(MoneyMicros),
}

type Failure = (BistreError, MoneyMicros);

/// A fetched job, or one the provider failed, is dropped; a stopped or broken one is kept
/// as booked, since its cost was just settled, for Try again to fetch.
async fn note_video_job_end(turn: &MediaTurn<'_>, outcome: &Result<Produced, Failure>) {
    let resolved = match outcome {
        Ok(Produced::Done(_)) => true,
        Ok(Produced::Stopped(_)) => false,
        Err((err, _)) => err
            .detail_code
            .as_deref()
            .is_some_and(|d| d.starts_with("media_job_failed")),
    };
    let parent_id = turn.parent_id.to_owned();
    let noted = crate::off_worker::off_worker(turn.storage, move |store| {
        if resolved {
            crate::media_jobs::forget(store, &parent_id)
        } else {
            crate::media_jobs::mark_booked(store, &parent_id)
        }
    })
    .await;
    note_write("video_job_record", noted);
}

fn estimate_cost(
    turn: &MediaTurn<'_>,
    route: MediaRoute,
    request: &Request,
) -> Option<MoneyMicros> {
    match route {
        MediaRoute::Image => turn.rates.image_cost(request.pick.image_count()),
        MediaRoute::Video => turn.rates.video_cost_for(request.pick.video.duration_s),
        MediaRoute::Speech => turn
            .rates
            .speech_cost(u64::try_from(request.prompt.chars().count()).unwrap_or(u64::MAX)),
    }
}

async fn settle_reservation(
    reservation: &mut Option<crate::wallet::SpendReservation>,
    run_id: &str,
    cost: MoneyMicros,
    status: bistre_protocol::WalletLedgerStatus,
) {
    let Some(r) = reservation.take() else {
        return;
    };
    let req_id = format!("{run_id}:media:0");
    if let Err(err) =
        crate::off_worker::blocking(move || r.settle_for_request(Some(req_id), cost, 0, 0, status))
            .await
    {
        tracing::error!(key = err.key.as_key(), "wallet spend record failed");
    }
}

async fn release_reservation(reservation: &mut Option<crate::wallet::SpendReservation>) {
    let Some(r) = reservation.take() else {
        return;
    };
    if let Err(err) = crate::off_worker::blocking(move || {
        drop(r);
        Ok(())
    })
    .await
    {
        tracing::error!(
            key = err.key.as_key(),
            "wallet reservation release task failed"
        );
    }
}

async fn load_resumable_video_job(
    turn: &MediaTurn<'_>,
    route: MediaRoute,
) -> BistreResult<Option<crate::media_jobs::VideoJob>> {
    if route != MediaRoute::Video {
        return Ok(None);
    }
    let parent_id = turn.parent_id.to_owned();
    let provider_id = turn.provider.id.clone();
    let model = turn.model.to_owned();
    let now_ms = crate::turn_context::utc_now_unix_ms();
    crate::off_worker::off_worker(turn.storage, move |store| {
        crate::media_jobs::resumable(store, &parent_id, &provider_id, &model, now_ms)
    })
    .await
}

async fn produce(turn: &MediaTurn<'_>, route: MediaRoute) -> Result<Produced, Failure> {
    if turn.cancel_flag.is_stopped() {
        return Ok(Produced::Stopped(MoneyMicros::ZERO));
    }
    let request = build_request(turn)
        .await
        .map_err(|e| (e, MoneyMicros::ZERO))?;
    let estimate = estimate_cost(turn, route, &request);
    // A kept job was booked when it was cut off: fetching it reserves nothing more.
    let resumed = load_resumable_video_job(turn, route)
        .await
        .map_err(|e| (e, MoneyMicros::ZERO))?;
    let mut reservation = match resumed {
        Some(_) => None,
        None => reserve(turn, estimate)
            .await
            .map_err(|e| (e, MoneyMicros::ZERO))?,
    };
    let booked = resumed.as_ref().map_or_else(
        || estimate.unwrap_or(MoneyMicros::ZERO),
        |j| MoneyMicros::from_micros(j.booked_micros),
    );
    let sent = AtomicBool::new(resumed.is_some());
    let work = generate(turn, route, &request, &sent, resumed.as_ref());
    let result = tokio::select! {
        r = work => Some(r),
        () = crate::providers::until_cancelled(turn.cancel_flag) => None,
    };
    let was_sent = sent.load(Ordering::SeqCst);
    let sent_cost = if was_sent { booked } else { MoneyMicros::ZERO };
    match result {
        None => {
            if was_sent {
                settle_reservation(
                    &mut reservation,
                    turn.run_id,
                    sent_cost,
                    bistre_protocol::WalletLedgerStatus::Cancelled,
                )
                .await;
            } else {
                release_reservation(&mut reservation).await;
            }
            Ok(Produced::Stopped(sent_cost))
        }
        Some(Err(err)) => {
            if was_sent {
                settle_reservation(
                    &mut reservation,
                    turn.run_id,
                    sent_cost,
                    bistre_protocol::WalletLedgerStatus::Unconfirmed,
                )
                .await;
            } else {
                release_reservation(&mut reservation).await;
            }
            Err((err, sent_cost))
        }
        Some(Ok((media, reported))) => {
            let reported = reported.filter(|_| resumed.is_none());
            let cost = reported.unwrap_or(booked);
            let cost_known = estimate.is_some() || reported.is_some();
            match persist_and_commit_reply(turn, media, cost, cost_known).await {
                Ok(()) => {
                    let status = if reported.is_some() {
                        bistre_protocol::WalletLedgerStatus::Settled
                    } else {
                        bistre_protocol::WalletLedgerStatus::Estimated
                    };
                    settle_reservation(&mut reservation, turn.run_id, cost, status).await;
                    Ok(Produced::Done(cost))
                }
                Err(err) => {
                    settle_reservation(
                        &mut reservation,
                        turn.run_id,
                        cost,
                        bistre_protocol::WalletLedgerStatus::Unconfirmed,
                    )
                    .await;
                    Err((err, cost))
                }
            }
        }
    }
}

/// Where the media settings are kept: one choice for every chat, like the thinking level.
pub(crate) const MEDIA_OPTIONS_KEY: &str = "settings.media_options";

/// The media settings as saved; a malformed value reads as none (provider defaults) and is
/// logged.
pub(crate) fn load_media_pick(storage: &StorageHandle) -> MediaPick {
    match storage.get_kv_meta(MEDIA_OPTIONS_KEY) {
        Ok(Some(raw)) => serde_json::from_str(&raw).unwrap_or_else(|err| {
            tracing::warn!(%err, "media settings unreadable; provider defaults used");
            MediaPick::default()
        }),
        Ok(None) => MediaPick::default(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "media settings lookup failed");
            MediaPick::default()
        }
    }
}

async fn reserve(
    turn: &MediaTurn<'_>,
    estimate: Option<MoneyMicros>,
) -> BistreResult<Option<crate::wallet::SpendReservation>> {
    if bistre_platform::net::is_loopback_url(&turn.provider.base_url) {
        return Ok(None);
    }
    let estimate = estimate.or_else(|| turn.services.unpriced_allowed.then_some(MoneyMicros::ZERO));
    let storage = Arc::clone(turn.storage);
    let thread_id = turn.thread_id.to_owned();
    let provider_id = turn.provider.id.clone();
    let model = turn.model.to_owned();
    crate::off_worker::blocking(move || {
        crate::wallet::SpendReservation::reserve_capped(
            &storage,
            Some(&thread_id),
            provider_id,
            model,
            estimate,
            SpendPurpose::Chat,
        )
        .map(Some)
    })
    .await
}

async fn persist_and_commit_reply(
    turn: &MediaTurn<'_>,
    media: Vec<GeneratedMedia>,
    cost: MoneyMicros,
    cost_known: bool,
) -> BistreResult<()> {
    let data_dir = turn.services.data_dir.clone();
    let (stored, created_paths) =
        crate::off_worker::blocking(move || store_generated_tracked(&data_dir, media)).await?;
    if let Err(err) = commit_reply(turn, &stored, cost, cost_known).await {
        cleanup_created_blobs(created_paths).await;
        return Err(err);
    }
    Ok(())
}

async fn commit_reply(
    turn: &MediaTurn<'_>,
    attachments: &[StoredAttachment],
    cost: MoneyMicros,
    cost_known: bool,
) -> BistreResult<()> {
    let origin = crate::replay_policy::TurnOriginMeta {
        dialect: turn.provider.dialect,
        provider_id: turn.provider.id.clone(),
        model_id: turn.model.to_owned(),
        system_hash: String::new(),
        tools_hash: String::new(),
    };
    let req_id = format!("{}:media:0", turn.run_id);
    let meta_json = serde_json::to_string(&MediaReplyMeta {
        provider_id: &turn.provider.id,
        provider_name: &turn.provider.name,
        icon_slug: &turn.provider.icon_slug,
        model_id: turn.model,
        cost_micros: cost.as_micros(),
        cost_known,
        request_id: &req_id,
        run_id: turn.run_id,
        origin: &origin,
        attachments,
    })
    .map_err(|_| crate::tool_spill::err_internal("media_reply_meta_encode"))?;
    let thread_id = turn.thread_id.to_owned();
    let parent_id = turn.parent_id.to_owned();
    let events_tx = turn.events_tx.clone();
    crate::off_worker::off_worker(turn.storage, move |store| {
        let node = store.append_node(
            thread_id.clone(),
            Some(parent_id),
            NodeRole::Assistant,
            String::new(),
            Some(meta_json),
        )?;
        emit_logged(
            store,
            &events_tx,
            Some(thread_id),
            EngineEvent::NodeCommitted { node },
        );
        Ok(())
    })
    .await
}

#[cfg(test)]
#[path = "media_gen_tests.rs"]
mod tests;
