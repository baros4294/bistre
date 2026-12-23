//! Injectable runtime ports (`Clock`, `IdGen`, `LlmTransport`, `ToolRuntime`) for
//! deterministic kernel execution and golden replay evaluation.

use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};

use bistre_core::run_machine::{ContinuationPlan, StoredToolCall, StreamOutcome};
pub(crate) use bistre_core::{BoxFuture, ToolExecutionOutput};
use bistre_protocol::BistreResult;

/// Deterministic time source injected into the kernel runtime.
pub(crate) trait Clock: Send + Sync {
    /// Current Unix timestamp in milliseconds.
    fn now_unix_ms(&self) -> i64;
}

/// Deterministic identifier generator injected into the kernel runtime.
pub(crate) trait IdGen: Send + Sync {
    /// Produces the next unique node or request identifier.
    fn next_id(&self) -> String;
}

/// Input passed to [`LlmTransport::stream_step`].
#[derive(Debug, Clone)]
pub(crate) struct LlmStepRequest {
    pub(crate) continuation: Option<ContinuationPlan>,
}

/// Injectable LLM transport supporting normal completion, Tier 0 transport resume, and
/// Gemini continuation-token hops without hitting external networks in replay tests.
pub(crate) trait LlmTransport: Send + Sync {
    fn stream_step<'a>(
        &'a self,
        request: &'a LlmStepRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>>;
}

/// Injectable tool runtime for deterministic tool dispatch and replay evaluation.
pub(crate) trait ToolRuntime: Send + Sync {
    fn execute_tool<'a>(
        &'a self,
        run_id: &'a str,
        thread_id: &'a str,
        call: &'a StoredToolCall,
    ) -> BoxFuture<'a, BistreResult<ToolExecutionOutput>>;
}

/// Deterministic manual clock for replay tests with zero wall-clock drift.
#[derive(Debug)]
pub(crate) struct ManualClock {
    now_ms: AtomicI64,
}

impl ManualClock {
    #[must_use]
    pub(crate) const fn new(initial_unix_ms: i64) -> Self {
        Self {
            now_ms: AtomicI64::new(initial_unix_ms),
        }
    }
}

impl Clock for ManualClock {
    fn now_unix_ms(&self) -> i64 {
        self.now_ms.load(Ordering::SeqCst)
    }
}

/// Deterministic sequential identifier generator (`<prefix>-0001`, `<prefix>-0002`, ...).
#[derive(Debug)]
pub(crate) struct SequentialIdGen {
    prefix: String,
    counter: AtomicU64,
}

impl SequentialIdGen {
    #[must_use]
    pub(crate) fn new(prefix: impl Into<String>) -> Self {
        Self {
            prefix: prefix.into(),
            counter: AtomicU64::new(0),
        }
    }
}

impl IdGen for SequentialIdGen {
    fn next_id(&self) -> String {
        let next = self
            .counter
            .fetch_add(1, Ordering::SeqCst)
            .saturating_add(1);
        format!("{}-{next:04}", self.prefix)
    }
}
