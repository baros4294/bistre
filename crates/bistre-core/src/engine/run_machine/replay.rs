//! Injectable provider stream transport and replay builder for deterministic
//! offline replay through production [`crate::InProcessEngine`].

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use bistre_crypto::VaultKey;
use bistre_protocol::replay::ReplayRecorder;
pub use bistre_protocol::run_machine::{
    ManualClock, ProviderStreamRequest, RuntimeClock, continuation_tier_label,
};
use bistre_protocol::{BistreResult, ProviderProfile};

use crate::engine::engine_runs::PreparedStep;
use crate::engine::run_machine::wire_replay::{ToolExecutionTransport, WireReplayDriver};
use crate::wire_stream::StreamOutcome;
use crate::{BoxFuture, InProcessEngine};
use bistre_platform::power::NoopPowerGuardBackend;

/// Injectable provider streaming seam consumed by both `DurableRun` and subagent `Helper`.
pub trait ProviderStreamTransport: Send + Sync {
    fn stream_turn<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>>;

    /// Streams a provider turn while delivering incremental text and thinking deltas per frame.
    fn stream_turn_with_callbacks<'a>(
        &'a self,
        request: &'a ProviderStreamRequest,
        on_delta: &'a mut (dyn FnMut(&str) + Send),
        on_thinking: &'a mut (dyn FnMut(&str) + Send),
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>> {
        Box::pin(async move {
            let out = self.stream_turn(request).await?;
            if !out.thinking_text.is_empty() {
                on_thinking(&out.thinking_text);
            }
            if !out.full_text.is_empty() {
                on_delta(&out.full_text);
            }
            Ok(out)
        })
    }
}

/// Optional replay overrides stored on `InProcessEngine` (all `None` in production builds).
#[derive(Clone, Default)]
pub(crate) struct ReplayConfig {
    pub(crate) transport: Option<Arc<dyn ProviderStreamTransport>>,
    pub(crate) tool_transport: Option<Arc<dyn ToolExecutionTransport>>,
    pub(crate) recorder: Option<Arc<Mutex<ReplayRecorder>>>,
    pub(crate) clock: Option<Arc<dyn RuntimeClock>>,
}

pub(in crate::engine) async fn stream_durable_step(
    transport: &dyn ProviderStreamTransport,
    ids: (&str, &str, &str),
    target: (&ProviderProfile, &str),
    step: &PreparedStep,
    mut on_delta: impl FnMut(&str) + Send,
    mut on_thinking: impl FnMut(&str) + Send,
) -> BistreResult<StreamOutcome> {
    let prev = step.chain.as_ref().map(|c| c.previous_id.clone());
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
        tools_wire: crate::agent_tools::WireTool::to_values(&step.tools_wire),
        reasoning_effort: step.step_gen_params.reasoning_effort.clone(),
        continuation_tier: None,
        continuation_token: None,
        previous_server_id: prev,
    };
    transport
        .stream_turn_with_callbacks(&req, &mut on_delta, &mut on_thinking)
        .await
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
    pub fn with_tool_transport(mut self, transport: Arc<dyn ToolExecutionTransport>) -> Self {
        self.replay.tool_transport = Some(transport);
        self
    }

    /// Attaches one [`WireReplayDriver`] as both the provider stream and tool execution seam.
    #[must_use]
    pub fn with_wire_replay(mut self, driver: Arc<WireReplayDriver>) -> Self {
        self.replay.transport = Some(Arc::clone(&driver) as Arc<dyn ProviderStreamTransport>);
        self.replay.tool_transport = Some(driver as Arc<dyn ToolExecutionTransport>);
        self
    }

    #[must_use]
    pub fn with_recorder(mut self, recorder: Arc<Mutex<ReplayRecorder>>) -> Self {
        self.replay.recorder = Some(recorder);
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
