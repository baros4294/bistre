//! Encrypted cross-device snapshot sync over `WebDAV` and S3-compatible object storage.
//!
//! All encryption (Argon2id + XChaCha20-Poly1305), archive packaging, HTTP transport, and
//! conflict detection live in pure Rust; credentials and optional cached sync passphrases are
//! stored exclusively in `LocalSecretVault`.

pub(crate) mod archive;
mod archive_staging;
pub(crate) mod backend;
pub(crate) mod engine_ops;
pub(crate) mod s3;
pub(crate) mod s3_sigv4;
pub(crate) mod service;
pub(crate) mod webdav;

#[cfg(test)]
mod barrier_tests;
#[cfg(test)]
mod restore_tests;
#[cfg(test)]
mod tests;

/// Remote manifest object filename placed under the configured prefix.
pub(crate) const MANIFEST_OBJECT_NAME: &str = "manifest.json";
/// Current sync manifest and archive format version.
pub(crate) const SYNC_FORMAT_VERSION: u32 = 1;
/// Maximum remote manifest JSON size accepted (`256 KiB`).
pub(crate) const MAX_MANIFEST_BYTES: usize = 256 * 1024;
/// Maximum encrypted snapshot blob downloaded or uploaded (`256 MiB`).
pub(crate) const MAX_SNAPSHOT_BYTES: usize = 256 * 1024 * 1024;
