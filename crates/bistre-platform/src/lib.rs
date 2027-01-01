//! OS-native transports, audio, archive, process, redaction, and power primitives for Bistre.
//!
//! Strictly acyclic platform layer (`bistre-protocol` -> `bistre-runtime` / `bistre-crypto` ->
//! `bistre-platform`). Keeps all target-gated desktop/Android/Linux/Windows OS shims independent
//! of `bistre-core` engine and storage types.

pub mod archive_validate;
#[cfg(any(windows, target_os = "linux"))]
pub mod audio;
#[cfg(feature = "desktop-host")]
mod contained_child;
#[cfg(feature = "desktop-host")]
pub mod desktop_helpers;
#[cfg(feature = "desktop-host")]
mod desktop_speech_chime;
pub mod diag_log;
pub mod http_clients;
mod http_gzip;
mod http_headers;
mod http_proxy;
pub mod http_types;
pub mod mini_zip;
pub mod net;
pub mod path_policy;
pub mod power;
pub mod process_util;
#[cfg(all(windows, feature = "desktop-host"))]
mod process_win32;
mod redact_matchers;
pub mod redact_scan;
pub mod ssrf;
