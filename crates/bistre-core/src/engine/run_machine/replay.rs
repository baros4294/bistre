//! Injectable provider stream transport and replay builder for deterministic
//! offline replay through production [`crate::InProcessEngine`].

use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_crypto::VaultKey;
pub use bistre_protocol::run_machine::{
    ManualClock, ProviderStreamRequest, RuntimeClock, continuation_tier_label,
};
use bistre_protocol::{BistreResult, NodeRecord, ProviderProfile};

use crate::engine::engine_runs::PreparedStep;
use crate::power::NoopPowerGuardBackend;
use crate::wire_stream::StreamOutcome;
use crate::{BoxFuture, InProcessEngine};

/// Injectable provider streaming seam consumed by both `DurableRun` and subagent `Helper`.
pub trait ProviderStreamTransport: Send + Sync {
    fn stream_turn<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>>;
}

/// Optional replay overrides stored on `InProcessEngine` (both `None` in production builds).
#[derive(Clone, Default)]
pub(crate) struct ReplayConfig {
    pub(crate) transport: Option<Arc<dyn ProviderStreamTransport>>,
    pub(crate) clock: Option<Arc<dyn RuntimeClock>>,
}

pub(in crate::engine) async fn stream_durable_step(
    transport: &dyn ProviderStreamTransport,
    ids: (&str, &str, &str),
    target: (&ProviderProfile, &str),
    step: &PreparedStep,
    cbs: (&(impl Fn(&str) + Sync), &(impl Fn(&str) + Sync)),
) -> BistreResult<StreamOutcome> {
    let chain_prev = step.chain.as_ref().map(|c| c.previous_id.as_str());
    let (tok, prev) = match step.continuation_dispatch.gemini_token() {
        Some((t, p)) => (Some(t.to_owned()), p.or(chain_prev).map(ToOwned::to_owned)),
        None => (None, chain_prev.map(ToOwned::to_owned)),
    };
    let req = ProviderStreamRequest {
        is_subagent: false,
        run_id: ids.0.to_owned(),
        thread_id: ids.1.to_owned(),
        request_id: ids.2.to_owned(),
        provider_id: target.0.id.clone(),
        dialect: target.0.dialect,
        model: target.1.to_owned(),
        system_prompt: step.effective_system_prompt.clone(),
        history: step.history.clone(),
        continuation_tier: step
            .active_continuation_plan
            .as_ref()
            .map(|p| continuation_tier_label(&p.tier).to_owned()),
        continuation_token: tok,
        previous_server_id: prev,
    };
    let out = transport.stream_turn(&req).await;
    if let Ok(ref res) = out {
        if !res.thinking_text.is_empty() {
            (cbs.1)(&res.thinking_text);
        }
        if !res.full_text.is_empty() {
            (cbs.0)(&res.full_text);
        }
    }
    out
}

pub(crate) fn build_subagent_request(
    ids: (&str, &str),
    target: (&ProviderProfile, &str),
    system_prompt: &str,
    history: &[NodeRecord],
    options: &crate::providers::StreamRequestOptions<'_>,
) -> ProviderStreamRequest {
    ProviderStreamRequest {
        is_subagent: true,
        run_id: ids.0.to_owned(),
        thread_id: ids.1.to_owned(),
        request_id: format!("{}:subagent", ids.0),
        provider_id: target.0.id.clone(),
        dialect: target.0.dialect,
        model: target.1.to_owned(),
        system_prompt: system_prompt.to_owned(),
        history: history.to_vec(),
        continuation_tier: None,
        continuation_token: options.continuation_token.map(ToOwned::to_owned),
        previous_server_id: options.previous_server_id.map(ToOwned::to_owned),
    }
}

/// Deterministic offline replay builder for [`InProcessEngine`].
pub struct ReplayEngineBuilder {
    data_dir: PathBuf,
    replay: ReplayConfig,
    workspace_root: Option<PathBuf>,
    vault_key: Option<VaultKey>,
}

impl std::fmt::Debug for ReplayEngineBuilder {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ReplayEngineBuilder")
            .field("data_dir", &self.data_dir)
            .finish_non_exhaustive()
    }
}

impl ReplayEngineBuilder {
    #[must_use]
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        Self {
            data_dir: data_dir.as_ref().to_path_buf(),
            replay: ReplayConfig::default(),
            workspace_root: None,
            vault_key: None,
        }
    }

    #[must_use]
    pub fn with_transport(mut self, transport: Arc<dyn ProviderStreamTransport>) -> Self {
        self.replay.transport = Some(transport);
        self
    }

    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn RuntimeClock>) -> Self {
        self.replay.clock = Some(clock);
        self
    }

    #[must_use]
    pub fn with_workspace(mut self, workspace_root: impl AsRef<Path>) -> Self {
        self.workspace_root = Some(workspace_root.as_ref().to_path_buf());
        self
    }

    #[must_use]
    pub fn with_vault_key(mut self, key: VaultKey) -> Self {
        self.vault_key = Some(key);
        self
    }

    pub fn build(self) -> BistreResult<Arc<InProcessEngine>> {
        let key = match self.vault_key {
            Some(k) => k,
            None => VaultKey::generate()?,
        };
        let engine = InProcessEngine::open_with_replay(
            &self.data_dir,
            Arc::new(NoopPowerGuardBackend),
            Some(key),
            self.replay,
        )?;
        let mut settings = engine.storage().load_settings()?;
        settings.pricing_auto_refresh = false;
        engine.storage().save_settings(settings)?;
        if let Some(ws) = self.workspace_root {
            engine
                .storage()
                .set_kv_meta("agent.workspace_root".to_owned(), ws.display().to_string())?;
        }
        Ok(engine)
    }
}

impl InProcessEngine {
    /// Returns a deterministic offline replay builder wiring ephemeral SQLite storage,
    /// injectable provider stream transport, deterministic clock, and local sandbox workspace.
    #[must_use]
    pub fn replay_builder(data_dir: impl AsRef<Path>) -> ReplayEngineBuilder {
        ReplayEngineBuilder::new(data_dir)
    }
}
