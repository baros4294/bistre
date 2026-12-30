pub(crate) mod capability_cache;
mod client;
pub mod credentials;
pub(crate) mod custom_headers;
pub(crate) mod effort_levels;
pub(crate) mod error_policy;
pub(crate) use bistre_protocol::finish;
pub(crate) mod idle_timeout;
pub mod privacy_policy;
pub(crate) mod provider_backoff;
pub(crate) mod provider_prefs;
pub(crate) mod provider_share;
pub(crate) mod raw_exchange;
pub(crate) mod request_body;
pub(crate) mod sse;
pub(crate) mod token_count;
mod wire_decode_anthropic;
pub(crate) mod wire_decode_gemini;
mod wire_decode_openai;
pub(crate) mod wire_parse;
pub(crate) mod wire_stream;

pub use client::AtomicStopSignal;
pub(crate) use client::*;

#[cfg(test)]
mod proptests;
