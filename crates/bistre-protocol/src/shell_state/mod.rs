//! Authoritative Rust-owned shell state projection and deterministic reducer.
//!
//! Coordinates cross-surface shell state (active thread/assistant/provider/model
//! resolution, sidebar thread/pinned/assistant view projection, banner/status/
//! diagnostic/backoff state, composer readiness, and chrome panel state) in a
//! single pure, zero-I/O reducer shared across desktop IPC and Android in-process
//! builds via `bistre-ffi`.

pub mod binary;
mod command_binary;
pub mod diag;
mod hydrate;
mod projection;
pub mod reducer;
#[cfg(test)]
mod tests;
pub mod types;

pub use binary::{
    decode_shell_command, decode_shell_state_delta, decode_shell_state_snapshot,
    encode_shell_command, encode_shell_state_delta, encode_shell_state_snapshot,
};
pub use diag::extract_diagnostic_fields;
pub use reducer::ShellReducer;
pub use types::{
    SHELL_STATE_SCHEMA_VERSION, SLICE_ALL, SLICE_APPEARANCE, SLICE_COMPOSER, SLICE_CONTEXT_USAGE,
    SLICE_FEED, SLICE_HEADER, SLICE_MODAL, SLICE_MODEL_PICKER, SLICE_PANES, SLICE_SETTINGS,
    SLICE_SIDEBAR, SLICE_SIDEBAR_LIST, SLICE_WINDOW_TITLE, SLICE_WORKSPACE, ShellAssistantInput,
    ShellBackoff, ShellBannerState, ShellBootState, ShellChromeState, ShellCommand,
    ShellComposerReadiness, ShellDefaultModelsInput, ShellDiagnostic, ShellDiagnosticScope,
    ShellModelCapabilityInput, ShellPinnedNodeInput, ShellProviderInput, ShellRunInput,
    ShellSettingsInput, ShellSidebarTab, ShellSidebarView, ShellStateDelta, ShellStateSnapshot,
    ShellThreadInput,
};
