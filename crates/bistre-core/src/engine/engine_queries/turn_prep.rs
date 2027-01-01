//! Thread turn preparation, wallet shield checks, and lazy `InProcessEngine` service accessors.

use std::sync::Arc;

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, DiagnosticKey, GenerationParams,
    ProviderProfile, ThreadSummary,
};
use bistre_storage::StorageHandle;
use tokio::sync::Notify;

use super::validate_query_id;
use crate::credentials::KeyRing;
use crate::engine_runs::StreamServices;
use crate::{InProcessEngine, computer_use, http_clients, mcp, registry, ssrf, voice};

/// Looks up one assistant by exact ID; returns `Ok(None)` when `assistant_id` is empty.
pub(crate) fn find_assistant(
    storage: &StorageHandle,
    assistant_id: &str,
) -> BistreResult<Option<AssistantRecord>> {
    if assistant_id.is_empty() {
        return Ok(None);
    }
    let validated = validate_query_id(assistant_id, "assistant_id")?;
    Ok(storage
        .list_assistants()?
        .into_iter()
        .find(|a| a.id == validated))
}

/// Loads a thread and its configured assistant, rejecting empty or malformed thread IDs.
pub(crate) fn load_thread_context(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(ThreadSummary, Option<AssistantRecord>)> {
    let validated = validate_query_id(thread_id, "thread_id")?;
    let thread = storage
        .get_thread(validated)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let assistant = find_assistant(storage, &thread.assistant_id)?;
    Ok((thread, assistant))
}

/// Resolved execution parameters shared by send, regenerate, and continue turn entrypoints.
pub(crate) struct PreparedTurn {
    pub(crate) thread: ThreadSummary,
    pub(crate) provider: ProviderProfile,
    pub(crate) api_key: KeyRing,
    pub(crate) model: String,
    pub(crate) system_prompt: String,
    pub(crate) gen_params: GenerationParams,
    pub(crate) stateless_default: bool,
}

impl crate::engine::execution_target::ExecutionTargetDeps {
    /// Loads settings, thread, assistant, provider target, wallet shield check, and system prompt.
    /// Optional `(provider_id, model_id)` overrides apply to this run only without mutating `ThreadSummary`.
    pub(crate) fn prepare_thread_turn(
        &self,
        thread_id: &str,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<PreparedTurn> {
        let settings = self.storage.load_settings()?;
        let (thread, assistant) = load_thread_context(&self.storage, thread_id)?;
        let (provider, api_key, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref(), overrides)?;
        enforce_wallet_shield(&self.storage, &settings, &provider)?;
        let base_prompt = thread
            .system_prompt_override
            .clone()
            .unwrap_or_else(|| assistant.map_or_else(String::new, |a| a.system_prompt));
        let system_prompt = crate::engine_runs::with_user_name(
            base_prompt,
            &settings.user_display_name,
            thread.mode,
        );
        Ok(PreparedTurn {
            thread,
            provider,
            api_key,
            model,
            system_prompt,
            gen_params,
            stateless_default: settings.provider_stateless_default,
        })
    }
}

fn enforce_wallet_shield(
    storage: &StorageHandle,
    settings: &AppSettings,
    provider: &ProviderProfile,
) -> BistreResult<()> {
    if bistre_platform::net::is_loopback_url(&provider.base_url) {
        return Ok(());
    }
    if let Some(ceiling) = settings.wallet_daily_ceiling_micros
        && storage.sum_wallet_spend_since_micros(crate::utc_day_start_unix_ms())? >= ceiling
    {
        return Err(BistreError::new(DiagnosticKey::WalletCeilingExceeded));
    }
    Ok(())
}

impl InProcessEngine {
    /// Loads settings, thread, assistant, provider target, wallet shield check, and system prompt.
    /// Optional `(provider_id, model_id)` overrides apply to this run only without mutating `ThreadSummary`.
    #[cfg(test)]
    pub(crate) fn prepare_thread_turn(
        &self,
        thread_id: &str,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<PreparedTurn> {
        self.execution_target_deps()
            .prepare_thread_turn(thread_id, overrides)
    }

    /// Lazily builds the primary provider HTTP client on first use and evicts across OS wakes.
    pub(crate) fn http_client(&self) -> BistreResult<http_clients::HttpClient> {
        self.http.get()
    }

    /// Lazily builds the credential-free OTA HTTP client on first use and evicts across OS wakes.
    #[cfg(feature = "desktop-host")]
    pub(crate) fn ota_http_client(&self) -> BistreResult<crate::ota::CoreOtaHttp> {
        self.ota_http.get().map(crate::ota::CoreOtaHttp)
    }

    /// Lazily initializes the SSRF-hardened public web transport on first use.
    pub(crate) fn web(&self) -> &ssrf::PublicWebTransport {
        self.web.get_or_init(ssrf::PublicWebTransport::new)
    }

    /// Lazily initializes the MCP HTTP transport on first use.
    pub(crate) fn mcp_http(&self) -> &mcp::McpHttpTransport {
        self.mcp_http
            .get_or_init(|| mcp::McpHttpTransport::with_public(self.web().clone()))
    }

    /// Lazily initializes the live pricing registry on first use from its on-disk cache.
    pub(crate) fn pricing(&self) -> &Arc<registry::PricingRegistry> {
        self.pricing.get_or_init(|| {
            Arc::new(registry::PricingRegistry::with_cache(
                self.data_dir.join("pricing_cache.json"),
            ))
        })
    }

    /// Lazily initializes the Live Voice session manager on first use.
    pub(crate) fn live_voice(&self) -> &Arc<voice::LiveVoiceManager> {
        self.live_voice
            .get_or_init(|| Arc::new(voice::LiveVoiceManager::new()))
    }

    /// Lazily initializes the host-action broker on first use.
    pub(crate) fn host_actions(&self) -> &Arc<computer_use::HostActionBroker> {
        self.host_actions
            .get_or_init(|| Arc::new(computer_use::HostActionBroker::new()))
    }

    /// The shared services one run's task needs, bound to that run's `wake` signal.
    pub(crate) fn stream_services(&self, wake: &Arc<Notify>) -> BistreResult<StreamServices> {
        Ok(StreamServices {
            http: self.http_client()?,
            web: self.web().clone(),
            mcp_http: self.mcp_http().clone(),
            vault: self.vault(),
            pricing: Arc::clone(self.pricing()),
            wake: Arc::clone(wake),
            data_dir: self.data_dir.clone(),
            reasoning_unsupported: Arc::clone(&self.reasoning_unsupported),
            provider_backoff: Arc::clone(&self.provider_backoff),
            #[cfg(feature = "desktop-host")]
            read_ledger: Arc::clone(&self.read_ledger),
            broker: Arc::clone(&self.broker),
            pending_approvals: Arc::clone(&self.pending_approvals),
            thread_auto_approvals: Arc::clone(&self.thread_auto_approvals),
            power: Arc::clone(&self.power),
            unpriced_allowed: false,
            host_actions: Arc::clone(self.host_actions()),
            #[cfg(feature = "desktop-host")]
            bg_tasks: Arc::clone(self.bg_tasks()),
            exact_token_cache: self.exact_token_cache.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            clock: self.replay.clock.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            stream_transport: self.replay.transport.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            tool_transport: self.replay.tool_transport.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            replay_recorder: self.replay.recorder.clone(),
        })
    }
}
