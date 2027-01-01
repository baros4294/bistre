//! Live model catalog, integer-only pricing rates, binary disk cache codec,
//! and thinking-effort level sets.
//!
//! Standalone leaf domain crate with zero dependency on `bistre-core` or `bistre-storage`,
//! shared across desktop and Android builds.

pub mod effort_levels;
pub mod fetcher;
pub mod registry;
pub(crate) mod registry_cache_codec;
pub(crate) mod registry_cache_decode;
pub mod registry_parse;
mod registry_parse_lenient;

pub use effort_levels::{EFFORT_LEVELS, EffortSet};
pub use fetcher::CatalogFetcher;
pub use registry::*;
pub use registry_parse::parse_openrouter_catalog;

/// Converts a `Result` into an `Option` when the caller intentionally discards the error.
#[inline]
pub(crate) fn ok_opt<T, E>(res: Result<T, E>) -> Option<T> {
    match res {
        Ok(v) => Some(v),
        Err(_) => None,
    }
}
