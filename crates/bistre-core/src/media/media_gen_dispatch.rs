//! Provider request dispatch and video job submit/poll for media-only turns.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, NodeRole, ProviderDialect,
    StoredAttachment,
};

use super::media_gen::{MEDIA_REQUEST_TIMEOUT, MediaRoute, MediaTurn, Request, load_media_pick};
use super::media_gen_http::{
    download_all, fail, is_official_openai_base, send_get_json, send_json, send_multipart,
};
use crate::credentials::resolve_base_url;
use crate::media_wire::{
    GeminiInteractionReply, GeneratedMedia, ImageApi, ImageReply, JobState, MediaRef, PickWire,
    VideoApi, VideoJobReply, openrouter_media_privacy,
};
use crate::registry::Modality;

/// How often a running video job is asked for its state.
#[cfg(not(test))]
const VIDEO_POLL_INTERVAL: Duration = Duration::from_secs(5);
/// Fast video job poll cadence under unit tests against local `MockServer`.
#[cfg(test)]
const VIDEO_POLL_INTERVAL: Duration = Duration::from_millis(10);
/// Longest a video job may run before the turn gives up on it.
const VIDEO_JOB_DEADLINE: Duration = Duration::from_mins(30);

pub(super) type Generated = (Vec<GeneratedMedia>, Option<MoneyMicros>);

fn image_attachments(node: &bistre_protocol::NodeRecord) -> Vec<StoredAttachment> {
    crate::attachments::parse_node_attachments(node.provider_meta_json.as_deref())
        .into_iter()
        .filter(|a| a.mime_type.starts_with("image/"))
        .collect()
}

async fn read_image_attachments(
    data_dir: &Path,
    atts: Vec<StoredAttachment>,
) -> BistreResult<Vec<GeneratedMedia>> {
    if atts.is_empty() {
        return Ok(Vec::new());
    }
    let data_dir = data_dir.to_path_buf();
    crate::off_worker::blocking(move || {
        Ok(atts
            .into_iter()
            .filter_map(|a| {
                let bytes = crate::attachments::read_attachment_bytes(
                    &data_dir,
                    &a,
                    crate::attachments::MAX_INLINE_BYTES,
                )?;
                Some(GeneratedMedia {
                    mime_type: a.mime_type,
                    bytes,
                })
            })
            .collect())
    })
    .await
}

/// The latest user message and its images (else the latest reply's images, so "make it
/// bluer" edits the last picture).
pub(super) async fn build_request(turn: &MediaTurn<'_>) -> BistreResult<Request> {
    let thread_id = turn.thread_id.to_owned();
    let parent_id = turn.parent_id.to_owned();
    let (branch, pick) = crate::off_worker::off_worker(turn.storage, move |store| {
        let branch = store.list_branch(&thread_id, &parent_id)?;
        let pick = load_media_pick(store);
        Ok((branch, pick))
    })
    .await?;
    let user = branch
        .iter()
        .rev()
        .find(|n| n.role == NodeRole::User)
        .ok_or_else(|| fail(DiagnosticKey::InvalidInput, "media_prompt_missing"))?;
    let prompt = user.content.trim().to_owned();
    let reads_images = turn
        .rates
        .input_modalities
        .is_some_and(|m| m.contains(Modality::Image));
    let mut images = Vec::new();
    if reads_images {
        let user_atts = image_attachments(user);
        images = read_image_attachments(&turn.services.data_dir, user_atts).await?;
        if images.is_empty()
            && let Some(reply) = branch.iter().rev().find(|n| n.role == NodeRole::Assistant)
        {
            let reply_atts = image_attachments(reply);
            images = read_image_attachments(&turn.services.data_dir, reply_atts).await?;
        }
    }
    if prompt.is_empty() && images.is_empty() {
        return Err(fail(DiagnosticKey::InvalidInput, "media_prompt_empty"));
    }
    Ok(Request {
        prompt,
        pick,
        images,
    })
}

fn data_url(media: &GeneratedMedia) -> String {
    use base64::Engine as _;
    format!(
        "data:{};base64,{}",
        media.mime_type,
        base64::engine::general_purpose::STANDARD.encode(&media.bytes)
    )
}

fn req_err(detail: impl Into<String>) -> BistreError {
    fail(DiagnosticKey::ProviderRequestFailed, detail)
}

#[inline(never)]
pub(super) async fn generate(
    turn: &MediaTurn<'_>,
    route: MediaRoute,
    request: &Request,
    sent: &AtomicBool,
    resumed: Option<&crate::media_jobs::VideoJob>,
) -> BistreResult<Generated> {
    let base = resolve_base_url(turn.provider.dialect, &turn.provider.base_url);
    let openrouter = bistre_protocol::dialect::is_openrouter_base(&base);
    let private_requests = crate::off_worker::off_worker(turn.storage, |store| {
        Ok(crate::privacy_policy::load_private_requests_fail_closed(
            store,
        ))
    })
    .await?;
    select_generate_future(
        turn,
        route,
        &base,
        request,
        openrouter,
        private_requests,
        sent,
        resumed,
    )
    .await
}

#[inline(never)]
fn select_generate_future<'a>(
    turn: &'a MediaTurn<'a>,
    route: MediaRoute,
    base: &'a str,
    request: &'a Request,
    openrouter: bool,
    private_requests: bool,
    sent: &'a AtomicBool,
    resumed: Option<&'a crate::media_jobs::VideoJob>,
) -> crate::BoxFuture<'a, BistreResult<Generated>> {
    match (route, turn.provider.dialect) {
        (MediaRoute::Speech, _) => Box::pin(async move {
            let refs = generate_speech(turn, request, sent).await?;
            Ok((download_all(turn, base, refs).await?, None))
        }),
        (MediaRoute::Video, ProviderDialect::GoogleGemini) => Box::pin(async move {
            let refs = generate_gemini_video(turn, base, request, private_requests, sent).await?;
            Ok((download_all(turn, base, refs).await?, None))
        }),
        (MediaRoute::Video, _) => Box::pin(async move {
            let started = match resumed {
                Some(j) => (j.api, j.job.clone(), JobState::Pending),
                None => {
                    submit_video_job(turn, base, request, openrouter, private_requests, sent)
                        .await?
                }
            };
            await_video_job(turn, base, started).await
        }),
        (MediaRoute::Image, _) => Box::pin(async move {
            let refs =
                generate_image(turn, base, request, openrouter, private_requests, sent).await?;
            Ok((download_all(turn, base, refs).await?, None))
        }),
    }
}

async fn generate_speech(
    turn: &MediaTurn<'_>,
    request: &Request,
    sent: &AtomicBool,
) -> BistreResult<Vec<MediaRef>> {
    let voice = turn
        .services
        .pricing
        .snapshot()
        .voice(turn.model)
        .map(ToOwned::to_owned);
    let provider_id = turn.provider.id.clone();
    let (private_requests, allow_insecure_http, auth_mode, extra_headers) =
        crate::off_worker::off_worker(turn.storage, move |store| {
            let opts = crate::voice::SpeechOptions::for_engine(store, &provider_id, None)?;
            Ok((
                opts.private_requests,
                opts.allow_insecure_http,
                opts.auth_mode,
                opts.extra_headers,
            ))
        })
        .await?;
    let speech_opts = crate::voice::SpeechOptions {
        voice: voice.as_deref(),
        audio: Some(&request.pick.audio),
        require_pcm_wav: false,
        private_requests,
        allow_insecure_http,
        auth_mode,
        extra_headers,
    };
    sent.store(true, Ordering::SeqCst);
    let audio = crate::voice::synthesize_speech_with_privacy(
        &turn.services.http,
        turn.provider,
        turn.keys,
        turn.model,
        &request.prompt,
        &speech_opts,
    )
    .await?;
    Ok(vec![MediaRef::Inline(GeneratedMedia {
        mime_type: crate::mime_sniff::sniff(&audio)
            .unwrap_or("audio/wav")
            .to_owned(),
        bytes: audio,
    })])
}

async fn generate_gemini_video(
    turn: &MediaTurn<'_>,
    base: &str,
    request: &Request,
    private_requests: bool,
    sent: &AtomicBool,
) -> BistreResult<Vec<MediaRef>> {
    let root = ProviderDialect::GoogleGemini.api_root(base);
    let body = crate::media_wire::gemini_video_request(
        turn.model,
        &request.prompt,
        &request.images,
        request.pick.video_wire_fields(PickWire::GeminiVideo),
        private_requests,
    );
    sent.store(true, Ordering::SeqCst);
    let reply: GeminiInteractionReply = send_json(
        turn,
        &format!("{root}/v1beta/interactions"),
        &body,
        VIDEO_JOB_DEADLINE,
    )
    .await?;
    Ok(crate::media_wire::gemini_interaction_media(&reply))
}

async fn generate_image(
    turn: &MediaTurn<'_>,
    base: &str,
    request: &Request,
    openrouter: bool,
    private_requests: bool,
    sent: &AtomicBool,
) -> BistreResult<Vec<MediaRef>> {
    let official_openai = is_official_openai_base(base);
    if official_openai && !request.images.is_empty() {
        let (content_type, raw_body) = crate::media_wire::openai_image_edits_multipart(
            turn.model,
            &request.prompt,
            &request.images,
            &request.pick.image,
        );
        sent.store(true, Ordering::SeqCst);
        let reply: ImageReply = send_multipart(
            turn,
            &format!("{base}/images/edits"),
            &content_type,
            raw_body,
            MEDIA_REQUEST_TIMEOUT,
        )
        .await?;
        return Ok(crate::media_wire::image_reply_media(&reply));
    }
    let api = if openrouter {
        ImageApi::OpenRouter
    } else {
        ImageApi::OpenAi
    };
    let wire = if openrouter {
        PickWire::Images
    } else if official_openai {
        PickWire::OpenAiImages
    } else {
        PickWire::CompatImages
    };
    let references: Vec<String> = if official_openai {
        Vec::new()
    } else {
        request.images.iter().map(data_url).collect()
    };
    let (path, body) = crate::media_wire::image_request(
        api,
        turn.model,
        &request.prompt,
        &references,
        request.pick.image_wire_fields(wire),
        openrouter_media_privacy(base, private_requests),
    );
    sent.store(true, Ordering::SeqCst);
    let reply: ImageReply =
        send_json(turn, &format!("{base}{path}"), &body, MEDIA_REQUEST_TIMEOUT).await?;
    Ok(crate::media_wire::image_reply_media(&reply))
}

/// Starts a video job and keeps it (`media_jobs`) until its turn resolves it.
async fn submit_video_job(
    turn: &MediaTurn<'_>,
    base: &str,
    request: &Request,
    openrouter: bool,
    private_requests: bool,
    sent: &AtomicBool,
) -> BistreResult<(VideoApi, String, JobState)> {
    let frame_urls: Vec<String> = request.images.iter().take(2).map(data_url).collect();
    let frame_refs: Vec<&str> = frame_urls.iter().map(String::as_str).collect();
    let apis: &[VideoApi] = if openrouter {
        &VideoApi::ORDER[..1]
    } else {
        &VideoApi::ORDER
    };
    let privacy = openrouter_media_privacy(base, private_requests);
    let mut started: Option<(VideoApi, VideoJobReply)> = None;
    for api in apis {
        let wire = match api {
            VideoApi::Videos => PickWire::Videos,
            VideoApi::Tasks => PickWire::Tasks,
        };
        let (path, body) = api.submit(
            turn.model,
            &request.prompt,
            &frame_refs,
            request.pick.video_wire_fields(wire),
            privacy,
        );
        sent.store(true, Ordering::SeqCst);
        match send_json::<_, VideoJobReply>(
            turn,
            &format!("{base}{path}"),
            &body,
            MEDIA_REQUEST_TIMEOUT,
        )
        .await
        {
            Ok(reply) => {
                started = Some((*api, reply));
                break;
            }
            // Not this API: an `OpenAI`-shaped provider without `/videos` may speak the next.
            Err(err)
                if matches!(
                    err.detail_code.as_deref(),
                    Some("media_http_404" | "media_http_405")
                ) =>
            {
                sent.store(false, Ordering::SeqCst);
                tracing::debug!(?api, "video API not served; trying the next");
            }
            Err(err) => return Err(err),
        }
    }
    let (api, reply) = started.ok_or_else(|| req_err("media_video_api_missing"))?;
    let job = crate::media_wire::job_id(&reply).ok_or_else(|| req_err("media_job_id_missing"))?;
    let video_job = crate::media_jobs::VideoJob {
        run_id: turn.run_id.to_owned(),
        thread_id: turn.thread_id.to_owned(),
        parent_id: turn.parent_id.to_owned(),
        provider_id: turn.provider.id.clone(),
        model: turn.model.to_owned(),
        api,
        job: job.clone(),
        booked_micros: turn
            .rates
            .video_cost_for(request.pick.video.duration_s)
            .unwrap_or(MoneyMicros::ZERO)
            .as_micros(),
        started_ms: crate::turn_context::utc_now_unix_ms(),
        booked: false,
    };
    let kept = crate::off_worker::off_worker(turn.storage, move |store| {
        crate::media_jobs::keep(store, video_job)
    })
    .await;
    if let Err(err) = kept {
        // The job still runs; only a restart before it ends would lose it.
        tracing::warn!(key = err.key.as_key(), "video job not kept");
    }
    Ok((api, job, crate::media_wire::job_state(&reply)))
}

/// Polls a started job until it ends, then fetches its files.
async fn await_video_job(
    turn: &MediaTurn<'_>,
    base: &str,
    (api, job, mut state): (VideoApi, String, JobState),
) -> BistreResult<Generated> {
    let deadline = tokio::time::Instant::now() + VIDEO_JOB_DEADLINE;
    while state == JobState::Pending {
        if tokio::time::Instant::now() >= deadline {
            return Err(req_err("media_job_timeout"));
        }
        tokio::time::sleep(VIDEO_POLL_INTERVAL).await;
        let status: VideoJobReply = send_get_json(
            turn,
            &format!("{base}{}", api.poll_path(&job)),
            MEDIA_REQUEST_TIMEOUT,
        )
        .await?;
        state = crate::media_wire::job_state(&status);
    }
    match state {
        JobState::Done {
            mut media,
            cost_micros,
        } => {
            if media.is_empty()
                && let Some(path) = api.content_path(&job)
            {
                media.push(MediaRef::Url {
                    url: format!("{base}{path}"),
                    mime_type: None,
                });
            }
            let files = download_all(turn, base, media).await?;
            Ok((files, cost_micros.map(MoneyMicros::from_micros)))
        }
        JobState::Failed(reason) => Err(req_err(format!("media_job_failed;reason={reason}"))),
        JobState::Pending => Err(req_err("media_job_timeout")),
    }
}
