//! Foundational runtime primitives shared across Bistre crates.
//!
//! Zero dependency on `bistre-core`, `bistre-storage`, or desktop-only crates so both
//! desktop IPC-only `bistre-ffi` and Android `in-process-engine` can share one implementation.

pub mod blocking;
pub mod cancel;
pub mod errors;
pub mod net_host;
pub mod steering;
pub mod task_spawn;
pub mod time;

use std::future::Future;
use std::pin::Pin;

/// Boxed future type for object-safe async traits.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Converts a `Result<T, E>` to `Option<T>` for pure conversion helpers where the
/// error carries no actionable diagnostic (for example integer or decimal parsing).
#[inline]
pub fn ok_opt<T, E>(res: Result<T, E>) -> Option<T> {
    match res {
        Ok(value) => Some(value),
        Err(_) => None,
    }
}
