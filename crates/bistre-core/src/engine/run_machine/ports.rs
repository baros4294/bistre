//! Injectable runtime ports (`Clock`, `IdGen`, `LlmTransport`, `ToolRuntime`) for
//! deterministic kernel execution and golden replay evaluation.

use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use bistre_protocol::{BistreResult, NodeRecord};
use uuid::Uuid;

use crate::BoxFuture;
use crate::engine::continuation_plan::ContinuationPlan;
use crate::providers::StreamOutcome;
use crate::replay_policy::StoredToolCall;
pub use crate::tools::ToolExecutionOutput;

/// Deterministic or wall-clock time source injected into the kernel runtime.
pub trait Clock: Send + Sync {
    /// Current Unix timestamp in milliseconds.
    fn now_unix_ms(&self) -> i64;
    /// Elapsed monotonic milliseconds since the run began.
    fn elapsed_ms(&self) -> u64;
}

/// Deterministic or `UUIDv7` identifier generator injected into the kernel runtime.
pub trait IdGen: Send + Sync {
    /// Produces the next unique node or request identifier.
    fn next_id(&self) -> String;
}

/// Input passed to [`LlmTransport::stream_step`].
#[derive(Debug, Clone)]
pub struct LlmStepRequest {
    pub run_id: String,
    pub thread_id: String,
    pub step_index: u32,
    pub request_id: String,
    pub idempotency_key: String,
    pub history: Vec<NodeRecord>,
    pub continuation: Option<ContinuationPlan>,
}

/// Injectable LLM transport supporting normal completion, Tier 0 transport resume, and
/// Gemini continuation-token hops without hitting external networks in replay tests.
pub trait LlmTransport: Send + Sync {
    fn stream_step<'a>(
        &'a self,
        request: &'a LlmStepRequest,
    ) -> BoxFuture<'a, BistreResult<StreamOutcome>>;
}

/// Injectable tool runtime for deterministic tool dispatch and replay evaluation.
pub trait ToolRuntime: Send + Sync {
    fn execute_tool<'a>(
        &'a self,
        run_id: &'a str,
        thread_id: &'a str,
        call: &'a StoredToolCall,
    ) -> BoxFuture<'a, BistreResult<ToolExecutionOutput>>;
}

/// Production wall-clock implementation backed by `SystemTime` and `Instant`.
#[derive(Debug)]
pub struct SystemClock {
    started: Instant,
}

impl Default for SystemClock {
    fn default() -> Self {
        Self::new()
    }
}

impl SystemClock {
    #[must_use]
    pub fn new() -> Self {
        Self {
            started: Instant::now(),
        }
    }
}

impl Clock for SystemClock {
    fn now_unix_ms(&self) -> i64 {
        let dur = match SystemTime::now().duration_since(UNIX_EPOCH) {
            Ok(d) => d,
            Err(_) => std::time::Duration::ZERO,
        };
        i64::try_from(dur.as_millis()).unwrap_or(i64::MAX)
    }

    fn elapsed_ms(&self) -> u64 {
        u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX)
    }
}

/// Production identifier generator producing `UUIDv7` strings.
#[derive(Debug, Default)]
pub struct UuidV7IdGen;

impl IdGen for UuidV7IdGen {
    fn next_id(&self) -> String {
        Uuid::now_v7().to_string()
    }
}

/// Deterministic manual clock for replay tests with zero wall-clock drift.
#[derive(Debug)]
pub struct ManualClock {
    now_ms: AtomicI64,
    elapsed_ms: AtomicU64,
}

impl ManualClock {
    #[must_use]
    pub const fn new(initial_unix_ms: i64) -> Self {
        Self {
            now_ms: AtomicI64::new(initial_unix_ms),
            elapsed_ms: AtomicU64::new(0),
        }
    }

    /// Advances both Unix and monotonic clocks by `delta_ms`.
    pub fn advance(&self, delta_ms: u64) {
        self.elapsed_ms.fetch_add(delta_ms, Ordering::SeqCst);
        let signed = i64::try_from(delta_ms).unwrap_or(i64::MAX);
        self.now_ms.fetch_add(signed, Ordering::SeqCst);
    }
}

impl Clock for ManualClock {
    fn now_unix_ms(&self) -> i64 {
        self.now_ms.load(Ordering::SeqCst)
    }

    fn elapsed_ms(&self) -> u64 {
        self.elapsed_ms.load(Ordering::SeqCst)
    }
}

/// Deterministic sequential identifier generator (`<prefix>-0001`, `<prefix>-0002`, ...).
#[derive(Debug)]
pub struct SequentialIdGen {
    prefix: String,
    counter: AtomicU64,
}

impl SequentialIdGen {
    #[must_use]
    pub fn new(prefix: impl Into<String>) -> Self {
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
