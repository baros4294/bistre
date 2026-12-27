#[cfg(test)]
mod catalog_bridge_tests;
pub(crate) mod engine_catalog;
pub(crate) mod prompts;
pub(crate) mod registry;
mod registry_cache_codec;
pub(crate) mod registry_parse;
pub(crate) mod settings_bundle;
pub(crate) mod settings_import_guard;
pub(crate) mod settings_projection;
#[cfg(test)]
mod settings_projection_tests;
pub mod utility;
pub(crate) mod utility_chat;
pub(crate) mod utility_prep;
pub(crate) mod utility_tools;
