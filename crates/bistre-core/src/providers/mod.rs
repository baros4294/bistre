pub(crate) mod capability_cache;
mod client;
pub mod credentials;
pub(crate) mod custom_headers;
pub(crate) mod effort_levels;
pub(crate) mod error_policy;
pub(crate) mod finish;
pub(crate) mod gemini;
pub use gemini::cache as gemini_cache;
pub(crate) mod idle_timeout;
pub mod privacy_policy;
pub(crate) mod provider_backoff;
pub(crate) mod provider_prefs;
pub(crate) mod provider_share;
pub(crate) mod raw_exchange;
pub(crate) mod request_body;
pub(crate) mod sse;
pub(crate) mod wire_fast;
pub(crate) mod wire_parse;
pub(crate) mod wire_stream;
mod wire_stream_blocks;
pub(crate) mod wire_stream_gemini;

pub(crate) use client::*;

#[cfg(test)]
mod proptests;
