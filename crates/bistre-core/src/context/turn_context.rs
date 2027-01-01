//! What each run step sends (history, system prompt, user name), clocks, the paid-request
//! reservation, and the run loop bookkeeping: auto compaction, queued follow-ups, final state.

mod billing;
pub(crate) mod cache_metrics;
mod history_fold;
mod history_projection;
mod run_lifecycle;

use crate::events::emit;
use crate::{
    Arc, BistreError, DiagnosticKey, EngineEvent, NodeRecord, NodeRole, ProviderProfile,
    StorageHandle, StreamChunk, SystemTime, ThreadMode, UNIX_EPOCH, broadcast,
};
use bistre_protocol::BistreResult;

pub(crate) use billing::{
    PromptBudget, finalize_step_metrics, provider_tools_on, reserve_paid_request,
    reserve_paid_request_sync, spending_capped,
};
pub(crate) use history_fold::{force_fold_active_branch, maybe_fold_active_branch};
#[cfg(test)]
pub(crate) use history_projection::project_turn_history_with_options;
pub(crate) use history_projection::{
    TurnHistoryOptions, append_ephemeral_goal_reminder, append_ephemeral_trailing_context,
    build_frozen_system_prompt, has_goal_chain_drift, history_has_client_filter,
    history_open_permitted, is_human_user_turn, load_thread_mode, load_turn_context,
    normalize_sendable_history, project_turn_history, project_turn_history_with_mode,
    resolve_turn_tool_catalog_strict, tools_wire_has_tool,
};
use run_lifecycle::evaluate_goal_check_step;
pub(crate) use run_lifecycle::{RunTurn, Steering, finish_run};

fn emit_diag(
    tx: &broadcast::Sender<crate::BroadcastEvent>,
    key: DiagnosticKey,
    detail: impl Into<String>,
) {
    crate::events::emit_diag(tx, key, Some(detail.into()));
}

fn warn_err<T>(res: BistreResult<T>, msg: &str) -> Option<T> {
    crate::events::ok_or_warn(res, msg)
}

/// Rate limits, transient server failures (including transient HTTP 400), and streams that died
/// before any output retry automatically; auth, quota/billing, spend caps, and bad requests never do.
pub(crate) fn is_auto_retryable(err: &BistreError) -> bool {
    match err.key {
        DiagnosticKey::ProviderRateLimited | DiagnosticKey::ProviderStreamInterrupted => true,
        DiagnosticKey::ProviderRequestFailed => match &err.retry_meta {
            Some(meta) => {
                meta.transient || meta.status >= 500 || matches!(meta.status, 408 | 409 | 425)
            }
            None => err.detail_code.as_deref() == Some("connect"),
        },
        _ => false,
    }
}

/// Shared network and tool-execution services for one streaming run.
#[derive(Clone)]
pub(crate) struct StreamServices {
    pub(crate) http: bistre_platform::http_clients::HttpClient,
    pub(crate) web: bistre_platform::ssrf::PublicWebTransport,
    pub(crate) mcp_http: crate::mcp::McpHttpTransport,
    pub(crate) vault: Arc<bistre_crypto::LocalSecretVault>,
    pub(crate) pricing: Arc<crate::registry::PricingRegistry>,
    pub(crate) wake: Arc<tokio::sync::Notify>,
    pub(crate) data_dir: std::path::PathBuf,
    pub(crate) reasoning_unsupported:
        Arc<std::sync::Mutex<std::collections::HashSet<(String, String)>>>,
    pub(crate) provider_backoff: Arc<crate::provider_backoff::ProviderBackoff>,
    #[cfg(feature = "desktop-host")]
    pub(crate) read_ledger: Arc<crate::tools::ReadLedger>,
    pub(crate) broker: Arc<crate::approval::ToolApprovalBroker>,
    pub(crate) pending_approvals: crate::agent_tools::PendingApprovalMap,
    pub(crate) thread_auto_approvals: crate::agent_tools::ThreadAutoApprovals,
    /// Released while the run waits for the user (`PowerCoordinator::pause_for_user`).
    pub(crate) power: Arc<bistre_platform::power::PowerCoordinator>,
    /// Whether this run consumed an `allow_unpriced_once` grant when it started.
    pub(crate) unpriced_allowed: bool,
    /// Host-bridge action coordinator and ephemeral screenshot buffer (`computer_use`).
    pub(crate) host_actions: Arc<crate::computer_use::HostActionBroker>,
    /// Event-driven background shell coordinator.
    #[cfg(feature = "desktop-host")]
    pub(crate) bg_tasks: Arc<crate::bg_tasks::BackgroundTaskManager>,
    /// Bounded TTL/LRU cache for exact pre-send provider token counts.
    pub(crate) exact_token_cache: bistre_protocol::token_count_wire::ExactTokenCountCache,
    /// Optional deterministic clock seam (`None` in production builds).
    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) clock: Option<Arc<dyn crate::run_machine::RuntimeClock>>,
    /// Optional scripted provider stream transport seam (`None` in production builds).
    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) stream_transport: Option<Arc<dyn crate::run_machine::ProviderStreamTransport>>,
    /// Optional offline tool execution replay seam (`None` in production builds).
    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) tool_transport: Option<Arc<dyn crate::run_machine::ToolExecutionTransport>>,
    /// Optional wire-level record observer capturing exchanges and tool outcomes.
    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) replay_recorder:
        Option<Arc<std::sync::Mutex<bistre_protocol::replay::ReplayRecorder>>>,
}

impl StreamServices {
    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) fn now_unix_ms(&self) -> i64 {
        if let Some(clock) = self.clock.as_ref() {
            return clock.now_unix_ms();
        }
        utc_now_unix_ms()
    }

    #[cfg(not(any(test, feature = "replay-harness")))]
    #[expect(
        clippy::unused_self,
        reason = "Matches the replay-harness method signature for callers."
    )]
    pub(crate) fn now_unix_ms(&self) -> i64 {
        utc_now_unix_ms()
    }

    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) fn advance_replay_clock(&self, delta_ms: i64) -> bool {
        self.clock.as_ref().is_some_and(|c| c.advance_ms(delta_ms))
    }

    #[cfg(not(any(test, feature = "replay-harness")))]
    #[expect(
        clippy::unused_self,
        reason = "Matches the replay-harness method signature for callers."
    )]
    pub(crate) const fn advance_replay_clock(&self, _delta_ms: i64) -> bool {
        false
    }
}

pub(crate) fn utc_now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(0))
}

/// Returns the Unix timestamp in milliseconds for `00:00:00 UTC` of the current day.
pub(crate) fn utc_day_start_unix_ms() -> i64 {
    const MS_PER_DAY: i64 = 86_400_000;
    let now_ms = utc_now_unix_ms();
    now_ms - now_ms.rem_euclid(MS_PER_DAY)
}

/// Sentinel `max_steps` value meaning a run has no artificial step-count cap.
pub(crate) const UNLIMITED_RUN_STEPS: u32 = 0;

/// One display frame: deltas inside it are sent as one event.
pub(crate) const DELTA_FRAME: std::time::Duration = std::time::Duration::from_millis(16);

pub(crate) fn emit_delta(
    tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    node_id: &str,
    text: String,
) {
    if text.is_empty() {
        return;
    }
    emit(
        tx,
        EngineEvent::DeltaBatch {
            thread_id: thread_id.to_owned(),
            chunks: vec![StreamChunk {
                node_id: node_id.to_owned(),
                text_delta: text,
            }],
        },
    );
}

/// Returns true when any user turn in `history` carries an audio or video attachment that may
/// require async transcription or keyframe fallback.
pub(crate) fn history_has_audio_or_video(history: &[NodeRecord]) -> bool {
    history.iter().any(|n| {
        n.role == NodeRole::User
            && crate::attachments::parse_node_attachments(n.provider_meta_json.as_deref())
                .iter()
                .any(|a| a.mime_type.starts_with("audio/") || a.mime_type.starts_with("video/"))
    })
}

/// Runs non-native audio transcription and video keyframe extraction fallbacks on an
/// ephemeral outbound `history` copy when the active target does not natively read audio/video.
pub(crate) async fn apply_media_fallbacks(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    provider: &ProviderProfile,
    reads: Option<crate::registry::ModalitySet>,
    history: &mut [NodeRecord],
) {
    if !history_has_audio_or_video(history) {
        return;
    }
    let (st_owned, vault_owned) = (Arc::clone(storage), Arc::clone(&services.vault));
    let fallback_pair = warn_err(
        crate::off_worker::blocking(move || {
            Ok(find_audio_fallback_provider(&st_owned, &vault_owned))
        })
        .await,
        "audio fallback provider lookup failed",
    )
    .flatten();
    let outcome = crate::media_fallback::prepare_history_media_fallbacks(
        storage,
        &services.http,
        &services.data_dir,
        provider.dialect,
        &provider.base_url,
        reads,
        fallback_pair.as_ref().map(|(p, key)| (p, key.as_str())),
        history,
    )
    .await;
    if !outcome.handled_hashes.is_empty() {
        tracing::info!(
            count = outcome.handled_hashes.len(),
            dialect = provider.dialect.as_str(),
            "applied non-native media fallbacks"
        );
    }
}

fn find_audio_fallback_provider(
    storage: &StorageHandle,
    vault: &bistre_crypto::LocalSecretVault,
) -> Option<(ProviderProfile, String)> {
    let providers = warn_err(
        storage.list_providers(),
        "audio fallback provider lookup failed",
    )?;
    let preferred = [
        bistre_protocol::ProviderDialect::GoogleGemini,
        bistre_protocol::ProviderDialect::OpenAi,
    ];
    for wanted in preferred {
        for p in &providers {
            if !p.is_enabled || p.dialect != wanted || p.default_model.trim().is_empty() {
                continue;
            }
            let Some(raw) = warn_err(
                vault.get(&crate::InProcessEngine::vault_key(&p.id)),
                "audio fallback vault read failed",
            )
            .flatten() else {
                continue;
            };
            let Ok(text) = String::from_utf8(raw.to_vec()) else {
                continue;
            };
            let ring = crate::credentials::KeyRing::from_vault_text(&text);
            if let Some(key) = ring.primary() {
                return Some((p.clone(), key.to_owned()));
            }
        }
    }
    None
}

/// Longest user name told to the model, in characters.
pub(crate) const MAX_USER_NAME_CHARS: usize = 64;

/// Tells the model the user's name (Settings > Profile). Control characters are dropped and the
/// name is capped, so a pasted name cannot inject prompt structure.
pub(crate) fn with_user_name(system_prompt: String, name: &str, _mode: ThreadMode) -> String {
    let clean: String = name
        .chars()
        .filter(|c| !c.is_control())
        .take(MAX_USER_NAME_CHARS)
        .collect();
    let clean = clean.trim();
    if clean.is_empty() {
        return system_prompt;
    }
    let line = format!("The user's name is {clean}.");
    if system_prompt.trim().is_empty() {
        line
    } else {
        format!("{system_prompt}\n\n{line}")
    }
}

/// Saves the messages the user queued while the reply was written as the next user turn under
/// `parent_id`, and starts the next streamed turn. With nothing queued, a chat with an open
/// goal gets a work check instead (`goal::check_due_with_persistence`), unless the reply ended
/// abnormally, live Persistent Mode was turned off, or background tasks are active.
#[path = "../steering.rs"]
mod steering;

pub(crate) use steering::{
    encode_steering_payload, fallback_attachment_text, format_turn_meter, has_pending_steer_lane,
    take_steering,
};

#[cfg(test)]
#[path = "turn_context_tests.rs"]
mod tests;
