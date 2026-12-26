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

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, MoneyMicros, NodeRole, ProviderDialect,
    ProviderProfile, RunStepKind, SpendPurpose, StoredAttachment, ToolRiskTier,
};
use bistre_storage::StorageHandle;
use serde_json::json;
use tokio::sync::broadcast;

use super::media_gen_dispatch::{build_request, generate};
use crate::credentials::{KeyRing, resolve_base_url};
use crate::engine_runs::StreamServices;
use crate::events::{emit_logged, note_write};
use crate::media_wire::{GeneratedMedia, MediaPick, extension_for};
use crate::registry::{Modality, ModelRates};

/// Longest one image, speech, or status request may take.
pub(super) const MEDIA_REQUEST_TIMEOUT: Duration = Duration::from_mins(5);

/// Which media API answers a model that writes no text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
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
    pub(crate) events_tx: &'a broadcast::Sender<EngineEvent>,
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

/// Runs one media turn to its end and returns whether it was stopped.
pub(crate) async fn run(
    turn: &MediaTurn<'_>,
    route: MediaRoute,
) -> (bool, Option<String>, MoneyMicros) {
    let step = note_write(
        "run_step_record",
        turn.storage.record_run_step(
            turn.run_id.to_owned(),
            0,
            RunStepKind::LlmCall,
            turn.model.to_owned(),
            ToolRiskTier::Tier0ReadOnly,
            format!("{}:media:0", turn.run_id),
            "running".to_owned(),
            json!({ "model": turn.model, "provider": turn.provider.id, "route": format!("{route:?}") })
                .to_string(),
            "{}".to_owned(),
            0,
            None,
        ),
    );
    let started = std::time::Instant::now();
    let outcome = produce(turn, route).await;
    if route == MediaRoute::Video {
        note_video_job_end(turn, &outcome);
    }
    let (status, cancelled, failed, cost) = match outcome {
        Ok(Produced::Done(cost)) => ("completed", false, None, cost),
        Ok(Produced::Stopped(cost)) => ("cancelled", true, None, cost),
        Err((err, cost)) => {
            crate::events::emit_diag(turn.events_tx, err.key, err.detail_code.clone());
            ("failed", false, Some(err.key.as_key().to_owned()), cost)
        }
    };
    if let Some(st) = step {
        note_write(
            "run_step_complete",
            turn.storage.complete_run_step(
                st.id,
                status.to_owned(),
                "{}".to_owned(),
                i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
            ),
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
fn note_video_job_end(turn: &MediaTurn<'_>, outcome: &Result<Produced, Failure>) {
    let resolved = match outcome {
        Ok(Produced::Done(_)) => true,
        Ok(Produced::Stopped(_)) => false,
        Err((err, _)) => err
            .detail_code
            .as_deref()
            .is_some_and(|d| d.starts_with("media_job_failed")),
    };
    let noted = if resolved {
        crate::media_jobs::forget(turn.storage, turn.parent_id)
    } else {
        crate::media_jobs::mark_booked(turn.storage, turn.parent_id)
    };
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

fn settle_reservation(
    reservation: &mut Option<crate::wallet::SpendReservation>,
    run_id: &str,
    cost: MoneyMicros,
    status: &str,
) {
    if let Some(r) = reservation.take()
        && let Err(err) = r.settle_for_request(
            Some(format!("{run_id}:media:0")),
            cost,
            0,
            0,
            status.to_owned(),
        )
    {
        tracing::error!(key = err.key.as_key(), "wallet spend record failed");
    }
}

async fn produce(turn: &MediaTurn<'_>, route: MediaRoute) -> Result<Produced, Failure> {
    let request = build_request(turn)
        .await
        .map_err(|e| (e, MoneyMicros::ZERO))?;
    let estimate = estimate_cost(turn, route, &request);
    // A kept job was booked when it was cut off: fetching it reserves nothing more.
    let resumed = if route == MediaRoute::Video {
        crate::media_jobs::resumable(
            turn.storage,
            turn.parent_id,
            &turn.provider.id,
            turn.model,
            crate::turn_context::utc_now_unix_ms(),
        )
        .map_err(|e| (e, MoneyMicros::ZERO))?
    } else {
        None
    };
    let mut reservation = match resumed {
        Some(_) => None,
        None => reserve(turn, estimate).map_err(|e| (e, MoneyMicros::ZERO))?,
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
                settle_reservation(&mut reservation, turn.run_id, sent_cost, "cancelled");
            }
            Ok(Produced::Stopped(sent_cost))
        }
        Some(Err(err)) => {
            if was_sent {
                settle_reservation(&mut reservation, turn.run_id, sent_cost, "unconfirmed");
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
                        "settled"
                    } else {
                        "estimated"
                    };
                    settle_reservation(&mut reservation, turn.run_id, cost, status);
                    Ok(Produced::Done(cost))
                }
                Err(err) => {
                    settle_reservation(&mut reservation, turn.run_id, cost, "unconfirmed");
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

fn reserve(
    turn: &MediaTurn<'_>,
    estimate: Option<MoneyMicros>,
) -> BistreResult<Option<crate::wallet::SpendReservation>> {
    if crate::net::is_loopback_url(&turn.provider.base_url) {
        return Ok(None);
    }
    let estimate = estimate.or_else(|| {
        crate::turn_context::unpriced_allowed(turn.services, turn.thread_id)
            .then_some(MoneyMicros::ZERO)
    });
    crate::wallet::SpendReservation::reserve_capped(
        turn.storage,
        Some(turn.thread_id),
        turn.provider.id.clone(),
        turn.model.to_owned(),
        estimate,
        SpendPurpose::Chat,
    )
    .map(Some)
}

fn store_generated_tracked(
    data_dir: &Path,
    media: Vec<GeneratedMedia>,
) -> BistreResult<(Vec<StoredAttachment>, Vec<PathBuf>)> {
    let mut stored = Vec::with_capacity(media.len());
    let mut created_paths = Vec::new();
    for m in media {
        let blake3_hex = blake3::hash(&m.bytes).to_hex().to_string();
        let name = format!(
            "{}.{}",
            blake3_hex.get(..12).unwrap_or_default(),
            extension_for(&m.mime_type)
        );
        match crate::attachments::store_attachment_bytes_hashed(
            data_dir,
            name,
            m.mime_type,
            &m.bytes,
            blake3_hex,
        ) {
            Ok(blob) => {
                if let Some(path) = blob.created_path {
                    created_paths.push(path);
                }
                stored.push(blob.attachment);
            }
            Err(err) => {
                for path in created_paths {
                    crate::forensic_cleanup::remove_file_if_present(&path, "media_gen_orphan");
                }
                return Err(err);
            }
        }
    }
    Ok((stored, created_paths))
}

/// Stores generated files as attachments named by their content hash.
pub(crate) fn store_generated(
    data_dir: &Path,
    media: Vec<GeneratedMedia>,
) -> BistreResult<Vec<StoredAttachment>> {
    store_generated_tracked(data_dir, media).map(|(atts, _)| atts)
}

async fn cleanup_created_blobs(paths: Vec<PathBuf>) {
    if paths.is_empty() {
        return;
    }
    if let Err(err) = crate::off_worker::blocking(move || {
        for path in paths {
            crate::forensic_cleanup::remove_file_if_present(&path, "media_gen_orphan");
        }
        Ok(())
    })
    .await
    {
        tracing::warn!(key = err.key.as_key(), "media orphan cleanup task failed");
    }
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
    if let Err(err) = commit_reply(turn, &stored, cost, cost_known) {
        cleanup_created_blobs(created_paths).await;
        return Err(err);
    }
    Ok(())
}

fn commit_reply(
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
    let meta = json!({ "provider_id": turn.provider.id, "provider_name": turn.provider.name, "icon_slug": turn.provider.icon_slug, "model_id": turn.model, "cost_micros": cost.as_micros(), "cost_known": cost_known, "request_id": req_id, "run_id": turn.run_id, "origin": origin, "attachments": attachments });
    let node = turn.storage.append_node(
        turn.thread_id.to_owned(),
        Some(turn.parent_id.to_owned()),
        NodeRole::Assistant,
        String::new(),
        Some(meta.to_string()),
    )?;
    emit_logged(
        turn.storage,
        turn.events_tx,
        Some(turn.thread_id.to_owned()),
        EngineEvent::NodeCommitted { node },
    );
    Ok(())
}

#[cfg(test)]
#[path = "media_gen_tests.rs"]
mod tests;
